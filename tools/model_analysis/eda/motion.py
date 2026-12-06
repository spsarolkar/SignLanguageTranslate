"""Verified clip-level EDA and model-specific validation tests of hand movements."""
import csv
import gzip
import hashlib
import importlib.util
import json
import math
import os
from collections import Counter
from pathlib import Path
import numpy as np
import torch
from safetensors.torch import load_file
from trials import sha,write,INCLUDE
SECTIONS = [('body',0,18),('left_hand',18,39),('right_hand',39,60)]
NAMES=['BiLSTM','Transformer','Streaming Transformer']
def load_registered(path,expected):
    assert sha(path/'best.safetensors')==expected['checkpoint_sha256']
    spec=importlib.util.spec_from_file_location('eda_'+path.name.replace('-','_'),path/'classifier.py')
    mod=importlib.util.module_from_spec(spec);spec.loader.exec_module(mod)
    model=mod.Classifier(json.loads((path/'config.json').read_text())).eval()
    model.load_state_dict(load_file(str(path/'best.safetensors')))
    return mod,model
def values(arr):
    ar=np.asarray(arr,dtype=float); ar=ar[np.isfinite(ar)]
    if not len(ar):return {'n':0,'p10':None,'median':None,'p90':None}
    return dict(n=len(ar),p10=float(np.quantile(ar,.1)),median=float(np.median(ar)),p90=float(np.quantile(ar,.9)))
def motion_metrics(xy,valid,dt):
    step=np.linalg.norm(np.diff(xy,axis=0),axis=-1)/dt[:,None]
    vv=valid[1:]&valid[:-1]
    return float(step[vv].mean()) if vv.any() else None
def features(raw,mod):
    frames=raw['frames']; times=np.asarray([f['timestamp_s'] for f in frames])
    x=np.stack([mod.frame_features(f) for f in frames]).reshape(-1,60,3)
    dt=np.diff(times)
    assert len(frames)==raw['frame_count'] and len(frames)>1 and np.isfinite(times).all() and (dt>0).all()
    body=x[:,:,2]>0
    out={'frames':len(frames),'frame_interval_ms':float(1000*np.median(dt)), 'min_dt_ms':float(1000*dt.min()),'max_dt_ms':float(1000*dt.max()),
        'duration_seconds':float(times[-1]-times[0]),'both_wrists_observed':float((body[:,18]&body[:,39]).mean()),
        'no_center_frames':int((~body[:,0]&~body[:,1]).sum()), 'nose_fallback_frames':int((body[:,0]&~body[:,1]).sum())}
    for key,a,b in SECTIONS:
        obs=body[:,a:b]; out[key+'_coverage']=float(obs.mean());out[key+'_observed_points']=int(obs.sum())
    sh=body[:,6]&body[:,7]
    out['shoulder_width']=float(np.median(np.linalg.norm(x[sh,6,:2]-x[sh,7,:2],axis=-1))) if sh.any() else None
    for key,offset in [('left',18),('right',39)]:
        # Wrist displacement is relative to the neck. Exclude origin fallback to avoid discontinuities.
        wrists=x[:,offset:offset+1,:2]; valid=body[:,offset:offset+1]&body[:,1:2]
        out[key+'_wrist_speed']=motion_metrics(wrists,valid,dt)
        tips=offset+np.array([4,8,12,16,20])
        rel=x[:,tips,:2]-wrists
        out[key+'_fingertip_relative_speed']=motion_metrics(rel,body[:,tips]&body[:,offset:offset+1],dt)
    return out,x
def intervene(frames,mode):
    y=frames.copy()
    for hand,a in [('left',18),('right',39)]:
        if not mode.startswith('both') and not mode.startswith(hand):
            continue
        points=y[:,a:a+21,:]
        first_wrist=None; first_offsets=[None]*21
        for step in points:
            if step[0,2]<=0:continue
            wrist=step[0,:2].copy()
            if first_wrist is None:first_wrist=wrist.copy()
            for j,p in enumerate(step):
                if p[2]<=0:continue
                offset=p[:2]-wrist
                if first_offsets[j] is None:first_offsets[j]=offset.copy()
                if mode.endswith('wrist_path'):p[:2]=first_wrist+offset
                elif mode.endswith('hand_shape'):p[:2]=wrist+first_offsets[j]
                else:raise ValueError(mode)
    assert np.array_equal(y[:,:,2],frames[:,:,2])
    assert np.array_equal(y[frames[:,:,2]==0],frames[frames[:,:,2]==0])
    return y
def execute(root,out):
    torch.set_num_threads(2);os.umask(0o077)
    registry=json.loads((root/'private-audits/interpretability-20261205/results.json').read_text())
    assert registry['dataset_revision']==INCLUDE
    mods={};models={}
    for ref in registry['models']:
        mods[ref['family']],models[ref['family']]=load_registered(root/'runs'/ref['run_id'],ref)
    mod=mods['Transformer'];labels=json.loads((root/'tensors/labels.json').read_text());truth={v:i for i,v in enumerate(labels)}
    splitp=root/'data/metadata/split-v2.json'; assert sha(splitp)==registry['split_manifest_sha256']
    manifest={r['video_id']:(r['split'],r['word']) for r in json.loads(splitp.read_text())['assignments']}
    checksums={r.split('  ',1)[1]:r.split('  ',1)[0] for r in (root/'data/SHA256SUMS.txt').read_text().splitlines() if r}
    score_file=root/'private-audits/2026-12-05-full-split-replay/per-clip-predictions.jsonl'
    expected={r['clip_id']:r for r in (json.loads(l) for l in score_file.read_text().splitlines()) if r['split']=='validation'}
    records=[]; validation={}; digests={}
    for split in ('train','validation','test'):
        for shard in sorted((root/'data/data/apple-vision'/split).glob('*.jsonl.gz')):
            rel=str(shard.relative_to(root/'data'));digest=sha(shard);assert checksums[rel]==digest;digests[rel]=digest
            with gzip.open(shard,'rt') as file:
                for line in file:
                    row=json.loads(line);cid=row['video_id'];word=next(x['name'] for x in row['labels'] if x['type']=='word')
                    assert manifest[cid]==(split,word)
                    metrics,frames=features(row,mod);cat=next((x['name'] for x in row['labels'] if x['type']=='category'),None)
                    records.append({'clip_id':cid,'split':split,'word':word,'category':cat,'extractor_revision_known':bool(row.get('extractor_revision')),**metrics})
                    if split=='validation':validation[cid]=frames
        print('EDA complete',split,flush=True)
    assert len(records)==len(manifest)==len({r['clip_id'] for r in records})==4257
    def summarize(rows):
        class_counts=Counter(r['word'] for r in rows)
        result={'clips':len(rows),'labels':len(class_counts),'frames':sum(r['frames'] for r in rows),
            'class_support_histogram':dict(sorted(Counter(class_counts.values()).items())),
            'categories':len({r['category'] for r in rows}),'extractor_revision_known':sum(r['extractor_revision_known'] for r in rows),
            'frame_interval_range_ms':[min(r['min_dt_ms'] for r in rows),max(r['max_dt_ms'] for r in rows)],
            'total_frames_nose_fallback':sum(r['nose_fallback_frames'] for r in rows),'total_frames_without_center':sum(r['no_center_frames'] for r in rows)}
        for key in ['frames','duration_seconds','frame_interval_ms','shoulder_width','both_wrists_observed','left_wrist_speed','right_wrist_speed','left_fingertip_relative_speed','right_fingertip_relative_speed']:
            result[key+'_per_clip']=values([r[key] for r in rows if r[key] is not None])
        for group,a,b in SECTIONS:
            result[group+'_observed_fraction']=sum(r[group+'_observed_points'] for r in rows)/(result['frames']*(b-a))
        return result
    write(out/'eda-splits.json',{s:summarize([r for r in records if r['split']==s]) for s in ['train','validation','test']})
    with (out/'clip-characteristics.private.csv').open('w',newline='') as file:
        w=csv.DictWriter(file,fieldnames=list(records[0]));w.writeheader();w.writerows(records)
    modes=['unchanged','both_wrist_path','both_hand_shape','left_wrist_path','right_wrist_path','left_hand_shape','right_hand_shape']
    stats={}; detailed=[]
    with torch.inference_mode():
        for mode in modes:
            xs={n:[] for n in NAMES}; ids=list(validation)
            for cid in ids:
                frames=validation[cid]; frames=frames if mode=='unchanged' else intervene(frames,mode)
                x=frames.reshape(-1,180)
                sampled=x[np.rint(np.linspace(0,len(x)-1,60)).astype(int)]
                xs['BiLSTM'].append(sampled)
                xs['Transformer'].append(sampled.reshape(20,3,180).mean(1))
                xs['Streaming Transformer'].append(x[::3])
            stats[mode]={}
            for name,inputs in xs.items():
                result=[]
                for index in range(0,len(inputs),48):
                    batch=[torch.from_numpy(a) for a in inputs[index:index+48]]
                    if name=='Streaming Transformer':
                        lens=torch.tensor([len(a) for a in batch]);logits=models[name](torch.nn.utils.rnn.pad_sequence(batch,batch_first=True),lens)
                    else: logits=models[name](torch.stack(batch))
                    result+=logits.argmax(1).tolist()
                refs=[truth[expected[c]['reference']] for c in ids]
                native=[truth[expected[c][name]['top5_labels'][0]] for c in ids]
                if mode=='unchanged':assert result==native
                stats[mode][name]={'correct':sum(p==t for p,t in zip(result,refs)),
                   'correct_to_wrong':sum(p!=t and n==t for p,t,n in zip(result,refs,native)),
                   'wrong_to_correct':sum(p==t and n!=t for p,t,n in zip(result,refs,native)),'changed_prediction':sum(p!=n for p,n in zip(result,native))}
                detailed.extend({'clip_id':c,'reference':expected[c]['reference'],'family':name,'condition':mode,'prediction':labels[p]} for c,p in zip(ids,result))
            print('movement test',mode,{k:v['correct'] for k,v in stats[mode].items()},flush=True)
    write(out/'motion-tests.json',{'clips':len(validation),'score':'final validation clip top 1','conditions':stats})
    with gzip.open(out/'movement-predictions.private.csv.gz','wt',newline='') as file:
        w=csv.DictWriter(file,fieldnames=list(detailed[0]));w.writeheader();w.writerows(detailed)
    paired={}
    for name in NAMES:
        by_label={}
        for r in records:
            if r['split']!='validation':continue
            ok=expected[r['clip_id']][name]['top5_labels'][0]==r['word']
            by_label.setdefault(r['word'],{True:[],False:[]})[ok].append(r)
        groups=[v for v in by_label.values() if v[True] and v[False]]; paired[name]={'matched_labels':len(groups)}
        for key in ['duration_seconds','left_hand_coverage','right_hand_coverage','left_wrist_speed','right_wrist_speed','left_fingertip_relative_speed','right_fingertip_relative_speed']:
            diffs=[]
            for g in groups:
                pairs=[[r[key] for r in g[b] if r[key] is not None] for b in (False,True)]
                if all(pairs):diffs.append(np.mean(pairs[0])-np.mean(pairs[1]))
            paired[name][key+'_error_minus_correct']=values(diffs)
    write(out/'matched-errors.json',paired)
    write(out/'sources.json',{'dataset_revision':INCLUDE,'manifest_sha256':sha(splitp),'prediction_join_sha256':sha(score_file),'private_shards':digests,
         'models':registry['models'],'matched_clip_assertions':'All 4257 clip IDs and labels exactly matched the pinned manifest. All three unmodified model predictions matched the prior independent replay for every validation clip.'})
if __name__=='__main__':
    import sys
    execute(Path(sys.argv[1]),Path(sys.argv[2]))
