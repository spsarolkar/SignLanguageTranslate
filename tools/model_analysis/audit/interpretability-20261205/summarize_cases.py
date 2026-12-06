"""Join every held-out model decision with paired diagnoses and observed keypoint coverage."""
from argparse import ArgumentParser
import csv
import gzip
import json
from pathlib import Path
from statistics import mean, median
import shutil

from analyze import GROUPS, NAMES, read, sha, table, write


def run(root, out):
    cases = read(out / "case-index.json")["cases"]
    with (out / "perturbations.csv").open() as file:
        by_case = {}
        for row in csv.DictReader(file):
            by_case.setdefault((row["video_id"], row["model"]), {})[row["intervention"]] = row
    with (out / "matched-sampling-mask.csv").open() as file:
        crossed = {(r["video_id"], r["checkpoint"], r["sampling"], r["attention"]): r["prediction"] for r in csv.DictReader(file) if r["split"] == "test"}
    from importlib.util import spec_from_file_location, module_from_spec
    ref = read(root / "comparison/comparison.json")["models"][0]
    spec = spec_from_file_location("classifier_for_landmarks", root / "runs" / ref["run_id"] / "classifier.py")
    mod = module_from_spec(spec)
    spec.loader.exec_module(mod)
    coverage = {}
    checks = {x.split("  ",1)[1]:x.split("  ",1)[0] for x in (root / "data/SHA256SUMS.txt").read_text().splitlines() if x}
    for file in sorted((root / "data/data/apple-vision/test").glob("*.jsonl.gz")):
        assert sha(file) == checks[str(file.relative_to(root / "data"))]
        with gzip.open(file, "rt") as f:
            for line in f:
                clip = json.loads(line)
                group_counts = {}
                for name, (lo,hi) in GROUPS.items():
                    count = sum(len({p["id"] for p in (fr.get(name) or []) if p["id"] in mod.INDEX[name] and p["confidence"] > 0}) for fr in clip["frames"])
                    number = len(clip["frames"]) * ((hi-lo)//3)
                    group_counts[name + "_observed_fraction"] = round(count / number, 5)
                coverage[clip["video_id"]] = {"raw_frames":len(clip["frames"]), **group_counts}
    assert set(coverage) == {c["video_id"] for c in cases}
    records=[]
    for case in cases:
        for name in NAMES:
            vid, reference, signature = case["video_id"], case["reference"], case["signature"]
            rows=by_case[(vid,name)]
            def lowest_margin(options):
                return min(options, key=lambda k: float(rows[k]["prediction_margin_change"]))
            anatomy=lowest_margin(["mask_body","mask_left_hand","mask_right_hand"])
            quarter=lowest_margin([f"hold_quarter_{i}" for i in range(1,5)])
            numerator = {f"prediction_{m.replace(' ','_')}": case["predictions"][m] for m in NAMES}
            result=dict(video_id=vid,reference=reference,model=name,signature=signature,**numerator,**coverage[vid])
            for label, chosen in [("largest_anatomical_margin_loss",anatomy),("largest_quarter_margin_loss",quarter)]:
                result[label]=chosen
                result[label+"_signed_delta"]=float(rows[chosen]["prediction_margin_change"])
                result[label+"_prediction"]=rows[chosen]["prediction"]
            result["reverse_prediction"]=rows["reverse_tokens"]["prediction"]
            result["uniform_attention_prediction"]=""
            result["swap_mask_only_prediction"]=""
            result["swap_sampling_only_prediction"]=""
            if name != NAMES[0]:
                stream = name==NAMES[2]
                sample = ["resampled_and_pooled","every_third_frame"]
                result["uniform_attention_prediction"]=rows["attention_uniform"]["prediction"]
                result["swap_mask_only_prediction"]=crossed[(vid,name,sample[stream],"full" if stream else "causal")]
                result["swap_sampling_only_prediction"]=crossed[(vid,name,sample[not stream],"causal" if stream else "full")]
            records.append(result)
    table(out / "case-diagnoses.csv",records)
    by_sig={}
    for case in cases:
        by_sig.setdefault(case["signature"], []).append(coverage[case["video_id"]])
    summary=[]
    for scope,group in sorted(by_sig.items()):
        stat={"signature":scope, "n":len(group)}
        for field in ("raw_frames",*[name+"_observed_fraction" for name in GROUPS]):
            stat[field+"_mean"]=mean(x[field] for x in group)
            stat[field+"_median"]=median(x[field] for x in group)
        summary.append(stat)
    table(out / "tracking-by-cohort.csv",summary)
    if Path(__file__).resolve() != (out/"summarize_cases.py").resolve():
        shutil.copyfile(__file__, out/"summarize_cases.py")

if __name__ == "__main__":
    args=ArgumentParser()
    args.add_argument("data_root",type=Path)
    args.add_argument("output",type=Path)
    parsed=args.parse_args()
    run(parsed.data_root,parsed.output)
