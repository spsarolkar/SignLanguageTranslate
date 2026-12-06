"""Offline-transformer validation-only augmentation study. No test tensors are opened."""
import argparse
import csv
import fcntl
import hashlib
import importlib.util
import json
import math
import os
from pathlib import Path

import numpy as np
import torch
from torch import nn

SEED = 20261205
RUN = 'transformer-include-v2-seed20261204'
CHECKPOINT = '893c1eb65a6213005a0438b833958357d6a64f6e2e6be2c8b98c6a1e18ff8e46'
INCLUDE = '94e40d1d22ff9df69fe8382812959f0dd8d607e1'
EPOCHS = 4
LR = 0.00003
STRESSES = {'clean': (1,0), 'scale_90': (.9,0), 'scale_110': (1.1,0),
            'earlier_motion': (1,.12), 'later_motion': (1,-.12)}
PROTOCOL = {
    'registered_before_training':True, 'model':RUN, 'checkpoint_sha256':CHECKPOINT,
    'dataset_revision':INCLUDE,'seed':SEED,'epochs':EPOCHS,'learning_rate':LR,
    'batch_size':64,'optimizer':'AdamW','weight_decay':.0001,'gradient_clip':1,
    'evaluation':'Final epoch fixed in advance. Compare clean and four prespecified stress conditions on validation only.',
    'training':'Two serial private fine-tunes from the same frozen checkpoint. Same shuffled batches, model dropout seed and number of updates. No training model is published.',
    'arm':'Per training example, independent centred spatial scale U(.90,1.10) and monotone tempo warp amplitude U(-.12,.12). Sample the 60 source positions by nearest index then pool triplets as in training. Preserve chronological order, both endpoints, tracking confidence, observed/missing pairing and named sides. Control uses original trained tensors.',
    'decision':'A candidate for new-signer testing requires at least five additional correct clean validation answers relative to BOTH unchanged checkpoint and matched fine-tune, no higher clean cross-entropy than either, and no lower mean correct count across the four stress conditions than either. One seed is exploratory. Never substitute synthetic stress for evidence from new signers.',
    'conditions':STRESSES}
def sha(path):
    with path.open('rb') as file: return hashlib.file_digest(file,'sha256').hexdigest()
def write(path,obj):
    path.write_text(json.dumps(obj,indent=2,allow_nan=False)+'\n')
def transform(raw, scales, warps):
    batch = raw.shape[0]
    t = torch.arange(60,dtype=raw.dtype).expand(batch,-1)
    location = t + (59/math.pi)*warps.reshape(-1,1)*torch.sin(math.pi*t/59)
    indices = location.round().long().clamp(0,59)
    assert (indices[:,0]==0).all() and (indices[:,-1]==59).all() and (indices.diff()>=0).all()
    data = raw[torch.arange(batch)[:,None],indices].reshape(batch,60,60,3).clone()
    data[...,:2] *= scales.reshape(-1,1,1,1)
    return data.reshape(batch,20,3,180).mean(2)
def run(root,out):
    os.umask(0o077); out.mkdir(parents=True,exist_ok=True)
    target=out/'trial-protocol.json'
    if target.exists(): assert json.loads(target.read_text())==json.loads(json.dumps(PROTOCOL))
    else: write(target,PROTOCOL)
    bundle=root/'runs'/RUN
    cfg=json.loads((bundle/'config.json').read_text()); assert cfg['augmentation']=='none'
    assert sha(bundle/'best.safetensors')==CHECKPOINT
    spec=importlib.util.spec_from_file_location('native_transformer_for_eda',bundle/'classifier.py')
    mod=importlib.util.module_from_spec(spec); spec.loader.exec_module(mod)
    torch.set_num_threads(2)
    D={}
    for dataset_name,kind in [('tensors-transformer-v1','clean'),('tensors','raw')]:
        folder=root/dataset_name
        meta=json.loads((folder/'dataset.json').read_text())
        assert meta['revision']==INCLUDE
        hashes=meta.get('tensor_hashes',{})
        for split in ('train','validation'):
            for suffix in (['x.npy','y.npy','ids.json'] if kind=='clean' else ['x.npy','ids.json']):
                name=f'{split}-{suffix}'
                if name in hashes: assert sha(folder/name)==hashes[name]
                if suffix=='ids.json':
                    ids=json.loads((folder/name).read_text())
                    if kind=='raw': assert ids==D[split,'ids']
                    else: D[split,'ids']=ids
                elif suffix=='x.npy': D[split,kind]=torch.from_numpy(np.load(folder/name))
                else: D[split,'y']=torch.from_numpy(np.load(folder/name)).long()
    for s,count in [('train',3384),('validation',486)]:
        raw=D[s,'raw']; assert raw.shape==(count,60,180)
        assert len(set(D[s,'ids']))==count
        identity=transform(raw,torch.ones(count),torch.zeros(count))
        assert torch.allclose(identity,D[s,'clean'],atol=1e-6,rtol=0)
    assert not set(D['train','ids']).intersection(D['validation','ids'])
    def metrics(model,split,sc,wt):
        model.eval(); labels=D[split,'y']; preds=[]
        with torch.inference_mode():
            for i in range(0,len(labels),64):
                val=D[split,'raw'][i:i+64]
                x=D[split,'clean'][i:i+64] if (sc,wt)==(1,0) else transform(val,torch.full((len(val),),sc),torch.full((len(val),),wt))
                preds.append(model(x))
        logits=torch.cat(preds); pred=logits.argmax(1); correct=pred==labels
        return {'correct':int(correct.sum()),'n':len(labels),'loss':float(nn.functional.cross_entropy(logits,labels)),
                'top5_correct':int((logits.topk(5).indices==labels[:,None]).any(1).sum()),'pred':pred.tolist()}
    history=[]; outcomes={}; private=[]
    with (root/'training.lock').open('a') as lock:
        fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
        for arm in ('frozen','matched_control','mild_augmentation'):
            model,labels=mod.load_model(bundle)
            torch.manual_seed(SEED); order=torch.Generator().manual_seed(SEED); perturb=torch.Generator().manual_seed(SEED+10)
            if arm!='frozen':
                optimizer=torch.optim.AdamW(model.parameters(),lr=LR,weight_decay=.0001)
                for epoch in range(EPOCHS):
                    model.train(); summed=0;updates=0
                    for ix in torch.randperm(len(D['train','y']),generator=order).split(64):
                        if arm=='mild_augmentation':
                            scales=.9+.2*torch.rand(len(ix),generator=perturb);warp=-.12+.24*torch.rand(len(ix),generator=perturb)
                            x=transform(D['train','raw'][ix],scales,warp)
                        else: x=D['train','clean'][ix]
                        optimizer.zero_grad(set_to_none=True); logits=model(x); loss=nn.functional.cross_entropy(logits,D['train','y'][ix])
                        assert torch.isfinite(loss)
                        loss.backward(); torch.nn.utils.clip_grad_norm_(model.parameters(),1.0,error_if_nonfinite=True); optimizer.step()
                        summed+=len(ix)*float(loss.detach());updates+=1
                    assert updates==53
                    val=metrics(model,'validation',1,0)
                    history.append({'arm':arm,'epoch':epoch+1,'updates':updates,'training_loss':summed/3384,'validation_loss':val['loss'],'correct':val['correct']})
            condition={}
            for k,(sc,wt) in STRESSES.items():
                result=metrics(model,'validation',sc,wt); pred=result.pop('pred')
                condition[k]=result
                for cid,idx,targetidx in zip(D['validation','ids'],pred,D['validation','y'].tolist()):
                    private.append({'clip_id':cid,'reference':labels[targetidx],'arm':arm,'condition':k,'prediction':labels[idx]})
            outcomes[arm]=condition
            print(arm,{k:v['correct'] for k,v in condition.items()},flush=True)
    assert sha(bundle/'best.safetensors')==CHECKPOINT and outcomes['frozen']['clean']['correct']==446
    with (out/'validation-predictions.private.csv').open('w',newline='') as file:
        writer=csv.DictWriter(file,fieldnames=list(private[0]));writer.writeheader();writer.writerows(private)
    write(out/'trial-history.json',history)
    clean_comparison={}
    base_pred={r['clip_id']:r['prediction']==r['reference'] for r in private if r['arm']=='mild_augmentation' and r['condition']=='clean'}
    for arm in ('frozen','matched_control'):
        other={r['clip_id']:r['prediction']==r['reference'] for r in private if r['arm']==arm and r['condition']=='clean'}
        clean_comparison[arm]={'augmentation_only':sum(base_pred[k] and not v for k,v in other.items()),'comparator_only':sum(v and not base_pred[k] for k,v in other.items())}
    cand=outcomes['mild_augmentation']
    gate=all(cand['clean']['correct']>=outcomes[a]['clean']['correct']+5 and cand['clean']['loss']<=outcomes[a]['clean']['loss'] and
        sum(cand[c]['correct'] for c in STRESSES if c!='clean')>=sum(outcomes[a][c]['correct'] for c in STRESSES if c!='clean') for a in ['frozen','matched_control'])
    write(out/'trial-results.json',{'validation':outcomes,'paired_clean':clean_comparison,'promising_by_predeclared_gate':gate,'fitted_weights_persisted':False,'test_used_for_trials':False})
if __name__=='__main__':
    import sys
    run(Path(sys.argv[1]),Path(sys.argv[2]))
