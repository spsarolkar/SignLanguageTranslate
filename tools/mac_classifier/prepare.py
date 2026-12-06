"""Verify immutable Hub payloads, materialize only the official assignments, cache float32 tensors."""
import argparse
import gzip
import hashlib
import json
from collections import Counter
from pathlib import Path
import os

import numpy as np
from classifier import preprocess

REV = '94e40d1d22ff9df69fe8382812959f0dd8d607e1'
SPLIT_SHA = '990d520f82dae9cee570a0bc17b39bac7ba0e6eaacafbd5aca6fc43a942a81ba'
SUMS_SHA = '769e6b0e84064e2a3608449e876c8fbb547e0927f44642bc5b7bcc3b051f6124'
COUNTS = {'train':3384, 'validation':486, 'test':387}

def sha(path):
    with Path(path).open('rb') as stream:
        return hashlib.file_digest(stream,'sha256').hexdigest()

def dump(path, data):
    path = Path(path); temp = path.with_suffix(path.suffix + '.new'); temp.write_text(json.dumps(data,sort_keys=True,indent=2,allow_nan=False)+'\n'); os.replace(temp,path)

def prepare(dataset, output):
    output.mkdir(mode=0o700,parents=True,exist_ok=True)
    manifest = dataset/'metadata/split-v2.json'; sums = dataset/'SHA256SUMS.txt'
    if sha(manifest)!=SPLIT_SHA or sha(sums)!=SUMS_SHA: raise ValueError('Immutable release manifest SHA256 mismatch')
    assignments = json.loads(manifest.read_text())['assignments']; mapping = {a['video_id']:a for a in assignments}; labels=sorted({a['word'] for a in assignments}); indices={word:i for i,word in enumerate(labels)}
    if len(mapping)!=len(assignments) or len(labels)!=262: raise ValueError('Invalid frozen assignment membership')
    hashes = {s.split('  ',1)[1]:s.split('  ',1)[0] for s in sums.read_text().splitlines() if s.strip()}; unique=set(); feature_splits={}; provenance={}
    for split,count in COUNTS.items():
        shards = sorted(k for k in hashes if k.startswith(f'data/apple-vision/{split}/') and k.endswith('.jsonl.gz'))
        if not shards: raise ValueError('No shards for '+split)
        features=[]; targets=[]; ids=[]
        for shard in shards:
            if sha(dataset/shard)!=hashes[shard]: raise ValueError('Wrong SHA256 on '+shard)
            with gzip.open(dataset/shard,'rt') as file:
                for line in file:
                    row=json.loads(line); clip=row['video_id']; word=next(label['name'] for label in row['labels'] if label['type']=='word'); digest=row['native_feature_sha256']
                    if clip in unique or row['split']!=split or mapping.get(clip)!={'video_id':clip,'word':word,'split':split}: raise ValueError('Invalid release row '+clip)
                    if digest in feature_splits and feature_splits[digest]!=split: raise ValueError('Cross-split feature overlap')
                    unique.add(clip); feature_splits[digest]=split; ids.append(clip); targets.append(indices[word]); features.append(preprocess(row['frames']))
            print('verified',shard,len(features),flush=True)
        if len(ids)!=count or len(set(targets))!=262: raise ValueError('Incorrect split size or class support')
        for name,array in [('x',np.stack(features)),('y',np.asarray(targets,dtype=np.int64))]:
            target=output/f'{split}-{name}.npy'; np.save(target,array); provenance[target.name]=sha(target)
        dump(output/f'{split}-ids.json',ids); provenance[f'{split}-ids.json']=sha(output/f'{split}-ids.json')
    if unique!=set(mapping): raise ValueError('Missing clips in tensors')
    dump(output/'labels.json',labels); dump(output/'dataset.json',{'revision':REV,'release_sha256':SUMS_SHA,'split_sha256':SPLIT_SHA,'counts':COUNTS,'labels':len(labels),'tensor_hashes':provenance,'assignment_type':'clip-level, signer identities unavailable','preprocessing_source_sha256':sha(Path(__file__).with_name('classifier.py'))})

if __name__=='__main__':
    p=argparse.ArgumentParser(); p.add_argument('dataset',type=Path);p.add_argument('output',type=Path);a=p.parse_args();prepare(a.dataset,a.output)
