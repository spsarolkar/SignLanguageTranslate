"""Independently validate the released numeric evidence and original model prediction joins."""
import csv
from collections import Counter
from pathlib import Path
import json
import sys
from math import isclose


def check(folder):
    def read(name):
        return json.loads((folder / name).read_text())
    def rows(name):
        with (folder / name).open() as file:
            return list(csv.DictReader(file))
    results = read("results.json")
    cases = read("case-index.json")["cases"]
    ids = {c["video_id"] for c in cases}
    assert len(ids) == len(cases) == 387
    assert len({c["reference"] for c in cases}) == 262
    signatures = Counter(c["signature"] for c in cases)
    assert signatures == results["correctness_signatures"]
    names = results["signature_model_order"]
    for i, (m,target) in enumerate(zip(names,[330,356,346],strict=True)):
        assert sum(c["predictions"][m] == c["reference"] for c in cases) == target
    by_sign = rows("pair-by-sign.csv")
    assert len(by_sign) == 262 * 3
    for pair in results["pairwise"]:
        sub = [r for r in by_sign if (r["a"],r["b"]) == (pair["a"],pair["b"])]
        for key in ["a_only","b_only","both_correct","both_wrong","different_predictions"]:
            assert sum(int(r[key]) for r in sub) == pair[key]
    controls = rows("perturbations.csv")
    key = {(r["video_id"],r["model"],r["intervention"]) for r in controls}
    assert len(key) == len(controls) == 387*(9+11+11)
    crossed = rows("matched-sampling-mask.csv")
    assert len(crossed) == (387+486)*8
    native = [r for r in crossed if r["is_native"] == "1"]
    assert len(native) == 2*(387+486) and all(r["prediction"] == r["native_prediction"] for r in native)
    diag = rows("case-diagnoses.csv")
    assert len(diag) == 1161 and {r["video_id"] for r in diag} == ids
    detail = read("frame-evidence.json")["cases"]
    assert {c["video_id"] for c in cases if c["frame_evidence"]} == set(detail)
    for i, c in detail.items():
        case = next(r for r in cases if r["video_id"] == i)
        for family, model in c["models"].items():
            tokens = model["tokens"]; length = len(tokens)
            assert model["prediction"] == case["predictions"][family]
            assert isclose(sum(t["margin_contribution"] for t in tokens) + model["bias_margin"], model["full_margin"], abs_tol=2e-4)
            assert all(t["source_frame_indices"] and t["time_s"] >= 0 for t in tokens)
            for v in model["window_truth_probability_drop"].values():
                assert len(v)==length
            for layer in model.get("attention",{}).get("layers",[]):
                assert len(layer["mean_heads"]) == length
                for q, weights in enumerate(layer["mean_heads"]):
                    assert len(weights)==length and isclose(sum(weights),1,abs_tol=1e-4)
                    if family == "Streaming Transformer":
                        assert all(w==0 for w in weights[q+1:])
    return dict(status="passed", test_clips=387, labels=262, test_clip_model_diagnoses=len(diag), paired_sign_rows=len(by_sign),
                controlled_intervention_rows=len(controls), crossed_validation_and_test_rows=len(crossed), native_crossed_predictions_verified=len(native),
                full_frame_cases=len(detail), native_top1_counts=[330,356,346], check="Checks reference and model joins, factorial controls, classifier margins, and causal attention rows.")


if __name__ == "__main__":
    print(json.dumps(check(Path(sys.argv[1])), indent=2))
