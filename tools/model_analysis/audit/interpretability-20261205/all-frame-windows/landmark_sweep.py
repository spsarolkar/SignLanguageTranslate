"""At each anatomical group's most margin-sensitive interval, mask each joint independently.

Run after window_sweep.py, against its output directory. Does not change a checkpoint.
"""
from argparse import ArgumentParser
import csv
import gzip
import json
import os
from pathlib import Path
import shutil

import numpy as np
import torch
from analyze import GROUPS, TENSORS, load_model, read, sha, table


def run(root, out):
    os.umask(0o077)
    with (out/"peak-windows.csv").open() as f:
        peaks={(r["video_id"],r["model"],r["group"]):r for r in csv.DictReader(f)
               if r["peak_by"]=="reference_margin_drop" and r["group"]!="all"}
    assert len(peaks)==387*3*3
    refs=read(root/"comparison/comparison.json")["models"]
    labels=read(out/"labels.json")
    n_rows=0
    top=[]
    torch.set_num_threads(1)
    path=out/"peak-interval-joints.csv.gz"
    with torch.inference_mode(), gzip.open(path,"wt",newline="") as f:
        writer=None
        for ref,directory in zip(refs,TENSORS,strict=True):
            family=ref["family"]
            run=root/"runs"/ref["run_id"]
            model,module,_=load_model(run,ref)
            data=root/directory
            metadata=read(data/"dataset.json")
            assert sha(run/"classifier.py")==metadata["preprocessing_source_sha256"]
            for name,digest in metadata["tensor_hashes"].items():
                if name.startswith("test-"):
                    assert sha(data/name)==digest
            ids=read(data/"test-ids.json")
            x=np.load(data/"test-x.npy");ys=np.load(data/"test-y.npy")
            lengths=np.load(data/"test-l.npy") if family!="BiLSTM" else np.full(len(ids),60)
            joints=module.GROUPS
            for i,cid in enumerate(ids):
                n=int(lengths[i]); y=int(ys[i]); sample=torch.from_numpy(x[i:i+1,:n]); z=model(sample)[0]
                competitor=z.clone();competitor[y]=-torch.inf; k=int(competitor.argmax())
                base_p=float(z.softmax(-1)[y]);base_m=float(z[y]-z[k])
                spec=[]
                all_tests=sample.expand(60,-1,-1).clone()
                for group,names in joints:
                    peak=peaks[(cid,family,group)];j=int(peak["center_token"])
                    assert peak["reference_competitor"]==labels[k] and peak["baseline_prediction"]==labels[int(z.argmax())]
                    for name in names:
                        index=len(spec)
                        all_tests[index,max(0,j-1):j+2,index*3:index*3+3]=0
                        spec.append((group,name,peak))
                assert len(spec)==60
                scores=model(all_tests)
                dps=(base_p-scores.softmax(-1)[:,y]).tolist()
                dms=(base_m-(scores[:,y]-scores[:,k])).tolist()
                winners=scores.argmax(-1).tolist()
                by_group={}
                for j,(group,name,peak) in enumerate(spec):
                    row=dict(video_id=cid,model=family,reference=labels[y],baseline_prediction=peak["baseline_prediction"],
                             reference_competitor=labels[k],group=group,landmark=name,center_token=peak["center_token"],
                             center_s=peak["center_s"],start_s=peak["start_s"],end_s=peak["end_s"],raw_indices=peak["raw_indices"],
                             reference_probability_drop=round(dps[j],7),reference_margin_drop=round(dms[j],6),
                             perturbed_prediction=labels[winners[j]])
                    if writer is None:
                        writer=csv.DictWriter(f,fieldnames=list(row));writer.writeheader()
                    writer.writerow(row);n_rows+=1
                    if group not in by_group or dms[j]>by_group[group][0]:
                        by_group[group]=(dms[j],row)
                top.extend(row for _,row in by_group.values())
    assert n_rows==387*3*60 and len(top)==387*3*3
    table(out/"peak-interval-leading-joint.csv",top)
    # Check sorted and duplicate-best cases from the compressed product.
    seen={}; clip_counts={}
    with gzip.open(path,"rt") as f:
        for r in csv.DictReader(f):
            k=(r["video_id"],r["model"],r["group"])
            seen[k]=max(seen.get(k,-1e20),float(r["reference_margin_drop"]))
            k=k[:2];clip_counts[k]=clip_counts.get(k,0)+1
    assert len(seen)==3483 and len(clip_counts)==1161 and set(clip_counts.values())=={60}
    for r in top:
        assert abs(seen[(r["video_id"],r["model"],r["group"])]-r["reference_margin_drop"]) < 2e-6
    validation=dict(clip_model_pairs=len(clip_counts), individual_joint_interventions=n_rows, leading_joints_at_selected_intervals=len(top),
                    interpretation="One model-input anatomical landmark is zeroed over three tokens at the parent group window with the greatest reference-margin loss. Results are conditional on this selection; they do not scan every joint at every possible time. Other anatomical groups remain unmodified. Coordinate centering is retained, and body-wrist and hand-wrist channels are distinct.")
    (out/"joint-validation.json").write_text(json.dumps(validation,indent=2)+"\n")
    if Path(__file__).resolve() != (out/"landmark_sweep.py").resolve():
        shutil.copyfile(__file__,out/"landmark_sweep.py")
    print(json.dumps(validation),flush=True)

if __name__=="__main__":
    parser=ArgumentParser();parser.add_argument("data_root",type=Path);parser.add_argument("output",type=Path)
    args=parser.parse_args();run(args.data_root,args.output)
