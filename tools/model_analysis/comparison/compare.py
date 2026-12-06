"""Independently check corrected INCLUDE results against the frozen manifest and saved predictions."""
import argparse
import csv
import hashlib
import json
import math
import os
import statistics
import tempfile
import zipfile
from collections import Counter
from datetime import datetime
from itertools import combinations
from pathlib import Path

BASE_REV = "94e40d1d22ff9df69fe8382812959f0dd8d607e1"
SPLIT_SHA = "990d520f82dae9cee570a0bc17b39bac7ba0e6eaacafbd5aca6fc43a942a81ba"
COUNTS = {"train": 3384, "validation": 486, "test": 387}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def read(path):
    return json.loads(path.read_bytes())


def lines(path):
    return [json.loads(line) for line in path.read_text().splitlines() if line.strip()]


def fraction(n, d):
    return n / d if d else 0.


def matching(actual, expected, message):
    require(math.isclose(actual, expected, abs_tol=2e-6, rel_tol=1e-5), message)


def split_inputs(base):
    path = base / "data/metadata/split-v2.json"
    require(sha(path) == SPLIT_SHA, "Unexpected official split manifest")
    rows = read(path)["assignments"]
    ids = {r["video_id"] for r in rows}
    require(len(ids) == len(rows) == sum(COUNTS.values()), "Duplicated or missing assignment")
    words = sorted({r["word"] for r in rows})
    require(len(words) == 262, "Vocabulary mismatch")
    partitions = {s: {r["video_id"]: r["word"] for r in rows if r["split"] == s} for s in COUNTS}
    for split, size in COUNTS.items():
        observed = read(base / f"tensors/{split}-ids.json")
        require(len(observed) == len(partitions[split]) == size and set(observed) == set(partitions[split]), "Baseline and frozen split differ")
    return words, partitions


def check_run(run_dir, words, partitions, family):
    state = read(run_dir / "run.json")
    config = read(run_dir / "config.json")
    dataset = read(run_dir / "dataset.json")
    report = read(run_dir / "test-metrics.json")
    history = lines(run_dir / "metrics.jsonl")
    require(state["status"] == "complete", f"{family} has not completed its earned stopping rule")
    require(state["stop_reason"] == "validation_plateau", f"{family} stopped for another reason")
    require(state["dataset_revision"] == report["dataset_revision"] == dataset["revision"] == BASE_REV and dataset["split_sha256"] == SPLIT_SHA, "Run source revisions mismatch")
    require(dataset["counts"] == COUNTS and read(run_dir / "labels.json") == words, "Run label/split identity mismatch")
    weight_hash = sha(run_dir / "best.safetensors")
    require(state["best_sha256"] == report["checkpoint_sha256"] == weight_hash and report["reload_parity"] is True, "Selected checkpoint identity or reload mismatch")
    require(config["min_delta"] == .0001 and config["patience_epochs"] == 10 and config["seed"] == 20261204, "Validation policy or seed differs from baseline")
    require([r["epoch"] for r in history] == list(range(1, len(history)+1)) and state["epoch"] == len(history), "Incomplete training history")
    best = min(history, key=lambda r: r["val_loss"])
    require(best["epoch"] == state["best_epoch"] == report["best_epoch"], "Checkpoint selection differs from minimum validation loss")
    anchor = math.inf
    stale = 0
    for r in history:
        require(r["val_count"] == 486 and math.isfinite(r["val_loss"]), "Incomplete validation evaluation")
        if r["val_loss"] < anchor - config["min_delta"]:
            anchor, stale = r["val_loss"], 0
        else:
            stale += 1
        require(r["epochs_without_improvement"] == stale, "Validation patience history differs")
    require(stale == config["patience_epochs"], "Stopping decision differs from frozen patience")
    evals = lines(run_dir / "test-predictions.jsonl")
    actual = {r["clip_id"]:r for r in evals}
    truth = partitions["test"]
    require(len(actual) == len(evals) == len(truth) and set(actual) == set(truth), "Held-out prediction IDs differ from official test IDs")
    counts = Counter()
    top5 = 0
    by_id = {}
    for clip_id, row in actual.items():
        y = truth[clip_id]
        require(row["label"] == y, "Reference differs from corrected annotation")
        probabilities = [v["probability"] for v in row["top5"]]
        guesses = [v["label"] for v in row["top5"]]
        require(len(guesses) == len(set(guesses)) == 5 and set(guesses) <= set(words), "Invalid label ranking")
        require(all(math.isfinite(v) and 0 <= v <= 1 for v in probabilities) and probabilities == sorted(probabilities,reverse=True) and sum(probabilities)<=1.00001,"Invalid probability ranking")
        counts[y,guesses[0]] += 1
        top5 += y in guesses
        by_id[clip_id] = guesses[0]
    matrix = read(run_dir / "confusion-matrix.json")
    require(matrix["labels"] == words and matrix["counts"] == [[counts[a,b] for b in words] for a in words], "Confusion matrix differs from raw predictions")
    measured = {r["label"]: r for r in read(run_dir / "per-class.json")}
    supports = Counter(truth.values())
    predicted = Counter(by_id.values())
    f1s = []
    for label in words:
        hits, support, guess = counts[label,label], supports[label], predicted[label]
        actual_row = measured[label]
        require(actual_row["support"] == support, "Per-class support differs")
        matching(actual_row["precision"],fraction(hits,guess),"Per-class precision differs")
        matching(actual_row["recall"],fraction(hits,support),"Per-class recall differs")
        f1 = fraction(2*hits,support+guess)
        matching(actual_row["f1"],f1,"Per-class F1 differs")
        f1s.append(f1)
    n = len(truth)
    correct = sum(counts[w,w] for w in words)
    macro = statistics.mean(f1s)
    for observed,key in ((correct/n,"top1"),(top5/n,"top5"),(macro,"macro_f1")):
        matching(observed, report[key], "Independent test metric differs: "+key)
    elapsed = (datetime.fromisoformat(state["finished_utc"]) - datetime.fromisoformat(state["started_utc"])).total_seconds()
    result = {"family":family,"run_id":run_dir.name,"source_commit":state["source_commit"],"checkpoint_sha256":weight_hash,"parameters":state["parameters"],"epochs":len(history),"updates":state["optimizer_updates"],"best_epoch":best["epoch"],"validation_loss":best["val_loss"],"validation_top1":best["val_top1"],"test_loss":report["loss"],"test_correct":correct,"top5_correct":top5,"test_count":n,"test_top1":correct/n,"test_top5":top5/n,"test_macro_f1":macro,"elapsed_seconds":elapsed,"first_update_utc":state["started_utc"],"finished_utc":state["finished_utc"],"median_epoch_seconds":statistics.median(r["elapsed_seconds"] for r in history),"dataset_revision":BASE_REV,"split_sha256":SPLIT_SHA,"class_support_histogram":dict(Counter(supports.values()))}
    return result,by_id,history


def paired(results,preds,truth):
    comparisons=[]
    for a,b in combinations(results,2):
        left,right=preds[a["family"]],preds[b["family"]]
        gain=sum(left[i]!=v and right[i]==v for i,v in truth.items())
        loss=sum(left[i]==v and right[i]!=v for i,v in truth.items())
        agree=sum(left[i]==right[i] for i in truth)
        require(gain-loss == b["test_correct"]-a["test_correct"],"Paired difference mismatch")
        comparisons.append({"first":a["family"],"second":b["family"],"second_only_correct":gain,"first_only_correct":loss,"same_top1_label":agree,"net_correct":gain-loss,"top1_point_difference":100*(gain-loss)/len(truth)})
    return comparisons


def chart(results,histories,dest):
    import matplotlib
    matplotlib.use("Agg")
    import matplotlib.pyplot as plt
    fig,axes=plt.subplots(2,2,figsize=(11,7),layout="constrained")
    panels=[("train_loss","Training loss"),("val_loss","Validation loss"),("train_top1","Training top-1"),("val_top1","Validation top-1")]
    for ax,(key,title) in zip(axes.flat,panels):
        for row,h in zip(results,histories):
            xx=[r["epoch"] for r in h]; yy=[r[key] for r in h]
            line,=ax.plot(xx,yy,label=row["family"],lw=1.8)
            if key.startswith("val_"):ax.scatter(row["best_epoch"],h[row["best_epoch"]-1][key],s=30,color=line.get_color(),edgecolors="black",linewidth=.5,zorder=2)
        ax.set_title(title);ax.set_xlabel("Completed epoch")
        ax.set_ylabel("Cross-entropy" if "loss" in key else "Fraction correct")
        if "loss" not in key:ax.set_ylim(0,1)
        ax.grid(alpha=.2)
    axes[0,0].legend(fontsize=9)
    fig.suptitle("Corrected INCLUDE · validation-selected model comparison")
    fig.savefig(dest,dpi=145);plt.close(fig)


def quantile(values, q):
    if not values: return None
    xs=sorted(values)
    pos=(len(xs)-1)*q
    lo,hi=math.floor(pos),math.ceil(pos)
    return xs[lo]+(pos-lo)*(xs[hi]-xs[lo])


def stream_outcomes(run, truth, labels, final_labels):
    traces = lines(run / "streaming-predictions.jsonl")
    require(len(traces)==387 and {x["clip_id"] for x in traces}==set(truth), "Missing streaming traces")
    bins=Counter()
    durations={"all_committed":[],"first_correct":[],"first_wrong":[]}
    stability=Counter()
    ticks=[]
    for trace in traces:
        clip=trace["clip_id"];actual=truth[clip]
        require(trace["label"]==actual,"Streaming reference differs")
        events=trace["events"]
        clock=[event["time_s"] for event in events]
        require(all(math.isfinite(v) and v >= 0 for v in clock) and all(b>a for a,b in zip(clock,clock[1:])),"Invalid streaming event clock")
        require(all(math.isclose(v*4,round(v*4),abs_tol=1e-6) for v in clock),"Decision away from 250 ms cadence")
        require(all(math.isclose(b-a,.25,abs_tol=1e-6) for a,b in zip(clock,clock[1:])),"Missing/extra cadence tick")
        require(not events or clock[-1] <= trace["duration_s"] + 1e-5,"Decision used time beyond clip")
        streak,prev,candidate=0,None,None
        for event in events:
            prediction=event["label"]
            require(prediction in labels and 0<=event["probability"]<=1 and math.isfinite(event["probability"]),"Invalid online prediction")
            streak=streak+1 if prediction==prev else 1
            prev=prediction
            if streak==3 and candidate is None:
                candidate={"label":prediction,"time_s":event["time_s"]}
        commit=trace["commit"]
        require((candidate is None and commit is None) or (candidate and commit and candidate["label"]==commit["label"] and math.isclose(candidate["time_s"],commit["time_s"],abs_tol=1e-6)), "First stable decision mismatch")
        final=trace["final_top5"][0]["label"]
        require(final==final_labels[clip],"Published full prediction differs from end-of-stream prediction")
        if candidate is None:
            bins["no_commit"]+=1
        else:
            key="first_correct" if candidate["label"]==actual else "first_wrong"
            bins[key]+=1; latency=candidate["time_s"]
            durations[key].append(latency);durations["all_committed"].append(latency)
            if key=="first_wrong" and final==actual:stability["first_wrong_final_correct"]+=1
            if key=="first_correct" and final!=actual:stability["first_correct_final_wrong"]+=1
            if key=="first_wrong" and (clock[-1]-latency)>.00001:stability["wrong_before_last_tick"]+=1
            if key=="first_wrong" and latency<trace["duration_s"]-1e-8:stability["wrong_before_last_frame"]+=1
        ticks.append(len(clock))
    n=len(traces);k=bins["first_correct"]+bins["first_wrong"]
    official=read(run/"streaming-metrics.json")
    agreement={"clips":n,"committed":k,"correct_commitments":bins["first_correct"],"wrong_commitments":bins["first_wrong"],"abstentions":bins["no_commit"],"wrong_strictly_before_last_frame":stability["wrong_before_last_frame"]}
    require(all(official[key]==value for key,value in agreement.items()),"Stream aggregate differs from recomputed first decisions")
    return {"wrong_strictly_before_last_frame":stability["wrong_before_last_frame"],"total_clips":n,"first_correct":bins["first_correct"],"first_wrong":bins["first_wrong"],"no_commit":bins["no_commit"],"coverage":fraction(k,n),"correct_among_committed":fraction(bins["first_correct"],k),"wrong_first_fraction_all":fraction(bins["first_wrong"],n),"wrong_among_committed":fraction(bins["first_wrong"],k),"first_wrong_final_correct":stability["first_wrong_final_correct"],"first_correct_final_wrong":stability["first_correct_final_wrong"],"wrong_strictly_before_last_tick":stability["wrong_before_last_tick"],"observation_time_seconds":{name:{"n":len(v),"p50":quantile(v,.5),"p90":quantile(v,.9)} for name,v in durations.items()},"ticks":{"min":min(ticks),"median":statistics.median(ticks),"max":max(ticks)}}


def load_stream_module(run):
    import importlib.util
    import sys
    file = run / "classifier.py"
    name="acceptance_selected_stream_classifier"
    spec=importlib.util.spec_from_file_location(name,file)
    mod=importlib.util.module_from_spec(spec)
    sys.modules[name]=mod
    spec.loader.exec_module(mod)
    return mod


def prefix_audit(run,base):
    import copy
    import gzip
    import torch
    torch.set_num_threads(1)
    classifier=load_stream_module(run)
    results=[]; max_diff=0.
    shards=sorted((base / "data/data/apple-vision/validation").glob("*.jsonl.gz"))
    require(bool(shards),"Missing validation replay input")
    # Choose one sample in each of the first eight positions of the pinned validation file,
    # before looking at any predictions or accuracies.
    with gzip.open(shards[0],"rt") as f:
        batch=[json.loads(next(f)) for _ in range(8)]
    for source in batch:
        frames=source["frames"]
        full=classifier.stream_trace(run,frames)["events"]
        timestamps=[frame["timestamp_s"] - frames[0]["timestamp_s"] for frame in frames]
        # Two raw arrival prefixes for which there is at least one decision tick.
        positions=sorted({max(2,len(frames)//2),max(2,3*len(frames)//4)})
        for length in positions:
            prefix=frames[:length]; cutoff=timestamps[length-1]
            expected=[x for x in full if x["time_s"]<=cutoff+1e-8]
            require(len(expected)>0,"Expected at least one observed decision in validation prefix")
            short=classifier.stream_trace(run,prefix)["events"]
            invalidated=copy.deepcopy(frames)
            for frame in invalidated[length:]:
                for group in ("body","left_hand","right_hand"):
                    frame[group]=[]
            future_changed=[x for x in classifier.stream_trace(run,invalidated)["events"] if x["time_s"]<=cutoff+1e-8]
            for variant in (short,future_changed):
                require(len(variant)==len(expected),"Future frames changed the number of available prefix decisions")
                for actual,reference in zip(variant,expected):
                    require(actual["label"]==reference["label"] and abs(actual["time_s"]-reference["time_s"])<1e-6,"Future frames changed the emitted label or decision time")
                    error=abs(actual["probability"]-reference["probability"]);max_diff=max(max_diff,error)
                    require(error<2e-5,"Future frames changed the prefix score")
            results.append({"validation_clip_id":source["video_id"],"prefix_frames":length,"cut_time_seconds":cutoff,"decision_ticks_verified":len(expected)})
    return {"clip_count":len(batch),"prefix_count":len(results),"comparisons_per_prefix":["truncated actual input","identical prefix with all later detections removed"],"max_abs_top1_probability_diff":max_diff,"cases":results}


def save_json(path,value):
    path.write_text(json.dumps(value,indent=2,allow_nan=False)+"\n")


def readable_seconds(s):
    return f"{s:.2f} s" if s is not None else "unavailable"


def write_report(dest,rows,history,paired_rows,stream,causal,truth,by_family,run_dirs):
    chart(rows,history,dest/"learning-curves.png")
    run_table=["| Model | Best / total epochs | Top-1 | Top-5 | Macro-F1 | Test loss | Parameters | Training time |","|---|---:|---:|---:|---:|---:|---:|---:|"]
    for r in rows:
        run_table.append(f"| {r['family']} | {r['best_epoch']} / {r['epochs']} | {r['test_correct']}/387 ({r['test_top1']:.2%}) | {r['top5_correct']}/387 ({r['test_top5']:.2%}) | {r['test_macro_f1']:.4f} | {r['test_loss']:.4f} | {r['parameters']:,} | {r['elapsed_seconds']/60:.1f} min |")
    win=max(rows,key=lambda r:r["test_correct"])
    s=stream
    paired_text=[f"- {x['second']} identified {x['second_only_correct']} clips that {x['first']} missed, and missed {x['first_only_correct']} that {x['first']} identified." for x in paired_rows]
    lead_names=", ".join(r["family"] for r in rows if r["test_correct"]==win["test_correct"])
    paragraphs=[
        "# Corrected INCLUDE model comparison",
        f"The highest measured final top-1 accuracy on this clip-held-out test was {win['test_top1']:.2%} ({lead_names}). This is one run of each model on the same Mac. The streaming model also made {s['first_correct']} correct first commitments and {s['first_wrong']} wrong first commitments; {s['no_commit']} clips ended before it committed.",
        "\n".join(run_table),
        "## How the runs were compared",
        f"All three used the same 3,384 training, 486 validation and 387 test clip IDs across 262 isolated Indian Sign Language signs. The pinned keypoint release was `{BASE_REV}`. We rechecked all split IDs and reference labels against the SHA-256-verified corrected manifest. Every optimizer started from fresh weights under seed 20261204. Selection used the lowest full validation cross-entropy, with patience of ten epochs and minimum improvement of 0.0001. The final test was evaluated with the restored selected weights. Training time includes the run's final evaluation and local reporting and is not an inference-latency measure.",
        "The BiLSTM and offline Transformer receive a completed saved clip. The online model processes arriving keypoints without depending on the end of the clip. The same examples and stopping policy permit a practical product comparison. The different parameter counts, online sampling and training objectives matter when interpreting differences. Every held-out class has only one or two clips. The split has no verified signer identities; these measurements do not establish new-signer, unsegmented signing or live-camera performance.",
        "## Decisions during an arriving clip",
        f"The policy was fixed before training: update every 250 ms of observed clip time, commit on the first three successive identical top-1 labels, and apply no probability threshold. Across all 387 corrected test clips it committed on {s['total_clips']-s['no_commit']} ({s['coverage']:.1%}). Its first commitment was wrong on {s['first_wrong']}/387 ({s['wrong_first_fraction_all']:.1%} of all clips). Among clips with a commitment, {s['correct_among_committed']:.1%} were first-correct. The median time to a first commitment was {readable_seconds(s['observation_time_seconds']['all_committed']['p50'])}. For correct first commitments, median and p90 were {readable_seconds(s['observation_time_seconds']['first_correct']['p50'])} and {readable_seconds(s['observation_time_seconds']['first_correct']['p90'])}. Timing uses the recorded keypoint timestamps relative to clip start and includes the observation period. No live physical iPad framerate or device latency was measured.",
        f"{s['first_wrong_final_correct']} clips recovered from a wrong first commitment to a correct final label; {s['first_correct_final_wrong']} finished with a wrong label after a correct first commitment. We independently checked {causal['prefix_count']} raw validation prefixes across {causal['clip_count']} clips. Truncating the recording at the observed prefix and changing detections only in the future preserved the decision times, labels and scores at each earlier tick; maximum top-1 probability difference {causal['max_abs_top1_probability_diff']:.3g}.",
        "## Paired clip outcomes",
        "\n".join(paired_text),
        "## Verification and artifacts",
        "The results archive contains epoch histories and combined curves, per-class precision/recall/F1 and support, each confusion matrix, all paired predictions, streaming decision counts and the independent prefix replay receipts. We reconstructed top-1, top-5, macro-F1, all 262 × 262 confusion counts and per-sign statistics from the original 387 predictions for each model. We checked the reported best epoch against every validation measurement and the checkpoint against its recorded SHA-256. Test cross-entropy is the trainer's full-logit result.",
    ]
    paragraphs.extend(["## Private model versions", " · ".join(
        f"[{model['family']}]({model['model_card']})" for model in rows)])
    paragraphs.append(f"Of the wrong first commitments, {s['wrong_strictly_before_last_frame']} occurred before the final observed frame. A streaming integration should examine both this early-error rate and the final-clip score.")
    (dest/"comparison.md").write_text("\n\n".join(paragraphs)+"\n")
    save_json(dest/"comparison.json",{"dataset_revision":BASE_REV,"split_manifest_sha256":SPLIT_SHA,"split_counts":COUNTS,"models":rows,"paired_outcomes":paired_rows,"streaming":s,"prefix_audit":causal})
    with (dest/"paired-predictions.csv").open("w",newline="") as f:
        w=csv.writer(f);w.writerow(["clip_id","reference_label"]+list(by_family))
        for clip_id,y in sorted(truth.items()):
            w.writerow([clip_id,y]+[pred[clip_id] for pred in by_family.values()])
    with zipfile.ZipFile(dest/"model-comparison.zip","w",zipfile.ZIP_DEFLATED) as z:
        for filename in ("comparison.md","comparison.json","learning-curves.png","paired-predictions.csv"):
            z.write(dest/filename, filename)
        for run in run_dirs:
            for fname in ("config.json","run.json","dataset.json","metrics.jsonl","test-metrics.json","test-predictions.jsonl","per-class.json","confusion-matrix.json","learning-curves.png","streaming-metrics.json","streaming-predictions.jsonl"):
                if (run/fname).is_file():z.write(run/fname,f"{run.name}/{fname}")
    with zipfile.ZipFile(dest/"model-comparison.zip") as z:
        require(z.testzip() is None,"Evidence archive verification failed")
    return {"report":str(dest/"comparison.md"),"archive":str(dest/"model-comparison.zip"),"archive_sha256":sha(dest/"model-comparison.zip")}


def main(base,dest):
    defaults=[("BiLSTM","bilstm"),("Transformer","transformer"),("Streaming Transformer","streaming-transformer")]
    run_dirs=[base/"runs"/(name+"-include-v2-seed20261204") for _,name in defaults]
    words,parts=split_inputs(base)
    model_rows=[];by_family={};histories=[]
    for (family,_),run in zip(defaults,run_dirs):
        row,clip_labels,h=check_run(run,words,parts,family)
        published=read(run/"private-registry-receipt.json")
        require(published["private"] and published["reload_verified"] and published["checkpoint_sha256"]==row["checkpoint_sha256"],"Unverified model revision")
        row.update(model_repo=published["repo_id"],model_revision=published["revision"],model_card=f"https://huggingface.co/{published['repo_id']}/blob/{published['revision']}/versions/{run.name}/README.md")
        model_rows.append(row);by_family[family]=clip_labels;histories.append(h)
    require(datetime.fromisoformat(model_rows[1]["finished_utc"])<=datetime.fromisoformat(model_rows[2]["first_update_utc"]),"Two new Mac runs overlapped")
    stream=stream_outcomes(run_dirs[-1],parts["test"],set(words),by_family["Streaming Transformer"])
    causal=prefix_audit(run_dirs[-1],base)
    pairs=paired(model_rows,by_family,parts["test"])
    dest.mkdir(mode=0o700,parents=True,exist_ok=True)
    with tempfile.TemporaryDirectory(dir=dest) as td:
        staging=Path(td)
        write_report(staging,model_rows,histories,pairs,stream,causal,parts["test"],by_family,run_dirs)
        for f in staging.iterdir():os.replace(f,dest/f.name)
    print(json.dumps({"out":str(dest),"test_correct":[x["test_correct"] for x in model_rows],"stream":stream,"sha256":sha(dest/"model-comparison.zip")},indent=2))


if __name__=="__main__":
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument("--base",required=True,type=Path)
    p.add_argument("--output",required=True,type=Path)
    args=p.parse_args()
    os.umask(0o077)
    main(args.base,args.output)
