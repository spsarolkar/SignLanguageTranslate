"""Fresh inference-only replay of the frozen INCLUDE classifiers. Published outputs are never inputs to inference."""
from collections import Counter
from datetime import datetime, timezone
import csv, hashlib, importlib.util, json, os, shutil, sys
from pathlib import Path

import numpy as np
import torch
from safetensors.torch import load_file

os.umask(0o077)
ROOT = Path(os.environ["SLT_EXPERIMENT_ROOT"]).expanduser().resolve()
OUT = ROOT/'private-audits/2026-12-05-full-split-replay'
COUNTS = {'train': 3384, 'validation': 486, 'test': 387}
MAPPINGS = {'BiLSTM': 'tensors', 'Transformer': 'tensors-transformer-v1', 'Streaming Transformer': 'tensors-streaming-transformer-v1'}
DATASET_REV = '94e40d1d22ff9df69fe8382812959f0dd8d607e1'
def digest(p):
    with p.open('rb') as f:
        return hashlib.file_digest(f,'sha256').hexdigest()
def read(p): return json.loads(p.read_bytes())
def write(p,obj): p.write_text(json.dumps(obj,indent=2,ensure_ascii=False,allow_nan=False)+'\n')
def now(): return datetime.now(timezone.utc).isoformat()

def run():
    OUT.mkdir(mode=0o700,parents=True,exist_ok=True)
    comparison=read(ROOT/'comparison/comparison.json')
    splitfile=ROOT/'data/metadata/split-v2.json'
    assert digest(splitfile)==comparison['split_manifest_sha256']
    assignments=read(splitfile)['assignments']
    mapping={r['video_id']:(r['split'],r['word']) for r in assignments}
    all_labels=sorted({r['word'] for r in assignments})
    assert len(mapping)==len(assignments)==sum(COUNTS.values()) and len(all_labels)==262
    assert Counter(s for s,word in mapping.values())==COUNTS
    meta=read(ROOT/'demo-inputs/provenance.json')
    demo_rows=read(ROOT/'demo-media/manifest.json')
    assert [r['video_id'] for r in demo_rows]==sorted(i for i,(s,w) in mapping.items() if s=='test')[:3]
    report={'started_utc':now(),'dataset_revision':DATASET_REV,'split_manifest_sha256':digest(splitfile),
            'dataset_repository':'spsarolkar/AI4Bharat-INCLUDE-keypoints','live_branch':'stratified-v2',
            'counts':COUNTS,'unique_clip_ids':len(mapping),'classes':len(all_labels),'all_classes_in_each_split':True,
            'scoring':'CPU PyTorch inference_mode, eval mode, fixed checkpoint, whole-clip top-1 and top-5. Streaming final prediction means the last valid time step.',
            'test_scope':'Single clip-level split; no signer identity or independence claim. Train scores use examples seen by each checkpoint; validation selected checkpoint. Test figures are frozen-checkpoint reproduction, not independent new measurements of generalization after selection.',
            'demo_selection':meta['selection'],'models':[]}
    pred={'train':{},'validation':{},'test':{}}
    labelstats=[];confusions=[];torch.set_num_threads(4)
    for ref in comparison['models']:
        family=ref['family'];print('Evaluating',family,flush=True)
        data=ROOT/MAPPINGS[family];run=ROOT/'runs'/ref['run_id']
        d=read(data/'dataset.json'); assert d['revision']==comparison['dataset_revision']==DATASET_REV and d['counts']==COUNTS
        assert d==read(run/'dataset.json') and d['preprocessing_source_sha256']==digest(run/'classifier.py')
        for file,expected in d['tensor_hashes'].items(): assert digest(data/file)==expected, file
        assert all_labels==read(data/'labels.json')==read(run/'labels.json')
        modelpath=run/'best.safetensors';assert digest(modelpath)==ref['checkpoint_sha256']==read(run/'run.json')['best_sha256']
        spec=importlib.util.spec_from_file_location('frozen_classifier_'+family,run/'classifier.py')
        mod=importlib.util.module_from_spec(spec);spec.loader.exec_module(mod)
        cfg=read(run/'config.json');model=mod.Classifier(cfg)
        model.load_state_dict(load_file(str(modelpath)),strict=True);model.eval()
        assert cfg['classes']==262 and not model.training
        saved={r['clip_id']:r for r in (json.loads(line) for line in (run/'test-predictions.jsonl').read_text().splitlines())};assert len(saved)==387
        model_report={k:ref[k] for k in ['family','run_id','model_repo','model_revision','checkpoint_sha256','source_commit','epochs','best_epoch','updates']}
        model_report['splits']={};model_report['demo_rows']=[]
        for split,n in COUNTS.items():
            ids=read(data/f'{split}-ids.json');x=torch.from_numpy(np.load(data/f'{split}-x.npy',allow_pickle=False))
            y=np.load(data/f'{split}-y.npy',allow_pickle=False)
            assert len(ids)==len(set(ids))==len(x)==len(y)==n
            assert {i for i,(s,w) in mapping.items() if s==split}==set(ids)
            assert all(mapping[i]==(split,all_labels[t]) for i,t in zip(ids,y)) and len(set(y))==262
            lengths=torch.from_numpy(np.load(data/f'{split}-l.npy',allow_pickle=False)) if family!='BiLSTM' else None
            logits=[]
            with torch.inference_mode():
                for start in range(0,n,cfg['batch_size']):
                    batch=x[start:start+cfg['batch_size']]
                    if lengths is None:
                        z=model(batch)
                    else:
                        lens=lengths[start:start+cfg['batch_size']]
                        z=model(batch[:,:int(lens.max())],lens)
                    assert z.shape==(len(batch),len(all_labels)) and torch.isfinite(z).all()
                    logits.append(z)
                scores=torch.cat(logits); probabilities,indices=scores.softmax(-1).topk(5)
                classes_idx=indices.numpy(); probs=probabilities.numpy(); guess=classes_idx[:,0]
                loss=float(torch.nn.functional.cross_entropy(scores,torch.as_tensor(y)))
            mat=np.zeros((len(all_labels),len(all_labels)),dtype=np.int64)
            np.add.at(mat,(y,guess),1)
            ok=mat.diagonal();support=mat.sum(axis=1);predicted=mat.sum(axis=0)
            f1=2*ok/(support+predicted);recall=ok/support
            for j,label in enumerate(all_labels):
                labelstats.append([family,split,label,int(support[j]),int(ok[j]),int(predicted[j]),round(float(recall[j]),7),round(float(f1[j]),7)])
            for actual,predicted_i in zip(*np.nonzero(mat)):
                confusions.append([family,split,all_labels[actual],all_labels[predicted_i],int(mat[actual,predicted_i])])
            scored={'clips':n,'classes':len(all_labels),'top1_correct':int(ok.sum()),'top1':float(ok.sum()/n),
                'top5_correct':int((classes_idx==y[:,None]).any(axis=1).sum()),'macro_f1':float(f1.mean()),
                'macro_recall':float(recall.mean()),'cross_entropy':loss,'examples_per_sign_range':[int(support.min()),int(support.max())]}
            scored['top5']=scored['top5_correct']/n;model_report['splits'][split]=scored
            ranks_matched=0;top1_matched=0;maximum_delta=0.0
            for k,i in enumerate(ids):
                entry=pred[split].setdefault(i,{'split':split,'clip_id':i,'reference':mapping[i][1]})
                ranked=[all_labels[ix] for ix in classes_idx[k]]; values=[float(v) for v in probs[k]]
                entry[family]={'top5_labels':ranked,'top5_probabilities':values}
                if split=='test':
                    prev=saved[i];assert prev['label']==entry['reference']
                    oldr=[t['label'] for t in prev['top5']]
                    top1_matched+=int(oldr[0]==ranked[0]);ranks_matched+=int(ranked==oldr)
                    if ranked==oldr:
                        maximum_delta=max(maximum_delta,max(abs(t['probability']-q) for t,q in zip(prev['top5'],values)))
                    if i in {v['video_id'] for v in demo_rows}:
                        model_report['demo_rows'].append(dict(clip_id=i,reference=entry['reference'],prediction=ranked[0],correct=ranked[0]==entry['reference']))
            if split=='test':
                model_report['saved_test_parity']={'top1_label_matches':top1_matched,'ordered_top5_matches':ranks_matched,'max_top5_probability_abs_diff_on_matching_ranks':maximum_delta,'total':n}
                assert top1_matched==n and scored['top1_correct']==ref['test_correct']
            print(f"  {split}: {scored['top1_correct']}/{n}",flush=True)
        report['models'].append(model_report)
    with (OUT/'per-clip-predictions.jsonl').open('w') as f:
        for split in COUNTS:
            for i in sorted(pred[split]):
                row=pred[split][i];assert all(k in row for k in MAPPINGS)
                f.write(json.dumps(row,separators=(',',':'),ensure_ascii=False)+'\n')
    for name,header,rows in [('per-class.csv',['model','split','label','support','correct','predicted','recall','f1'],labelstats),
                              ('confusion-nonzero.csv',['model','split','actual','predicted','count'],confusions)]:
        with (OUT/name).open('w',newline='') as f:
            w=csv.writer(f);w.writerow(header);w.writerows(rows)
    report['finished_utc']=now()
    report['predictions_sha256']=digest(OUT/'per-clip-predictions.jsonl')
    write(OUT/'full-split-results.json',report)
    shutil.copyfile(__file__,OUT/'replay.py')
    print('Private report',OUT, digest(OUT/'full-split-results.json'),flush=True)

if __name__=='__main__':run()
