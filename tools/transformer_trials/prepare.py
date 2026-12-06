"""Prepare the original corrected release for two distinct, frozen temporal contracts."""
import gzip
import hashlib
import json
import os
from pathlib import Path

import numpy as np
from classifier import CAUSAL, GROUPS, tokens

REV='94e40d1d22ff9df69fe8382812959f0dd8d607e1'
SPLIT_SHA='990d520f82dae9cee570a0bc17b39bac7ba0e6eaacafbd5aca6fc43a942a81ba'
SUMS_SHA='769e6b0e84064e2a3608449e876c8fbb547e0927f44642bc5b7bcc3b051f6124'
COUNTS={'train':3384,'validation':486,'test':387}


def sha(path):
    with Path(path).open('rb') as f:
        return hashlib.file_digest(f,'sha256').hexdigest()


def dump(path,obj):
    temp=path.with_suffix(path.suffix+'.new')
    temp.write_text(json.dumps(obj,sort_keys=True,indent=2,allow_nan=False)+'\n');os.replace(temp,path)


def preprocessing(family):
    causal=family==CAUSAL
    return {'groups':dict(GROUPS),'center':'neck then nose then (0,0)','missing':'zeros',
            'channels':['x_minus_center_x','y_minus_center_y','confidence'],'width':180,
            'name':'apple-vision-arrival-stride-3-v1' if causal else 'apple-vision-canonical-60x180-mean-triplets-v1',
            'time':'Frame 0 and every third arriving raw frame, in original order. Frame timestamp regulates 250-ms display ticks.' if causal else '60 evenly spaced whole-clip indices (rint), pooled in nonoverlapping triplets into 20 temporal tokens.',
            'scope':'isolated sign with known clip boundary'}


def raw_rows(root,split):
    for file in sorted((root/'data'/'data'/'apple-vision'/split).glob('*.jsonl.gz')):
        with gzip.open(file,'rt') as f:
            for line in f:yield json.loads(line)


def prepare(root,family):
    causal=family==CAUSAL
    base=root/'tensors';target=root/('tensors-streaming-transformer-v1' if causal else 'tensors-transformer-v1')
    target.mkdir(mode=0o700,exist_ok=True)
    source=json.loads((base/'dataset.json').read_bytes())
    if (source['revision']!=REV or source['counts']!=COUNTS or sha(root/'data/metadata/split-v2.json')!=SPLIT_SHA
            or sha(root/'data/SHA256SUMS.txt')!=SUMS_SHA):raise ValueError('Unexpected immutable data source')
    if (target/'dataset.json').exists():
        m=json.loads((target/'dataset.json').read_bytes())
        if m['preprocessing_source_sha256']!=sha(Path(__file__).with_name('classifier.py')):raise ValueError('A different preprocessing source built the cached tensors')
        for k,v in m['tensor_hashes'].items():
            if sha(target/k)!=v:raise ValueError('Model tensor changed: '+k)
        return target
    digests={};stats={};labels=json.loads((base/'labels.json').read_bytes())
    if len(labels)!=262 or labels!=sorted(set(labels)):raise ValueError('Invalid frozen class order')
    checksums={s.split('  ',1)[1]:s.split('  ',1)[0] for s in (root/'data/SHA256SUMS.txt').read_text().splitlines() if s.strip()}
    for s,count in COUNTS.items():
        for name in ('ids.json','y.npy','x.npy'):
            n=s+'-'+name
            if sha(base/n)!=source['tensor_hashes'][n]:raise ValueError('Baseline tensor changed '+n)
        ids=json.loads((base/f'{s}-ids.json').read_bytes());ys=np.load(base/f'{s}-y.npy',allow_pickle=False)
        if len(ids)!=count or len(ys)!=count:raise ValueError('Incorrect split cardinality')
        if causal:
            files=sorted((root/'data/data/apple-vision'/s).glob('*.jsonl.gz'))
            if not files:raise ValueError('Missing pinned shards')
            for f in files:
                if sha(f)!=checksums[str(f.relative_to(root/'data'))]:raise ValueError('Shard checksum changed')
            rows=[]
            for idx,row in enumerate(raw_rows(root,s)):
                w=next(i['name'] for i in row['labels'] if i['type']=='word')
                if row['video_id']!=ids[idx] or labels[ys[idx]]!=w or row['split']!=s:raise ValueError('Incorrect clip or target')
                clocks=np.asarray([f['timestamp_s'] for f in row['frames']])
                if not np.isfinite(clocks).all() or (np.diff(clocks)<0).any():raise ValueError('Invalid causal input timestamps')
                rows.append(tokens(row['frames'],True))
            if len(rows)!=count:raise ValueError('Missing examples')
            lengths=np.asarray([len(z) for z in rows],dtype=np.int64)
            x=np.zeros((count,int(lengths.max()),180),dtype=np.float32)
            for i,z in enumerate(rows):x[i,:len(z)]=z
        else:
            x=np.load(base/f'{s}-x.npy',allow_pickle=False).reshape(count,20,3,180).mean(axis=2)
            lengths=np.full(count,20,dtype=np.int64)
        stats[s]={'clips':count,'min_tokens':int(lengths.min()),'max_tokens':int(lengths.max())}
        for suffix,arr in [('x',x),('l',lengths),('y',ys)]:
            name=f'{s}-{suffix}.npy';np.save(target/name,arr);digests[name]=sha(target/name)
        dump(target/f'{s}-ids.json',ids);digests[f'{s}-ids.json']=sha(target/f'{s}-ids.json')
    dump(target/'labels.json',labels)
    dump(target/'dataset.json',dict(source,tensor_hashes=digests,preprocessing_source_sha256=sha(Path(__file__).with_name('classifier.py')),
             family=family,temporal_summary=stats,labels_sha256=sha(target/'labels.json')))
    return target
