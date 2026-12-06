"""Factorial retrospective test of temporal sampling and attention direction with fixed weights.

Run next to analyze.py, with the same DATA_ROOT and OUTPUT_DIRECTORY arguments.
"""
import argparse
import csv
import shutil
from pathlib import Path

import numpy as np
import torch

from analyze import NAMES, TENSORS, load_model, read, sha, table


def run(root, output):
    refs = read(root / "comparison/comparison.json")["models"][1:]
    labels = read(root / "tensors/labels.json")
    replay = root / "private-audits/2026-12-05-full-split-replay/all-clips-top1.csv"
    with replay.open() as file:
        prior = {(r["split"], r["clip_id"]): r for r in csv.DictReader(file)}
    rows, summaries = [], []
    torch.set_num_threads(1)
    with torch.inference_mode():
        for ref in refs:
            model, _, _ = load_model(root / "runs" / ref["run_id"], ref)
            trained_causal = model.causal
            for split in ["validation", "test"]:
                for sampling, directory in zip(["resampled_and_pooled", "every_third_frame"], TENSORS[1:], strict=True):
                    data = root / directory
                    hashes = read(data / "dataset.json")["tensor_hashes"]
                    for suffix in ["x.npy", "y.npy", "l.npy", "ids.json"]:
                        name = f"{split}-{suffix}"
                        assert sha(data / name) == hashes[name]
                    ids = read(data / f"{split}-ids.json")
                    x = np.load(data / f"{split}-x.npy")
                    y = np.load(data / f"{split}-y.npy")
                    lengths = np.load(data / f"{split}-l.npy")
                    assert len(ids) == (387 if split == "test" else 486)
                    for causal in [False, True]:
                        model.causal = causal
                        correct = wins = losses = switches = 0
                        native = (trained_causal == causal and (sampling == "every_third_frame") == causal)
                        for i, clip in enumerate(ids):
                            source = prior[(split, clip)]
                            assert source["correct_sign"] == labels[int(y[i])]
                            sample = torch.from_numpy(x[i:i+1, :int(lengths[i])])
                            prediction = labels[int(model(sample)[0].argmax())]
                            base = source[ref["family"]]
                            ok = prediction == source["correct_sign"]
                            old_ok = base == source["correct_sign"]
                            if native:
                                assert prediction == base
                            wins += int(ok and not old_ok)
                            losses += int(old_ok and not ok)
                            switches += int(prediction != base)
                            correct += int(ok)
                            rows.append(dict(split=split, video_id=clip, reference=labels[int(y[i])], checkpoint=ref["family"],
                                             sampling=sampling, attention="causal" if causal else "full",
                                             native_prediction=base, prediction=prediction, is_native=int(native)))
                        summaries.append(dict(split=split, checkpoint=ref["family"], sampling=sampling,
                                              attention="causal" if causal else "full", native=int(native), n=len(ids),
                                              correct=correct, corrected_vs_native=wins, lost_vs_native=losses,
                                              switched_vs_native=switches))
            model.causal = trained_causal
    table(output / "matched-sampling-mask.csv", rows)
    table(output / "matched-sampling-mask-summary.csv", summaries)
    if Path(__file__).resolve() != (output / "cross_controls.py").resolve():
        shutil.copyfile(__file__, output / "cross_controls.py")
    for row in summaries:
        print(row["split"], row["checkpoint"], row["sampling"], row["attention"], row["correct"], row["n"])


if __name__ == "__main__":
    parser=argparse.ArgumentParser()
    parser.add_argument("data_root", type=Path)
    parser.add_argument("output", type=Path)
    args=parser.parse_args()
    run(args.data_root, args.output)
