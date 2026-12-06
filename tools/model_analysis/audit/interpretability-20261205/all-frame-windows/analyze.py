"""Interpret frozen INCLUDE checkpoints. Runs entirely on the local CPU in evaluation mode.

Usage: python analyze.py DATA_ROOT OUTPUT_DIRECTORY
Requires the NumPy, torch and safetensors environment used for the private model replay.
"""
import argparse
import csv
import gzip
import hashlib
import importlib.util
import itertools
import json
import math
import os
import shutil
from collections import Counter
from datetime import datetime, timezone
from pathlib import Path

import numpy as np
import torch
from torch.nn import functional as F
from safetensors.torch import load_file

NAMES = ["BiLSTM", "Transformer", "Streaming Transformer"]
TENSORS = ["tensors", "tensors-transformer-v1", "tensors-streaming-transformer-v1"]
GROUPS = {"body": (0, 54), "left_hand": (54, 117), "right_hand": (117, 180)}
LIM = 2e-4


def read(path):
    return json.loads(path.read_bytes())


def sha(path):
    with path.open("rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()


def write(path, item):
    path.write_text(json.dumps(item, allow_nan=False, separators=(",", ":")) + "\n")


def table(path, rows):
    with path.open("w", newline="") as f:
        out = csv.DictWriter(f, fieldnames=list(rows[0]))
        out.writeheader()
        out.writerows(rows)


def load_model(path, ref):
    assert sha(path / "best.safetensors") == ref["checkpoint_sha256"]
    spec = importlib.util.spec_from_file_location("frozen_" + ref["run_id"].replace("-", "_"), path / "classifier.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    cfg = read(path / "config.json")
    model = module.Classifier(cfg).eval()
    model.load_state_dict(load_file(str(path / "best.safetensors")), strict=True)
    return model, module, cfg


def exact_pair(n_a, n_b):
    """Two-sided exact McNemar conditional binomial under symmetric discordant outcomes."""
    n = n_a + n_b
    return min(1.0, 2*sum(math.comb(n, k) for k in range(min(n_a, n_b)+1))/2**n) if n else 1.0


def trace_attention(model, x, mode="learned", keep=False):
    """Explicit attention for one unpadded clip. Original Q,K,V, residual and head parameters."""
    h = model.embed(x)
    layers = []
    for block in model.blocks:
        b, n, d = h.shape
        q,k,v = block.qkv(block.norm1(h)).reshape(b, n, 3, block.heads, d//block.heads).permute(2,0,3,1,4)
        scores = q @ k.transpose(-2,-1) / math.sqrt(q.size(-1))
        permitted = torch.ones(n, n, dtype=torch.bool)
        if model.causal:
            permitted = permitted.tril()
        if mode == "uniform":
            scores = torch.zeros_like(scores)
        elif mode == "self_only":
            permitted = torch.eye(n, dtype=torch.bool)
        elif mode != "learned":
            raise ValueError(mode)
        weights = scores.masked_fill(~permitted, -torch.inf).softmax(-1)
        if model.causal:
            assert weights.triu(1).abs().max() == 0
        if keep:
            layers.append({"mean_heads": weights.mean(1)[0].round(decimals=6).tolist()})
        context = (weights @ v).transpose(1,2).reshape(b,n,d)
        h = h + block.dropout(block.output(context))
        h = h + block.dropout(block.ff(block.norm2(h)))
    feat = model.final(h)
    logits = model.head(feat.mean(1))[0]
    return logits, feat[0], layers


def gates(model, inputs, reverse):
    """Trace i/f/g/o using trained PyTorch LSTM weights; return gates in source time order."""
    m=model.recurrent
    suffix="_l0_reverse" if reverse else "_l0"
    wi,wh,bi,bh = [getattr(m,k+suffix) for k in ["weight_ih","weight_hh","bias_ih","bias_hh"]]
    projected=F.linear(inputs,wi,bi)
    h=inputs.new_zeros(m.hidden_size)
    c=torch.zeros_like(h)
    turns=range(len(inputs)-1,-1,-1) if reverse else range(len(inputs))
    values=[None]*len(inputs)
    hidden=[None]*len(inputs)
    for t in turns:
        i,f,g,o=(projected[t]+F.linear(h,wh,bh)).chunk(4)
        i,f,g,o=i.sigmoid(),f.sigmoid(),g.tanh(),o.sigmoid()
        c=f*c+i*g
        h=o*c.tanh()
        hidden[t]=h
        values[t]={"input":float(i.mean()), "forget":float(f.mean()), "output":float(o.mean())}
    return torch.stack(hidden),values


def interventions(x):
    n=x.shape[1]
    for group,(a,b) in GROUPS.items():
        altered=x.clone()
        altered[:,:,a:b]=0
        yield "mask_"+group,altered
    altered=x.clone()
    altered[:,:,54:]=0
    yield "mask_both_hands",altered
    yield "reverse_tokens",x.flip((1,))
    for q in range(4):
        left,right=q*n//4,(q+1)*n//4
        altered=x.clone()
        if right>left:
            # Reuse one observed pose; use the following pose only for the first quarter.
            anchor=left-1 if left else min(right,n-1)
            altered[:,left:right]=x[:,anchor:anchor+1]
        yield f"hold_quarter_{q+1}",altered


def trajectory(frames):
    times=np.asarray([f["timestamp_s"] for f in frames], dtype=float)
    return times-times[0]


def detail(family,model,x,base,frames,labels):
    n=x.shape[1]
    order=base.argsort(descending=True)
    winner,runner=map(int,order[:2])
    head=model.head[-1]
    w=head.weight[winner]-head.weight[runner]
    bias=float(head.bias[winner]-head.bias[runner])
    times=trajectory(frames)
    expanded=np.rint(np.linspace(0,len(frames)-1,60)).astype(int)
    entries=[]
    output={"prediction":labels[winner],"runner_up":labels[runner],"bias_margin":bias,"full_margin":float(base[winner]-base[runner])}
    if family=="BiLSTM":
        inputs=model.input(x)
        feat=model.recurrent(inputs)[0][0]
        forward,fg=gates(model,inputs[0],False)
        backward,bg=gates(model,inputs[0],True)
        h=forward.shape[-1]
        assert torch.allclose(torch.cat((forward,backward),dim=-1),feat,rtol=LIM,atol=LIM)
        fl=forward@w[:h]/n;bl=backward@w[h:]/n
        src=[[int(i)] for i in expanded]
        for j in range(n):
            entries.append({"forward_contribution":float(fl[j]),"backward_contribution":float(bl[j]),
                            "forward_gates_mean":fg[j],"backward_gates_mean":bg[j]})
    else:
        z,feat,layers=trace_attention(model,x,keep=True)
        assert torch.allclose(z,base,atol=LIM,rtol=LIM)
        output["attention"]={"layers":layers}
        if model.causal:
            src=[[3*i] for i in range(n)]
            prefix=model.sequence(x)[0].softmax(-1)
            for row in prefix:
                prob,index=row.max(-1)
                entries.append({"prefix_label":labels[int(index)],"prefix_probability":float(prob)})
        else:
            src=expanded.reshape(20,3).tolist()
            entries=[{} for _ in range(n)]
    contrib=feat@w/n
    assert abs(float(contrib.sum())+bias-output["full_margin"])<LIM
    for j,item in enumerate(entries):
        ids=src[j]
        item.update(source_frame_indices=ids,time_s=float(times[ids].mean()),margin_contribution=float(contrib[j]))
    output["tokens"]=entries
    return output


def probe_windows(model,x,truth,labels):
    """Sweep each temporal token and anatomical group in nine example clips as a separate intervention."""
    n=x.shape[1]
    ref=float(model(x)[0].softmax(-1)[truth])
    groups={"all":(0,180),**GROUPS}
    records={}
    # One test point at a time, with a fixed 3-token window and configurable group.
    for group,(a,b) in groups.items():
        trials=x.expand(n,-1,-1).clone()
        for j in range(n):
            left,right=max(0,j-1),min(n,j+2)
            trials[j,left:right,a:b]=0
        probs=model(trials).softmax(-1)
        records[group]=[round(float(ref-p),6) for p in probs[:,truth]]
    return records


def run(root,out):
    os.umask(0o077)
    out.mkdir(parents=True,exist_ok=True)
    audit=root/"private-audits/2026-12-05-full-split-replay"
    rows=[r for r in csv.DictReader((audit/"all-clips-top1.csv").open()) if r["split"]=="test"]
    rows.sort(key=lambda r:r["clip_id"])
    by_id={r["clip_id"]:r for r in rows}
    assert len(by_id)==len(rows)==387
    by_signature={}
    for row in rows:
        index=row["clip_id"];sig="".join("1" if row[m]==row["correct_sign"] else "0" for m in NAMES)
        row["signature"]=sig
        by_signature.setdefault(sig,[]).append(index)
    selected={v[0] for v in by_signature.values()}|{r["clip_id"] for r in rows if r["one_of_the_three_demo_clips"]=="yes"}
    write(out/"case-index.json",{"schema_version":1,"order":NAMES,"cases":[{"video_id":i,"reference":r["correct_sign"],"predictions":{m:r[m] for m in NAMES},"signature":r["signature"],"frame_evidence":i in selected} for i,r in by_id.items()]})
    labels=read(root/"tensors/labels.json")
    assert len(labels)==262
    refs=read(root/"comparison/comparison.json")
    raw={}
    shards={k.split("  ",1)[1]:k.split("  ",1)[0] for k in (root/"data/SHA256SUMS.txt").read_text().splitlines() if k}
    for path in sorted((root/"data/data/apple-vision/test").glob("*.jsonl.gz")):
        assert sha(path)==shards[str(path.relative_to(root/"data"))]
        with gzip.open(path,"rt") as f:
            for line in f:
                clip=json.loads(line);cid=clip["video_id"]
                if cid in selected:raw[cid]=clip["frames"]
    assert set(raw)==selected
    online={r["clip_id"]:r for r in csv.DictReader((audit/"online-first-decisions.csv").open()) if r["split"]=="test"}
    factors=[]; per_clip=[]; frame_cases={i:{"reference":by_id[i]["correct_sign"],"models":{}} for i in selected}
    val_errors={}
    def measure_test(model,x,y,altered,label,base,record):
        v=altered.softmax(-1);base_probs=base.softmax(-1);a=int(altered.argmax());b=int(base.argmax())
        delta=float(v[y]-base_probs[y])
        record.append({"intervention":label,"prediction":labels[a],"correct":int(a==y),"top1_changed":int(a!=b),
                       "truth_probability_change":delta,"prediction_margin_change":float((altered[b]-altered[base.argsort(descending=True)[1]])-(base[b]-base[base.argsort(descending=True)[1]]))})
    torch.set_num_threads(1)
    with torch.inference_mode():
        for ref,group in zip(refs["models"],TENSORS,strict=True):
            m=ref["family"];runroot=root/"runs"/ref["run_id"]
            model,module,cfg=load_model(runroot,ref);data=root/group
            dataset=read(data/"dataset.json")
            assert sha(runroot/"classifier.py")==dataset["preprocessing_source_sha256"]
            for name,expected in dataset["tensor_hashes"].items():
                if name.startswith("test-"):assert sha(data/name)==expected
            ids=read(data/"test-ids.json");X=np.load(data/"test-x.npy")
            lengths=np.load(data/"test-l.npy") if m!="BiLSTM" else np.full(len(ids),X.shape[1])
            Y=np.load(data/"test-y.npy")
            maxerr=0
            for i,cid in enumerate(ids):
                n=int(lengths[i]);x=torch.from_numpy(X[i:i+1,:n]);y=int(Y[i])
                base=model(x)[0];pred=labels[int(base.argmax())]; orig=by_id[cid]
                assert pred==orig[m] and labels[y]==orig["correct_sign"]
                updates=[]
                for name,test in interventions(x):
                    measure_test(model,x,y,model(test)[0],name,base,updates)
                if m!="BiLSTM":
                    reconstructed=trace_attention(model,x)[0];maxerr=max(maxerr,float((reconstructed-base).abs().max()))
                    for name in ("uniform","self_only"):
                        measure_test(model,x,y,trace_attention(model,x,mode=name)[0],"attention_"+name,base,updates)
                for u in updates:
                    factors.append({"video_id":cid,"reference":labels[y],"signature":orig["signature"],"model":m,"baseline_correct":int(pred==labels[y]),**u})
                if cid in selected:
                    frames=raw[cid];actual=module.preprocess(frames) if m=="BiLSTM" else module.tokens(frames,model.causal)
                    assert np.allclose(actual,x[0].numpy(),rtol=1e-6,atol=1e-6)
                    d=detail(m,model,x,base,frames,labels)
                    d["truth_probability"]=float(base.softmax(-1)[y])
                    d["window_truth_probability_drop"]=probe_windows(model,x,y,labels)
                    d["interventions"]=updates
                    case=frame_cases[cid];case["models"][m]=d
                    if m=="Streaming Transformer":
                        tr=module.trace_loaded(model,labels,frames)
                        case["stream_ticks"]=tr["events"];case["first_commit"]=tr["commit"]
                        assert online[cid]["first_decision"]==(tr["commit"]["label"] if tr["commit"] else "")
            val_errors[m]=maxerr
            assert maxerr<LIM
            print(m,"387 original top-1 decisions reproduced; instrumentation max abs logit error",maxerr,flush=True)
    write(out/"frame-evidence.json",{"schema_version":1,"source_indices":"zero-based raw frame ordinals; time_s relative to first observed timestamp; mean time for multi-frame tokens","margin":"winner-minus-runner-up logit, final clip; sum token contributions and bias yields exact model margin; hidden states already contain other temporal context","window":"Each point zeroes xyz-feature triplets (centered x,y,confidence) for a three-token window around that output position, clipped at the sequence ends. Value = baseline reference probability minus perturbed reference probability.","attention":"Rows are queries, columns are source keys; head means in each layer. Causal attention has zero entries above the diagonal.","cases":frame_cases})
    table(out/"perturbations.csv",factors)
    from statistics import mean,median
    grouped={}
    for row in factors:
        for cohort in ["all","baseline_correct" if row["baseline_correct"] else "baseline_wrong","signature_"+row["signature"]]:
            grouped.setdefault((row["model"],cohort,row["intervention"]),[]).append(row)
    aggregate=[]
    for (m,c,k),members in grouped.items():
        aggregate.append({"model":m,"cohort":c,"intervention":k,"n":len(members),"original_correct":sum(r["baseline_correct"] for r in members),"perturbed_correct":sum(r["correct"] for r in members),"top1_changed":sum(r["top1_changed"] for r in members),"mean_truth_probability_change":mean(r["truth_probability_change"] for r in members),"median_truth_probability_change":median(r["truth_probability_change"] for r in members)})
    table(out/"cohort-interventions.csv",aggregate)
    pairs=[];labelpairs=[]
    for a,b in itertools.combinations(NAMES,2):
        def tally(cases):
            key=Counter((r[a]==r["correct_sign"],r[b]==r["correct_sign"]) for r in cases)
            return {"both_correct":key[True,True],"a_only":key[True,False],"b_only":key[False,True],"both_wrong":key[False,False],"different_predictions":sum(r[a]!=r[b] for r in cases)}
        summary=tally(rows)
        p=exact_pair(summary["a_only"],summary["b_only"])
        pairs.append({"a":a,"b":b,**summary,"exact_p":p})
        for lab in labels:
            cases=[r for r in rows if r["correct_sign"]==lab]
            labelpairs.append({"a":a,"b":b,"reference":lab,"support":len(cases),**tally(cases)})
    running=0.
    for j,pair in enumerate(sorted(pairs,key=lambda x:x["exact_p"])):
        running=max(running,pair["exact_p"]*(len(pairs)-j))
        pair["holm_adjusted_p"]=min(1.,running)
    table(out/"pair-by-sign.csv",labelpairs)
    first=Counter()
    for i,v in online.items():
        f=v["first_decision"];legal="none" if not f else "correct" if f==v["reference"] else "wrong"
        final="correct" if v["last_frame_prediction"]==v["reference"] else "wrong"
        first[(legal,final)]+=1
    stats={"utc":datetime.now(timezone.utc).isoformat(),"dataset_revision":refs["dataset_revision"],"split_manifest_sha256":refs["split_manifest_sha256"],"n":387,"labels":262,
           "models":[{k:ref[k] for k in ("family","checkpoint_sha256","model_revision","source_commit","run_id")} for ref in refs["models"]],"case_count":len(selected),"signature_model_order":NAMES,
           "correctness_signatures":{k:len(v) for k,v in sorted(by_signature.items())},"pairwise":pairs,"stream_first_then_final":{f"{a}_to_{b}":n for (a,b),n in first.items()},
           "maximum_instrumentation_logit_difference":val_errors,"scope":"Descriptive frozen-model comparisons on the already-open clip-level test; identities of signers unavailable. Exact paired tests assume exchangeable independent clips and Holm adjusts three family-pair tests. Controlled perturbations change the model input or mechanism, sometimes out of distribution."}
    write(out/"results.json",stats)
    if Path(__file__).resolve()!=(out/"analyze.py").resolve():
        shutil.copyfile(__file__,out/"analyze.py")
    print(json.dumps(stats["pairwise"]),flush=True)
    return stats

if __name__=="__main__":
    arguments=argparse.ArgumentParser()
    arguments.add_argument("data_root",type=Path)
    arguments.add_argument("output",type=Path)
    args=arguments.parse_args()
    run(args.data_root,args.output)
