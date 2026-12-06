"""Fixed, private validation-selected streaming readout experiment for frozen INCLUDE weights."""
import argparse, csv, gzip, hashlib, importlib.util, io, json, statistics, time
from collections import Counter
import os
from pathlib import Path
import torch

ROOT=Path(os.environ["SLT_EXPERIMENT_ROOT"]).expanduser().resolve()
BUNDLE=ROOT/'runs/streaming-transformer-include-v2-seed20261204'
OUT=ROOT/'private-audits/interpretability-20261205/decision-policy'
# Define candidates and priorities before generating validation traces. No fitting on test.
CANDIDATES=[(n,p,t) for n in (3,4,5) for p in (0,.6,.8,.9,.95) for t in (0,.75,1.5)]
BASE=(3,0,0)
def write(p,value):
 p.write_text(json.dumps(value,indent=2,allow_nan=False)+'\n')
def digest(p):
 with p.open('rb') as f:return hashlib.file_digest(f,'sha256').hexdigest()
def decide(events,rule):
 n,threshold,wait=rule; previous=None; count=0
 for e in events:
  count=count+1 if e['label']==previous else 1;previous=e['label']
  if count>=n and e['time_s']>=wait and e['probability']>=threshold:return e['label'],e['time_s']
 return None,None
def measures(rows,rule):
 tally=Counter(); times=[]
 for r in rows:
  l,t=decide(r['events'],rule);tally['absent' if l is None else 'correct' if l==r['label'] else 'wrong']+=1
  if t is not None:times.append(t)
 return {'rule':rule,'clips':len(rows),'correct':tally['correct'],'wrong':tally['wrong'],'absent':tally['absent'],'coverage':len(times)/len(rows),'correct_given_emission':tally['correct']/len(times) if times else None,'median_decision_seconds':statistics.median(times) if times else None}
def candidates(validation):
 rows=[measures(validation,r) for r in CANDIDATES]
 eligible=[s for s in rows if s['coverage']>=.50 and s['correct_given_emission'] is not None and s['correct_given_emission']>=.90]
 if not eligible:return rows,None
 return rows,min(eligible,key=lambda s:(-s['coverage'],s['median_decision_seconds'],-s['correct_given_emission'],s['rule']))
def main():
 OUT.mkdir(parents=True,exist_ok=True,mode=0o700)
 audit=ROOT/'private-audits/2026-12-05-full-split-replay'
 baseline=json.loads((audit/'full-split-results.json').read_text())
 sm=next(m for m in baseline['models'] if m['family']=='Streaming Transformer')
 assert digest(BUNDLE/'best.safetensors')==sm['checkpoint_sha256']
 torch.set_num_threads(1);spec=importlib.util.spec_from_file_location('frozen_classifier',BUNDLE/'classifier.py');module=importlib.util.module_from_spec(spec);spec.loader.exec_module(module)
 model,labels=module.load_model(BUNDLE)
 manifest=json.loads((ROOT/'data/metadata/split-v2.json').read_text())
 refs={k:{a['video_id']:a['word'] for a in manifest['assignments'] if a['split']==k} for k in ('validation','test')}
 ledger={line.split('  ',1)[1]:line.split('  ',1)[0] for line in (ROOT/'data/SHA256SUMS.txt').read_text().splitlines() if line}
 validation=[]
 for file in sorted((ROOT/'data/data/apple-vision/validation').glob('*.jsonl.gz')):
  assert ledger[str(file.relative_to(ROOT/'data'))]==digest(file)
  with gzip.open(file,'rt') as f:
   for line in f:
    r=json.loads(line);cid=r['video_id'];truth=refs['validation'][cid]
    trace=module.trace_loaded(model,labels,r['frames']);validation.append({'clip_id':cid,'label':truth,'events':trace['events'],'commit':trace['commit']})
 assert len(validation)==486 and {r['clip_id'] for r in validation}==set(refs['validation'])
 assert all((decide(r['events'],BASE)[0])==(r['commit']['label'] if r['commit'] else None) for r in validation)
 grid,selected=candidates(validation);write(OUT/'validation-policy-grid.json',grid)
 # Read test traces only after writing the validation decision.
 write(OUT/'validation-choice.json',{'method':'Among declared rules reaching >=90% correct conditional on emission and >=50% coverage on validation, maximize coverage; then minimize median latency, maximize conditional correctness and use rule order. If none qualifies, retain baseline and do not claim a new policy. Threshold applies at emission. All rules use the same 250ms clock and cached prefix outputs. Targets are exploratory, not a release standard.','choice':selected,'dataset_revision':baseline['dataset_revision'],'checkpoint_sha256':sm['checkpoint_sha256']})
 test=[json.loads(l) for l in (BUNDLE/'streaming-predictions.jsonl').read_text().splitlines()]
 assert {r['clip_id']:r['label'] for r in test}==refs['test'] and len(test)==387
 assert all(decide(r['events'],BASE)[0]==(r['commit']['label'] if r['commit'] else None) for r in test)
 result={'validation_baseline':measures(validation,BASE),'held_out_baseline':measures(test,BASE),'validation_choice':selected,'held_out_choice':measures(test,selected['rule']) if selected else None,'rule_fields':['consecutive_same_labels','probability_at_decision','minimum_elapsed_seconds'],'scope':'Recorded isolated-sign clips. Conditional correctness excludes withheld predictions; correct/wrong/absent counts use every clip. Previously investigated test set is descriptive, not untouched confirmation. Weights and shipped policy unchanged.'}
 write(OUT/'decision-check.json',result)
 if selected:
  with (OUT/'per-clip-decisions.csv').open('w',newline='') as f:
   w=csv.writer(f);w.writerow(['split','clip_id','reference','current_label','current_time_s','candidate_label','candidate_time_s'])
   for split,rows in [('validation',validation),('test',test)]:
    for r in rows:w.writerow([split,r['clip_id'],r['label'],*decide(r['events'],BASE),*decide(r['events'],selected['rule'])])
 print(json.dumps(result),flush=True)
if __name__=='__main__':main()
