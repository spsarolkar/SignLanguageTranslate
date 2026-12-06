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

import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt
import numpy as np
import torch
from safetensors.torch import load_file, save_file
from torch.nn import functional as F

from classifier import Classifier, PREPROCESSING
from prepare import COUNTS, REV, dump, sha

CONFIG = {
    "family": "BiLSTM",
    "framework": "pytorch",
    "classes": 262,
    "projection": 64,
    "hidden": 64,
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
    "input_shape": [60, 180],
    "output": "closed-set class logits",
    "augmentation": "none",
}


def now():
    return datetime.now(timezone.utc).isoformat()


def metrics(logits, y):
    probabilities = torch.softmax(logits, dim=1)
    if not torch.isfinite(probabilities).all():
        raise ArithmeticError("Non-finite model output")
    predictions = probabilities.argmax(dim=1)
    count = CONFIG["classes"]
    matrix = torch.bincount(y * count + predictions, minlength=count * count).reshape(
        count, count
    )
    support = matrix.sum(1)
    true = matrix.diag()
    predicted = matrix.sum(0)
    precision = true / predicted.clamp(min=1)
    recall = true / support.clamp(min=1)
    f1 = 2 * true / (support + predicted).clamp(min=1)
    score, rank = probabilities.topk(5, dim=1)
    aggregate = {
        "count": len(y),
        "loss": float(F.cross_entropy(logits, y)),
        "top1": float((predictions == y).double().mean()),
        "top5": float((rank == y[:, None]).any(1).double().mean()),
        "macro_f1": float(f1.mean()),
    }
    return aggregate, matrix, precision, recall, f1, score, rank


def evaluate(model, x, y, batch):
    model.eval()
    with torch.inference_mode():
        logits = torch.cat(
            [model(x[start : start + batch]) for start in range(0, len(y), batch)]
        )
    return metrics(logits, y)


def curves(out, history):
    epochs = [r["epoch"] for r in history]
    fig, (loss, accuracy) = plt.subplots(1, 2, figsize=(10, 4), layout="constrained")
    for name, key, ax in [
        ("Train loss", "train_loss", loss),
        ("Validation loss", "val_loss", loss),
        ("Train top-1", "train_top1", accuracy),
        ("Validation top-1", "val_top1", accuracy),
        ("Validation macro-F1", "val_macro_f1", accuracy),
    ]:
        ax.plot(
            epochs,
            [r[key] for r in history],
            label=name,
            marker="." if len(epochs) < 3 else None,
        )
        ax.set_xlabel("Completed epoch")
        ax.legend()
    loss.set_ylabel("Cross-entropy")
    accuracy.set_ylabel("Fraction")
    accuracy.set_ylim(0, 1)
    fig.savefig(out / "learning-curves.new.png", dpi=145)
    plt.close(fig)
    os.replace(out / "learning-curves.new.png", out / "learning-curves.png")


def read_tensor(root, split):
    return tuple(
        torch.from_numpy(np.load(root / f"{split}-{key}.npy", allow_pickle=False))
        for key in ["x", "y"]
    )


def save_history(out, history):
    temp = out / "metrics.jsonl.new"
    temp.write_text("".join(json.dumps(r, allow_nan=False) + "\n" for r in history))
    os.replace(temp, out / "metrics.jsonl")


def train(root, out, source_commit):
    corpus = root / "tensors"
    data = json.loads((corpus / "dataset.json").read_text())
    label_path = corpus / "labels.json"
    labels = json.loads(label_path.read_text())
    cfg = CONFIG
    if (
        data["revision"] != REV
        or data["counts"] != COUNTS
        or len(labels) != cfg["classes"]
        or sha(Path(__file__).with_name("classifier.py"))
        != data["preprocessing_source_sha256"]
    ):
        raise ValueError("Dataset or preprocessing identity changed")
    for name, digest in data["tensor_hashes"].items():
        if sha(corpus / name) != digest:
            raise ValueError("Prepared dataset hash mismatch " + name)
    for name in ["classifier.py", "train.py", "prepare.py"]:
        src = Path(__file__).with_name(name)
        target = out / name
        if target.exists() and sha(target) != sha(src):
            raise ValueError("Changed source for existing run: " + name)
        if not target.exists():
            shutil.copyfile(src, target)
    for name, obj in [
        ("config.json", cfg),
        ("labels.json", labels),
        ("preprocessing.json", PREPROCESSING),
        ("dataset.json", data),
    ]:
        target = out / name
        if target.exists() and json.loads(target.read_text()) != obj:
            raise ValueError("Changed run contract: " + name)
        dump(target, obj)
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
    train_x, train_y = read_tensor(corpus, "train")
    val_x, val_y = read_tensor(corpus, "validation")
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
                logits = model(train_x[idx])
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
            val, *_ = evaluate(model, val_x, val_y, batch)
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
            delta = float((model(val_x[:8]) - restored(val_x[:8])).abs().max())
        if delta != 0.0:
            raise ArithmeticError("Selected weights changed on reload")
        test_x, test_y = read_tensor(corpus, "test")
        test_ids = json.loads((corpus / "test-ids.json").read_text())
        aggregate, matrix, precision, recall, f1, score, rank = evaluate(
            restored, test_x, test_y, cfg["batch_size"]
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
        beat(status="complete", stop_reason="validation_plateau", finished_utc=now())
        print("Complete", aggregate, flush=True)
    except Exception as exc:
        beat(status="failed", stop_reason=f"{type(exc).__name__}: {exc}")
        raise


if __name__ == "__main__":
    p = argparse.ArgumentParser()
    p.add_argument("root", type=Path)
    p.add_argument("run_id")
    p.add_argument("source_commit")
    a = p.parse_args()
    os.umask(0o077)
    run = a.root / "runs" / a.run_id
    run.mkdir(parents=True, exist_ok=True)
    with (a.root / "training.lock").open("a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            sys.exit("Another Mac training job owns the slot")
        train(a.root, run, a.source_commit)
