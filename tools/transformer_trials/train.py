"""Single Mac experiment, selected by validation loss and evaluated once on held-out clips."""

import argparse
import fcntl
import gzip
import json
import math
import os
import platform
import random
import shutil
import sys
import time
import traceback
from datetime import datetime, timezone
from pathlib import Path

import numpy as np
import torch
from safetensors.torch import load_file, save_file
from torch.nn import functional as F

from classifier import CAUSAL, Classifier, trace_loaded, tokens
from results import metrics, curves, save_history
from prepare import COUNTS, REV, dump, sha, prepare, preprocessing, raw_rows

CONFIG = {
    "family": "Transformer",
    "heads": 4,
    "layers": 2,
    "feedforward": 128,
    "framework": "pytorch",
    "classes": 262,
    "projection": 64,
    "positional_encoding": "sinusoidal",
    "dropout": 0.2,
    "seed": 20261204,
    "batch_size": 64,
    "learning_rate": 0.001,
    "weight_decay": 0.0001,
    "optimizer": "AdamW",
    "gradient_clip": 1.0,
    "criterion": "cross_entropy",
    "selection": "minimum complete validation loss",
    "min_delta": 0.0001,
    "patience_epochs": 10,
    "device": "cpu",
    "threads": 4,
    "input_width": 180,
    "output": "closed-set class logits",
    "augmentation": "none",
}


def now():
    return datetime.now(timezone.utc).isoformat()


def evaluate(model, x, lengths, y, batch):
    model.eval()
    with torch.inference_mode():
        batches = []
        for start in range(0, len(y), batch):
            size = lengths[start:start+batch]
            batches.append(model(x[start:start+batch,:int(size.max())],size))
    return metrics(torch.cat(batches),y)


def read_tensor(root, split):
    return tuple(
        torch.from_numpy(np.load(root / f"{split}-{key}.npy", allow_pickle=False))
        for key in ["x", "l", "y"]
    )


def train(root, out, source_commit, family):
    corpus = prepare(root,family)
    data = json.loads((corpus / "dataset.json").read_text())
    labels = json.loads((corpus / "labels.json").read_text())
    cfg = dict(CONFIG,family=family)
    cfg["temporal_input"] = preprocessing(family)["time"]
    if family==CAUSAL:
        cfg["commitment"] = {"tick_seconds":0.25, "same_top1_ticks":3, "confidence_floor":None, "first_tick_seconds":0}
    for name in ["classifier.py", "train.py", "prepare.py","results.py"]:
        src = Path(__file__).with_name(name); target=out/name
        if target.exists() and sha(target)!=sha(src):
            raise ValueError("Changed source for existing run: "+name)
        if not target.exists():shutil.copyfile(src,target)
    for name,obj in [("config.json",cfg),("labels.json",labels),("preprocessing.json",preprocessing(family)),("dataset.json",data)]:
        target=out/name
        if target.exists() and json.loads(target.read_text())!=obj:
            raise ValueError("Changed experiment contract: "+name)
        dump(target,obj)
    state_path = out / "run.json"
    prior = json.loads(state_path.read_text()) if state_path.exists() else {}
    if prior.get("status") == "complete":
        print("Already complete.")
        return
    if prior.get("source_commit", source_commit) != source_commit:
        raise ValueError("Source commit changed during continuation")
    torch.set_num_threads(cfg["threads"])
    torch.set_num_interop_threads(1)
    torch.use_deterministic_algorithms(True)
    random.seed(cfg["seed"])
    np.random.seed(cfg["seed"])
    torch.manual_seed(cfg["seed"])
    generator = torch.Generator().manual_seed(cfg["seed"])
    model = Classifier(cfg)
    optimizer = torch.optim.AdamW(
        model.parameters(), lr=cfg["learning_rate"], weight_decay=cfg["weight_decay"]
    )
    train_x, train_l, train_y = read_tensor(corpus, "train")
    val_x, val_l, val_y = read_tensor(corpus, "validation")
    history = []
    best_loss = math.inf
    anchor = math.inf
    best_epoch = 0
    wait = 0
    updates = 0
    best = None
    state = {
        "run_id": out.name,
        "status": "training",
        "device": "cpu",
        "processor": platform.machine(),
        "torch_version": str(torch.__version__),
        "dataset_revision": REV,
        "source_commit": source_commit,
        "seed": cfg["seed"],
        "started_utc": prior.get("started_utc", now()),
        "pid": os.getpid(),
        "epoch": 0,
        "best_epoch": 0,
        "best_val_loss": None,
        "best_sha256": None,
        "optimizer_updates": 0,
        "parameters": sum(p.numel() for p in model.parameters()),
        "stop_reason": None,
    }

    def beat(**fields):
        state.update(fields)
        state["heartbeat_utc"] = now()
        dump(state_path, state)

    if (out / "latest.pt").exists():
        saved = torch.load(out / "latest.pt", map_location="cpu", weights_only=True)
        if saved["source_commit"] != source_commit or saved["dataset_revision"] != REV:
            raise ValueError("Resume lineage mismatch")
        model.load_state_dict(saved["model"])
        optimizer.load_state_dict(saved["optimizer"])
        torch.set_rng_state(saved["rng"])
        generator.set_state(saved["generator"])
        history = saved["history"]
        best = saved["best"]
        best_loss = saved["best_loss"]
        best_epoch = saved["best_epoch"]
        anchor = saved["anchor"]
        wait = saved["wait"]
        updates = saved["updates"]
        save_file(best, out / "best.safetensors.new")
        os.replace(out / "best.safetensors.new", out / "best.safetensors")
        save_history(out, history)
        beat(
            epoch=len(history),
            best_epoch=best_epoch,
            best_val_loss=best_loss,
            best_sha256=sha(out / "best.safetensors"),
            optimizer_updates=updates,
        )
    beat()
    try:
        while wait < cfg["patience_epochs"]:
            start = time.monotonic()
            epoch = len(history) + 1
            model.train()
            order = torch.randperm(len(train_y), generator=generator)
            correct = 0
            loss_sum = 0.0
            grad_sum = 0.0
            batch_count = 0
            batch = cfg["batch_size"]
            for batch_no, idx in enumerate(order.split(batch), 1):
                optimizer.zero_grad(set_to_none=True)
                lengths = train_l[idx]
                logits = model(train_x[idx,:int(lengths.max())],lengths)
                loss = F.cross_entropy(logits, train_y[idx])
                if not torch.isfinite(loss):
                    raise ArithmeticError("Non-finite training loss")
                loss.backward()
                grad = torch.nn.utils.clip_grad_norm_(
                    model.parameters(), cfg["gradient_clip"], error_if_nonfinite=True
                )
                optimizer.step()
                updates += 1
                grad_sum += float(grad)
                batch_count += 1
                loss_sum += float(loss.detach()) * len(idx)
                correct += int((logits.detach().argmax(1) == train_y[idx]).sum())
                if batch_no == 1 or batch_no % 10 == 0:
                    beat(
                        optimizer_updates=updates,
                        current_epoch=epoch,
                        epoch_batch=batch_no,
                        last_batch_loss=float(loss.detach()),
                    )
            val, *_ = evaluate(model, val_x, val_l, val_y, batch)
            elapsed = time.monotonic() - start
            if not math.isfinite(val["loss"]):
                raise ArithmeticError("Non-finite validation loss")
            if val["loss"] < best_loss:
                best_loss = val["loss"]
                best_epoch = epoch
                best = {
                    name: value.detach().cpu().clone()
                    for name, value in model.state_dict().items()
                }
            if val["loss"] < anchor - cfg["min_delta"]:
                anchor = val["loss"]
                wait = 0
            else:
                wait += 1
            history.append(
                {
                    "epoch": epoch,
                    "train_loss": loss_sum / len(train_y),
                    "train_top1": correct / len(train_y),
                    "val_loss": val["loss"],
                    "val_top1": val["top1"],
                    "val_top5": val["top5"],
                    "val_macro_f1": val["macro_f1"],
                    "val_count": val["count"],
                    "lr": optimizer.param_groups[0]["lr"],
                    "gradient_norm_mean": grad_sum / batch_count,
                    "clips_per_second": len(train_y) / elapsed,
                    "elapsed_seconds": elapsed,
                    "optimizer_updates": updates,
                    "best_epoch": best_epoch,
                    "epochs_without_improvement": wait,
                }
            )
            checkpoint = {
                "model": model.state_dict(),
                "optimizer": optimizer.state_dict(),
                "rng": torch.get_rng_state(),
                "generator": generator.get_state(),
                "history": history,
                "best": best,
                "best_loss": best_loss,
                "best_epoch": best_epoch,
                "anchor": anchor,
                "wait": wait,
                "updates": updates,
                "source_commit": source_commit,
                "dataset_revision": REV,
            }
            torch.save(checkpoint, out / "latest.pt.new")
            os.replace(out / "latest.pt.new", out / "latest.pt")
            if best_epoch == epoch:
                save_file(best, out / "best.safetensors.new")
                os.replace(out / "best.safetensors.new", out / "best.safetensors")
            save_history(out, history)
            curves(out, history)
            beat(
                epoch=epoch,
                best_epoch=best_epoch,
                best_val_loss=best_loss,
                optimizer_updates=updates,
                best_sha256=sha(out / "best.safetensors"),
                epochs_without_improvement=wait,
            )
            print(json.dumps(history[-1]), flush=True)
        beat(status="evaluating", stop_reason="validation_plateau")
        model.load_state_dict(best)
        model.eval()
        restored = Classifier(cfg)
        restored.load_state_dict(load_file(out / "best.safetensors"))
        restored.eval()
        with torch.inference_mode():
            delta = float((model(val_x[:8],val_l[:8]) - restored(val_x[:8],val_l[:8])).abs().max())
        if delta != 0.0:
            raise ArithmeticError("Selected weights changed on reload")
        test_x, test_l, test_y = read_tensor(corpus, "test")
        test_ids = json.loads((corpus / "test-ids.json").read_text())
        aggregate, matrix, precision, recall, f1, score, rank = evaluate(
            restored, test_x, test_l, test_y, cfg["batch_size"]
        )
        aggregate.update(
            {
                "checkpoint_sha256": state["best_sha256"],
                "reload_parity": True,
                "reload_max_abs_diff": delta,
                "best_epoch": best_epoch,
                "dataset_revision": REV,
                "classes": len(labels),
            }
        )
        dump(out / "test-metrics.json", aggregate)
        dump(
            out / "confusion-matrix.json",
            {
                "labels": labels,
                "rows": "true",
                "columns": "predicted",
                "counts": matrix.tolist(),
            },
        )
        dump(
            out / "per-class.json",
            [
                {
                    "label": word,
                    "support": int(matrix[i].sum()),
                    "precision": float(precision[i]),
                    "recall": float(recall[i]),
                    "f1": float(f1[i]),
                }
                for i, word in enumerate(labels)
            ],
        )
        rows = [
            {
                "clip_id": clip,
                "label": labels[t],
                "top5": [
                    {"label": labels[i], "probability": float(p)}
                    for i, p in zip(ri, si)
                ],
            }
            for clip, t, ri, si in zip(test_ids, test_y, rank, score)
        ]
        (out / "test-predictions.jsonl").write_text(
            "".join(json.dumps(row) + "\n" for row in rows)
        )
        first = rows[0]
        shard = next(
            iter(sorted((root / "data/data/apple-vision/test").glob("*.jsonl.gz")))
        )
        raw = json.loads(next(gzip.open(shard, "rt")))
        if raw["video_id"] != first["clip_id"]:
            raise ValueError("Preview test example identity mismatch")
        dump(
            out / "preview-input.json",
            {
                "clip_id": first["clip_id"],
                "label": first["label"],
                "expected_top5": first["top5"],
                "frames": raw["frames"],
            },
        )
        if model.causal:
            streaming_report(root,out,restored,labels,rows)
        beat(status="complete", stop_reason="validation_plateau", finished_utc=now())
        print("Complete", aggregate, flush=True)
    except Exception as exc:
        beat(status="failed", stop_reason=f"{type(exc).__name__}: {exc}")
        raise


def streaming_report(root,out,model,labels,predictions):
    # Freeze activation timing against real presentation timestamps. Emit every test
    # clip, including abstentions, so aggregate measures have auditable denominators.
    traces=[]; latency=[]; wrong=0; correct=0; wrong_early=0
    inference_seconds=0.0; total_steps=0; max_error=0.0
    for raw, expected in zip(raw_rows(root,"test"), predictions, strict=True):
        if raw["video_id"] != expected["clip_id"]: raise ValueError("Wrong replay clip")
        started=time.perf_counter()
        trace=trace_loaded(model,labels,raw["frames"])
        inference_seconds+=time.perf_counter()-started
        total_steps+=(len(raw["frames"])+2)//3
        if [p["label"] for p in trace["final_top5"]]!=[p["label"] for p in expected["top5"]]:
            raise ArithmeticError("Incremental final class ordering differs from batch inference")
        max_error=max(max_error,max(abs(a["probability"]-b["probability"]) for a,b in zip(trace["final_top5"],expected["top5"])))
        if max_error>0.00002: raise ArithmeticError("Incremental terminal inference exceeded parity tolerance")
        commit=trace["commit"]
        if commit:
            latency.append(commit["time_s"])
            if commit["label"]==expected["label"]:
                correct+=1
            else:
                wrong+=1
                wrong_early+=int(commit["time_s"] < trace["duration_s"]-1e-8)
        traces.append(dict(trace, clip_id=expected["clip_id"],label=expected["label"]))
    n=len(traces);assigned=correct+wrong
    def times(x):
        return {"median_s":float(np.median(x)) if x else None,"p90_s":float(np.percentile(x,90)) if x else None}
    with (out/"streaming-predictions.jsonl").open("w") as f:
        for row in traces:f.write(json.dumps(row,allow_nan=False)+"\n")
    dump(out/"streaming-metrics.json",{
        "protocol":"0.25s ticks from first received frame; first three successive identical top-1 predictions commit. No confidence floor; uncommitted is a separate outcome.",
        "clips":n,"committed":assigned,"correct_commitments":correct,"wrong_commitments":wrong,
        "wrong_strictly_before_last_frame":wrong_early,"abstentions":n-assigned,"coverage":assigned/n,
        "correct_commit_fraction_all":correct/n,"wrong_commit_fraction_all":wrong/n,
        "wrong_fraction_among_committed":wrong/assigned if assigned else None,"commit_latency":times(latency),
        "correct_commit_latency":times([v["commit"]["time_s"] for v in traces if v["commit"] and v["commit"]["label"]==v["label"]]),
        "online_full_prediction_max_abs_error":max_error,"online_steps":total_steps,"replay_cpu_seconds":inference_seconds,
        "mean_cpu_ms_per_step_including_preprocessing_and_event_bookkeeping":1000*inference_seconds/total_steps})
if __name__ == "__main__":
    p = argparse.ArgumentParser()
    p.add_argument("root", type=Path)
    p.add_argument("run_id")
    p.add_argument("source_commit")
    p.add_argument("family",choices=["Transformer",CAUSAL])
    a = p.parse_args()
    os.umask(0o077)
    run = a.root / "runs" / a.run_id
    run.mkdir(parents=True, exist_ok=True)
    with (a.root / "training.lock").open("a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            sys.exit("Another Mac training job owns the slot")
        train(a.root, run, a.source_commit,a.family)
