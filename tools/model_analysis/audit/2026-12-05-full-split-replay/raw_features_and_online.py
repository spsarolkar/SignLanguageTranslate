"""Audit all local raw keypoints and reproduce first streaming commitments by causal incremental inference."""
import csv,gzip, hashlib,importlib.util,json, os,shutil
from collections import Counter
from pathlib import Path
import numpy as np
import torch
from replay import ROOT,OUT,COUNTS,read,digest,write,now

def load(f,name):
 spec=importlib.util.spec_from_file_location(name,f)
 obj=importlib.util.module_from_spec(spec);spec.loader.exec_module(obj);return obj

def run():
 torch.set_num_threads(1)
 bdir=ROOT/'runs/bilstm-include-v2-seed20261204';sdir=ROOT/'runs/streaming-transformer-include-v2-seed20261204'
 b=load(bdir/'classifier.py','frozen_baseline');s=load(sdir/'classifier.py','frozen_stream')
 model,labels=s.load_model(sdir)
 saved={r['clip_id']:r for r in map(json.loads,(sdir/'streaming-predictions.jsonl').read_text().splitlines())}
 preds={r['clip_id']:r for r in map(json.loads,(OUT/'per-clip-predictions.jsonl').read_text().splitlines())}
 manifest={r['video_id']:r for r in read(ROOT/'data/metadata/split-v2.json')['assignments']}
 ledger=dict(line.split('  ',1)[::-1] for line in (ROOT/'data/SHA256SUMS.txt').read_text().splitlines() if line.strip())
 report={'checked_utc':now(),'method':'SHA256-verified raw gzipped keypoints; exact comparison against all three preprocessed tensors; causal model.step receives one token at a time from original timestamps. First three identical successive 250-ms tick predictions commit.','splits':{}}
 seen={};seen_features={};seen_x={}
 with (OUT/'online-first-decisions.csv').open('w',newline='') as ff:
  w=csv.writer(ff);w.writerow(['split','clip_id','reference','first_decision','time_s','last_frame_prediction'])
  for split,n in COUNTS.items():
   print('Raw and incremental',split,flush=True)
   tensor_ids=read(ROOT/'tensors'/f'{split}-ids.json');loc={clip:j for j,clip in enumerate(tensor_ids)}
   off=np.load(ROOT/'tensors'/f'{split}-x.npy',mmap_mode='r')
   tran=np.load(ROOT/'tensors-transformer-v1'/f'{split}-x.npy',mmap_mode='r')
   stream=np.load(ROOT/'tensors-streaming-transformer-v1'/f'{split}-x.npy',mmap_mode='r')
   stlen=np.load(ROOT/'tensors-streaming-transformer-v1'/f'{split}-l.npy')
   shards=sorted((ROOT/'data/data/apple-vision'/split).glob('*.jsonl.gz'))
   cnt=Counter();times=[];replayed=0;max_delta=0.
   for shard in shards:
    assert ledger[str(shard.relative_to(ROOT/'data'))]==digest(shard)
    with gzip.open(shard,'rt') as f:
     for line in f:
      row=json.loads(line);cid=row['video_id'];word=next(x['name'] for x in row['labels'] if x['type']=='word');frames=row['frames'];j=loc[cid]
      assert cid not in seen and manifest[cid]=={'video_id':cid,'word':word,'split':split} and row['split']==split
      seen[cid]=split
      h=row['native_feature_sha256']
      assert seen_features.setdefault(h,split)==split
      baseline=b.preprocess(frames);baseline_sha=hashlib.sha256(baseline.tobytes()).hexdigest()
      assert seen_x.setdefault(baseline_sha,split)==split and np.array_equal(off[j],baseline) and np.any(baseline)
      assert np.array_equal(tran[j],baseline.reshape(20,3,180).mean(axis=1))
      seq=s.tokens(frames,True)
      assert len(seq)==stlen[j] and np.array_equal(stream[j,:len(seq)],seq)
      trace=s.trace_loaded(model,labels,frames);commit=trace['commit'];final=trace['final_top5'][0]['label']
      assert final==preds[cid]['Streaming Transformer']['top5_labels'][0]
      score_delta=max(abs(x['probability']-y) for x,y in zip(trace['final_top5'],preds[cid]['Streaming Transformer']['top5_probabilities']))
      max_delta=max(max_delta,score_delta)
      if split=='test':
       prior=saved[cid]
       assert commit==prior['commit'] and [(e['label'],e['time_s']) for e in trace['events']]==[(e['label'],e['time_s']) for e in prior['events']]
      if commit:times.append(commit['time_s'])
      first=commit['label'] if commit else None
      cnt['no_commit' if first is None else ('correct' if first==word else 'wrong')]+=1
      w.writerow([split,cid,word,first,commit['time_s'] if commit else None,final]);replayed+=1
   assert replayed==n and sum(cnt.values())==n and max_delta<2e-5
   report['splits'][split]={'clips':n,'verified_shards':len(shards),'first_correct':cnt['correct'],'first_wrong':cnt['wrong'],'no_commit':cnt['no_commit'],'median_first_commit_seconds':float(np.median(times)),'final_top1_matches_batched':n,'maximum_online_vs_batch_top5_probability_delta':max_delta}
   print(report['splits'][split],flush=True)
 assert len(seen)==len(manifest)==len(preds)
 report['finished_utc']=now();report['cross_split_duplicate_clip_ids']=0;report['cross_split_duplicate_native_feature_hashes']=0;report['cross_split_duplicate_canonical_tensor_hashes']=0
 report['raw_clip_count']=len(seen);report['different_native_feature_hashes']=len(seen_features);report['distinct_canonical_tensors']=len(seen_x)
 write(OUT/'raw-and-online-check.json',report);shutil.copyfile(__file__,OUT/'raw_features_and_online.py')
if __name__=='__main__':run()
