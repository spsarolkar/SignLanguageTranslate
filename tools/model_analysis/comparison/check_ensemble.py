"""Validation-only fixed readout for completed clips. Does the BiLSTM add actionable complementary evidence?"""
import argparse
import hashlib
import importlib.util
import json
import os
from pathlib import Path

import numpy as np
import torch
from safetensors.torch import load_file

PROTOCOL = """Score all validation clips with the frozen models. As an exploratory check of complementary errors, compare the offline Transformer baseline with the arithmetic mean of all three final class-probability vectors, equal weights, no threshold tuning. Count additional correct decisions and newly incorrect ones and macro-F1. Do not use held-out labels to choose or test the rule. Do not change the public recommendation from one validation experiment."""
def read(path):
    return json.loads(path.read_bytes())
def digest(path):
    with path.open('rb') as f:
        return hashlib.file_digest(f,'sha256').hexdigest()
def write(path, value):
    path.write_text(json.dumps(value,indent=2,allow_nan=False)+'\n')
def scores(root, ref, folder, canonical_ids, labels):
    data=root/folder
    run=root/'runs'/ref['run_id']
    cfg=read(run/'config.json')
    meta=read(data/'dataset.json')
    assert digest(run/'best.safetensors')==ref['checkpoint_sha256']
    assert digest(run/'classifier.py')==meta['preprocessing_source_sha256']
    assert labels==read(data/'labels.json')==read(run/'labels.json')
    for filename,h in meta['tensor_hashes'].items():
        if filename.startswith('validation-'):
            assert digest(data/filename)==h
    spec=importlib.util.spec_from_file_location('verified_classifier',run/'classifier.py')
    m=importlib.util.module_from_spec(spec)
    spec.loader.exec_module(m)
    model=m.Classifier(cfg).eval()
    model.load_state_dict(load_file(str(run/'best.safetensors')),strict=True)
    ids=read(data/'validation-ids.json')
    assert len(set(ids))==len(canonical_ids) and set(ids)==set(canonical_ids)
    order={cid:idx for idx,cid in enumerate(ids)}
    x=torch.from_numpy(np.load(data/'validation-x.npy'))
    y=np.load(data/'validation-y.npy')
    lengthfile=data/'validation-l.npy'
    lens=torch.from_numpy(np.load(lengthfile)) if lengthfile.exists() else None
    batches=[]
    with torch.inference_mode():
        for k in range(0,len(x),32):
            batch=x[k:k+32]
            if lens is None:
                z=model(batch)
            else:
                l=lens[k:k+32]
                z=model(batch[:,:int(l.max())],l)
            assert z.isfinite().all()
            batches.append(z.softmax(-1).numpy())
    indices=[order[cid] for cid in canonical_ids]
    return np.concatenate(batches)[indices],y[indices]
def summarize(p, y, base):
    guesses=p.argmax(axis=1)
    hits=guesses==y
    ref=base==y
    counts=np.bincount(y,minlength=p.shape[1]);gcounts=np.bincount(guesses,minlength=p.shape[1])
    tp=np.bincount(y[hits],minlength=p.shape[1])
    return {'correct':int(sum(hits)),'total':len(y),'rescued':int(sum(hits & ~ref)),'lost':int(sum(ref & ~hits)),
            'macro_f1':float(np.mean(2*tp/(counts+gcounts))),'negative_log_likelihood':float(-np.mean(np.log(p[np.arange(len(y)),y])))}
def run(root,out):
    os.umask(0o077)
    out.mkdir(parents=True,exist_ok=True)
    (out/'protocol.txt').write_text(PROTOCOL+'\n')
    torch.set_num_threads(1)
    refs=read(root/'comparison/comparison.json')
    labels=read(root/'tensors/labels.json')
    manifest=root/'data/metadata/split-v2.json'
    assert digest(manifest)==refs['split_manifest_sha256']
    ymap={r['video_id']:r['word'] for r in read(manifest)['assignments'] if r['split']=='validation'}
    ids=sorted(ymap);y=np.array([labels.index(ymap[i]) for i in ids]);assert len(ids)==486 and len(set(y))==262
    families={'BiLSTM':'tensors','Transformer':'tensors-transformer-v1','Streaming Transformer':'tensors-streaming-transformer-v1'}
    probs={}
    for ref in refs['models']:
        pr,ys=scores(root,ref,families[ref['family']],ids,labels)
        assert np.array_equal(ys,y) and pr.shape==(486,262)
        probs[ref['family']]=pr
    base=probs['Transformer'].argmax(axis=1)
    mix=np.mean(list(probs.values()),axis=0)
    result={k:summarize(p,y,base) for k,p in {**probs,'equal_weight_completed_clip_average':mix}.items()}
    assert result['Transformer']['correct']==446 and result['Streaming Transformer']['correct']==438
    write(out/'validation-average.json',{'protocol':PROTOCOL,'data_revision':refs['dataset_revision'],'split':'validation','results':result,'checkpoints':{r['family']:r['checkpoint_sha256'] for r in refs['models']}})
    print(json.dumps(result))
if __name__=='__main__':
    p=argparse.ArgumentParser();p.add_argument('root',type=Path);p.add_argument('out',type=Path);a=p.parse_args();run(a.root,a.out)
