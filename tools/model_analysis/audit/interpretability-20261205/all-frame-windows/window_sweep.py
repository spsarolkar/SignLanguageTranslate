"""Sweep the same three-token body/hand interventions across every corrected test clip.

Writes private, per-position effects with timestamps and per-case peak intervals. All runs are inference only.
"""
from argparse import ArgumentParser
from collections import Counter
import csv
import gzip
import hashlib
import json
import os
from pathlib import Path
import shutil
import time

import numpy as np
import torch
from analyze import GROUPS, NAMES, TENSORS, load_model, read, sha, table


def frame_mapping(family, raw_times, count):
    even=np.rint(np.linspace(0,len(raw_times)-1,60)).astype(int)
    if family=="BiLSTM":
        indices=[[int(i)] for i in even]
    elif family=="Transformer":
        indices=even.reshape(20,3).tolist()
    else:
        indices=[[i] for i in range(0,len(raw_times),3)]
    assert len(indices)==count
    return indices


def run(root,out):
    torch.set_num_threads(1)
    os.umask(0o077)
    out.mkdir(parents=True,exist_ok=True)
    prior_dir=out.parent
    existing=read(prior_dir/"frame-evidence.json")["cases"]
    cases={c["video_id"]:c for c in read(prior_dir/"case-index.json")["cases"]}
    refs=read(root/"comparison/comparison.json")["models"]
    checks={x.split("  ",1)[1]:x.split("  ",1)[0] for x in (root/"data/SHA256SUMS.txt").read_text().splitlines() if x}
    times={}
    for path in sorted((root/"data/data/apple-vision/test").glob("*.jsonl.gz")):
        assert sha(path) == checks[str(path.relative_to(root/"data"))]
        with gzip.open(path,"rt") as file:
            for line in file:
                clip=json.loads(line)
                ts=np.array([fr["timestamp_s"] for fr in clip["frames"]])
                assert len(ts) and np.all(np.diff(ts)>=0)
                times[clip["video_id"]]=(ts-ts[0]).tolist()
    assert times.keys()==cases.keys()
    labels=read(root/"tensors/labels.json")
    group_peaks=[]
    prior_points=total=0
    time_start=time.monotonic()
    stream_path=out/"all-window-effects.jsonl.gz"
    with torch.inference_mode(), gzip.open(stream_path,"wt",compresslevel=6) as file:
        for ref,directory in zip(refs,TENSORS,strict=True):
            family=ref["family"]
            model,_,_=load_model(root/"runs"/ref["run_id"],ref)
            data=root/directory
            hashes=read(data/"dataset.json")["tensor_hashes"]
            for name,digest in hashes.items():
                if name.startswith("test-"):
                    assert sha(data/name)==digest
            ids=read(data/"test-ids.json")
            tensors=np.load(data/"test-x.npy"); truth=np.load(data/"test-y.npy")
            lengths=np.load(data/"test-l.npy") if family!="BiLSTM" else np.full(len(ids),60)
            for i,cid in enumerate(ids):
                n=int(lengths[i])
                x=torch.from_numpy(tensors[i:i+1,:n]); y=int(truth[i]); raw_time=times[cid]
                base=model(x)[0]
                prediction=labels[int(base.argmax())];assert prediction==cases[cid]["predictions"][family] and labels[y]==cases[cid]["reference"]
                alt=base.clone();alt[y]=-torch.inf;competitor=int(alt.argmax())
                p=float(base.softmax(-1)[y]); m=float(base[y]-base[competitor])
                raw=frame_mapping(family, raw_time, n)
                time_s=[sum(raw_time[j] for j in sample)/len(sample) for sample in raw]
                record={"video_id":cid,"reference":labels[y],"model":family,"baseline_label":prediction,"reference_probability":p,
                        "reference_margin":m,"reference_competitor":labels[competitor],"source_indices":raw,"source_time_s":raw_time,
                        "token_time_s":time_s,"groups":{}}
                rng=torch.arange(n)
                window=(rng[:,None]-rng[None,:]).abs()<=1
                for group,(a,b) in {"all":(0,180),**GROUPS}.items():
                    altered=x.expand(n,-1,-1).clone()
                    altered[:,:,a:b].masked_fill_(window[:,:,None],0)
                    test=model(altered)
                    ps=(p-test.softmax(-1)[:,y]).numpy()
                    ms=(m-(test[:,y]-test[:,competitor])).numpy()
                    winners=test.argmax(-1).tolist()
                    prior=existing.get(cid)
                    if prior:
                        previous=prior["models"][family]["window_truth_probability_drop"][group]
                        assert np.allclose(ps,previous,atol=3e-5,rtol=0)
                        prior_points+=n
                    record["groups"][group]=dict(reference_probability_drop=[round(float(v),7) for v in ps],
                                                reference_margin_drop=[round(float(v),6) for v in ms],
                                                perturbed_top1_index=winners)
                    for value_kind,values in (("reference_probability_drop",ps),("reference_margin_drop",ms)):
                        j=int(values.argmax())
                        picked=sorted({idx for sample in raw[max(0,j-1):j+2] for idx in sample})
                        group_peaks.append(dict(video_id=cid,reference=labels[y],model=family,signature=cases[cid]["signature"],
                                                baseline_prediction=prediction,reference_competitor=labels[competitor],group=group,
                                                peak_by=value_kind,base_reference_probability=p,base_reference_margin=m,
                                                center_token=j,center_s=time_s[j],start_s=raw_time[picked[0]],end_s=raw_time[picked[-1]],
                                                raw_indices=" ".join(str(idx) for idx in picked),
                                                peak_reference_probability_drop=float(ps[j]),peak_reference_margin_drop=float(ms[j]),
                                                perturbed_prediction=labels[winners[j]]))
                    total+=n
                file.write(json.dumps(record,allow_nan=False,separators=(",",":"))+"\n")
            print(family,len(ids),"cases finished,",round(time.monotonic()-time_start,2),"seconds",flush=True)
    table(out/"peak-windows.csv",group_peaks)
    assert len(group_peaks)==387*3*4*2
    assert prior_points>0
    shutil.copyfile(root/"tensors/labels.json",out/"labels.json")
    if Path(__file__).resolve()!=(out/"window_sweep.py").resolve():
        shutil.copyfile(__file__,out/"window_sweep.py")
    shutil.copyfile(prior_dir/"analyze.py",out/"analyze.py")
    # Re-read the complete compressed product and independently check peak selection and indexes.
    with gzip.open(stream_path,"rt") as file:
        by_id={(r["video_id"],r["model"]):r for r in map(json.loads,file)}
    assert len(by_id)==387*3
    join={(r["video_id"],r["model"],r["group"],r["peak_by"]):r for r in group_peaks}
    observed=0
    for (cid,model),r in by_id.items():
        assert r["baseline_label"]==cases[cid]["predictions"][model]
        for group,columns in r["groups"].items():
            n=len(r["token_time_s"])
            assert all(len(v)==n for v in columns.values())
            assert all(0<=j<262 for j in columns["perturbed_top1_index"])
            observed+=n
            for kind in ["reference_probability_drop","reference_margin_drop"]:
                peak=join[(cid,model,group,kind)]
                assert abs(max(columns[kind])-columns[kind][peak["center_token"]])<2e-6
                assert peak["start_s"]<=peak["center_s"]+1e-10<=peak["end_s"]+1e-9
    assert observed==total
    status=dict(held_out_clips=387,trained_models=3,clip_model_cases=len(by_id),groups_per_case=4,perturbed_windows=total,
                region_peaks=len(group_peaks),nine_case_prior_window_values_reproduced=prior_points,
                maximum_prior_probability_drop_tolerance=3e-5,elapsed_seconds=round(time.monotonic()-time_start,2),
                reference="Dataset label, independently of correctness.",source_frame="Zero-based ordinals; seconds from first captured frame.",
                interpretation="Empirical sensitivity to zeroing centered x, y and confidence at three model input positions; centering retained. A peak ranks interventions within a single group, clip and model, not a linguistic cause or a calibrated probability. Confidence differences use the model softmax, while reference margin comparisons hold the strongest native nonreference class fixed.")
    (out/"validation.json").write_text(json.dumps(status,indent=2)+"\n")
    print(json.dumps(status),flush=True)

if __name__ == "__main__":
    args=ArgumentParser()
    args.add_argument("data_root",type=Path)
    args.add_argument("output",type=Path)
    cfg=args.parse_args()
    run(cfg.data_root,cfg.output)
