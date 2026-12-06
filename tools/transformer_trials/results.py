import json,os
import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt
import torch
from torch.nn import functional as F

def metrics(logits, y):
    probabilities = torch.softmax(logits, dim=1)
    if not torch.isfinite(probabilities).all():
        raise ArithmeticError("Non-finite model output")
    predictions = probabilities.argmax(dim=1)
    count = logits.shape[1]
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


def save_history(out, history):
    temp = out / "metrics.jsonl.new"
    temp.write_text("".join(json.dumps(r, allow_nan=False) + "\n" for r in history))
    os.replace(temp, out / "metrics.jsonl")


