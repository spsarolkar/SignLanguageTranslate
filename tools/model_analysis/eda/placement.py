"""Final-clip validation controls for the possible role of the wrist anchor and redundant wrist tracks."""
import gzip
import json
import os
from pathlib import Path
import numpy as np
import torch
from motion import NAMES,load_registered
from trials import sha,write
MODES=('unchanged','center_hand','center_hand_and_body_wrist','center_body_wrist_only','reverse_wrist_path_and_body_wrist')
def vector(frames,mode):
    new=frames.copy()
    if mode=='unchanged':return new
    for offset,bodywrist in [(18,10),(39,11)]:
        track=frames[:,offset,:]
        times=np.flatnonzero(track[:,2]>0)
        if not len(times):continue
        observed=track[times,:2]
        if mode=='reverse_wrist_path_and_body_wrist': delta=observed[::-1]-observed
        else:delta=observed.mean(axis=0)-observed
        for i,shift in zip(times,delta):
            if mode!='center_body_wrist_only':
                hand=new[i,offset:offset+21];valid=hand[:,2]>0; hand[valid,:2]+=shift
            if mode in ('center_hand_and_body_wrist','center_body_wrist_only','reverse_wrist_path_and_body_wrist') and new[i,bodywrist,2]>0:
                new[i,bodywrist,:2]+=shift
    assert np.array_equal(new[:,:,2],frames[:,:,2])
    return new
def main(root,out):
    torch.set_num_threads(2);os.umask(0o077)
    reg=json.loads((root/'private-audits/interpretability-20261205/results.json').read_text())
    normalized={}; check={}
    for ref in reg['models']:
        check[ref['family']]=load_registered(root/'runs'/ref['run_id'],ref)
    labels=json.loads((root/'tensors/labels.json').read_text())
    expected={r['clip_id']:r for r in (json.loads(l) for l in (root/'private-audits/2026-12-05-full-split-replay/per-clip-predictions.jsonl').read_text().splitlines()) if r['split']=='validation'}
    ledger=json.loads((out/'sources.json').read_text())['private_shards']
    mod=check['Transformer'][0]
    for shard in sorted((root/'data/data/apple-vision/validation').glob('*.jsonl.gz')):
        assert ledger[str(shard.relative_to(root/'data'))]==sha(shard)
        with gzip.open(shard,'rt') as file:
            for line in file:
                row=json.loads(line);cid=row['video_id'];normalized[cid]=np.stack([mod.frame_features(f) for f in row['frames']]).reshape(-1,60,3)
    assert set(expected)==set(normalized)
    ids=list(normalized);truth=[r['reference'] for r in (expected[c] for c in ids)];outcome={}
    with torch.inference_mode():
        for mode in MODES:
            inputs={m:[] for m in NAMES}
            for cid in ids:
                x=vector(normalized[cid],mode).reshape(-1,180); sampled=x[np.rint(np.linspace(0,len(x)-1,60)).astype(int)]
                inputs[NAMES[0]].append(sampled);inputs[NAMES[1]].append(sampled.reshape(20,3,180).mean(1));inputs[NAMES[2]].append(x[::3])
            outcome[mode]={}
            for family in NAMES:
                model=check[family][1];pred=[]
                for j in range(0,len(ids),48):
                    xs=list(map(torch.from_numpy,inputs[family][j:j+48]))
                    if family==NAMES[2]:
                        logits=model(torch.nn.utils.rnn.pad_sequence(xs,batch_first=True),torch.tensor(list(map(len,xs))))
                    else:logits=model(torch.stack(xs))
                    pred.extend(labels[ix] for ix in logits.argmax(1).tolist())
                if mode=='unchanged':assert all(p==expected[cid][family]['top5_labels'][0] for p,cid in zip(pred,ids))
                outcome[mode][family]=sum(p==y for p,y in zip(pred,truth))
    print(outcome,flush=True)
    write(out/'wrist-placement-controls.json',{'n':len(ids),'counts':outcome,'scope':'Recorded completed-clip retrospective analysis. Mean anchoring and reversing a wrist trajectory use future data and cannot be used for streaming deployment. Changing the body wrist helps preserve the original hand-to-body-wrist offset but can still distort elbow geometry and create out-of-distribution poses.'})
if __name__=='__main__':
    import sys
    main(Path(sys.argv[1]),Path(sys.argv[2]))
