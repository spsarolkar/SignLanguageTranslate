#!/usr/bin/env python3
"""Independent arithmetic/provenance verifier. Never executes a neural model."""
import argparse
import collections
import hashlib
import json
import math
import pathlib
import struct

SEEDS=[181,199,227]
SPLITS=['train','validation','id','phase','speed','contrast','speed-and-contrast']
TESTS=SPLITS[2:]
CONTROLS=['normal','reversed','first','final','sorted','permuted']
GRAPH_SHA='c11ef04eb73e7ba621177c454dce2cd7ca532a40c2bbc0bd395c714ef5576cc6'
MASK=(1<<64)-1
ROOT=pathlib.Path(__file__).resolve().parents[2]

def need(condition,message):
    if not condition:raise ValueError(message)
def sha(data):return hashlib.sha256(data).hexdigest()
def load(path):return json.loads(pathlib.Path(path).read_text(),parse_constant=lambda s: (_ for _ in ()).throw(ValueError('Nonfinite '+s)))
def is_sha(value):return isinstance(value,str) and len(value)==64 and all(c in '0123456789abcdef' for c in value)
def next_rng(state):
    state=(state+0x9e3779b97f4a7c15)&MASK;z=state
    z=((z^(z>>30))*0xbf58476d1ce4e5b9)&MASK;z=((z^(z>>27))*0x94d049bb133111eb)&MASK
    return state,z^(z>>31)
def shuffle(values,state):
    values=list(values)
    for i in range(len(values)-1,0,-1):
        state,draw=next_rng(state);j=draw%(i+1);values[i],values[j]=values[j],values[i]
    return values
def order_hash(seed,epoch):return sha(struct.pack('<256Q',*shuffle(range(256),seed^((epoch*0x94d049bb133111eb)&MASK))))
def permutation(seed,split):
    state=int.from_bytes(hashlib.sha256(f'periodic-motion-v3/{seed}/{split}/permutation'.encode()).digest()[:8],'little')
    return [0]+shuffle(range(1,17),state)+[17]
def original_weights(seed,width):
    state=seed^0x6a09e667f3bcc909;result=[]
    for _ in range(4*(width+1)):
        state,draw=next_rng(state);result.append((((draw>>11)/9007199254740992)*2-1)*0.02)
    return result
def double_hash(weights):return sha(struct.pack('<'+str(len(weights))+'d',*weights))
def score(value):
    conf=value['confusion'];need(len(conf)==16 and all(type(x)is int and 0<=x<=64 for x in conf),'Invalid confusion')
    need(all(sum(conf[c*4:c*4+4])==64 for c in range(4)),'Unbalanced score rows')
    diagonal=[conf[c*5] for c in range(4)]
    need(value['total']==256 and value['correct']==sum(diagonal) and value['perClassCorrect']==diagonal and value['recalls']==[n/64 for n in diagonal],'Score totals/recalls')
    need(math.isfinite(value['meanCE']) and value['meanCE']>=0,'Invalid score CE')

def panel_reasons(panel):
    score(panel['initial']);score(panel['final'])
    controls=panel['controls'];need(set(controls)==set(CONTROLS[1:]+['reversedOpposite','zero']),'Control set')
    for item in controls.values():score(item)
    for name in ['first','final','zero']:need(controls[name]['correct']==64,name+' structural balance')
    final=panel['final'];opposite=controls['reversedOpposite'];reverse=controls['reversed']
    need(opposite['confusion']==final['confusion'] and abs(opposite['meanCE']-final['meanCE'])<=1e-10,'Reversal identity')
    need(all(reverse['confusion'][c*4+k]==opposite['confusion'][(c^1)*4+k] for c in range(4) for k in range(4)),'Reversal original/opposite relation')
    need(controls['sorted']['correct']<=128,'Sorted structural bound')
    reasons=[]
    if final['correct']<192:reasons.append('accuracy')
    if min(final['perClassCorrect'])<40:reasons.append('class-recall')
    if final['correct']-panel['initial']['correct']<32:reasons.append('initial-gain')
    if final['meanCE']>=panel['initial']['meanCE']:reasons.append('test-ce')
    if final['correct']-controls['sorted']['correct']<64:reasons.append('sorted-margin')
    return reasons

def manifest(path,seed):
    data=load(path);need(data['recipe']=='periodic-motion-v3' and data['nominalSeed']==str(seed),'Manifest recipe')
    parts=data['partitions'];need([p['partition'] for p in parts]==SPLITS,'Manifest partitions')
    all_pixels=set()
    panels=['reference','reference','reference','phase-only','speed-only','contrast-only','speed-and-contrast']
    for split,panel,p in zip(SPLITS,panels,parts):
        actual=seed if split=='train' else seed^(0xa5a5a5a5a5a5a5a5 if split=='validation' else 0x5a5a5a5a5a5a5a5a)
        need(p['actualRasterSeed']==str(actual) and p['rasterPanel']==panel and p['permutation']==permutation(seed,split),'Manifest actual seed/panel/permutation')
        rng=actual^0x243f6a8885a308d3;draws=[]
        for _ in range(4):rng,draw=next_rng(rng);draws.append((draw>>11)/9007199254740992)
        x,y,high,low=draws;high=.7+.2*high;low=.45+.15*low
        if split=='phase':x=(x+.5)%1;y=(y+.5)%1
        expected_contrast=low if split in ['contrast','speed-and-contrast'] else high
        need((p['deltaX'],p['deltaY'],p['contrast'])==(x,y,expected_contrast),'Actual seed nuisance differs')
        need(0<=p['deltaX']<1 and 0<=p['deltaY']<1 and p['speed']==(2 if split in ['speed','speed-and-contrast'] else 1),'Raster nuisance/speed')
        need((.45<=p['contrast']<=.60) if split in ['contrast','speed-and-contrast'] else (.7<=p['contrast']<=.9),'Raster contrast')
        clips=p['clips'];need(len(clips)==256,'Manifest source count')
        for i,clip in enumerate(clips):
            q,label=divmod(i,4)
            need(clip['label']==label and clip['sourceID']==f'motion-benchmark-audit-v1/{actual}/{panel}/{q%8}-{q//8}/{label}','Truthful source ID')
            need(len(clip['frameSHA256'])==18 and all(is_sha(h) for h in clip['frameSHA256']),'Actual frame identities')
            hashes=clip['controlSHA256'];need(set(hashes)==set(CONTROLS if split in TESTS else ['normal']) and all(is_sha(h) for h in hashes.values()),'Control byte identities')
            need(hashes['normal'] not in all_pixels,'Normal partition pixel leakage/duplicate');all_pixels.add(hashes['normal'])
        b=p['frameBalance'];need(b['balanced'] is True and b['counts']==[[64]*4]*18 and b['uniqueCounts']==[[64]*4]*18,'Fixed-frame histogram size')
        expected=[]
        for t in range(18):
            hs=[sorted(c['frameSHA256'][t] for c in clips if c['label']==label) for label in range(4)]
            need(all(len(set(h))==64 for h in hs) and all(h==hs[0] for h in hs),'Exact fixed-frame class balance')
            expected.append([sha(('\n'.join(h)+'\n').encode()) for h in hs])
        need(b['digests']==expected,'Frame balance bound to actual identities')
        if split in TESTS:
            def hs(control,label):return sorted(c['controlSHA256'][control] for c in clips if c['label']==label)
            for label in range(4):
                need(hs('reversed',label)==hs('normal',label^1),'Reversal pixels')
                need(hs('sorted',label)==hs('sorted',label^1),'Sorted pair pixels')
                for name in ['first','final']:need(hs(name,label)==hs(name,0),'Static control pixels')
    need(len(all_pixels)==1792,'Unique normal source clips')
    return sha(pathlib.Path(path).read_bytes())

def verify_study(report,root):
    root=pathlib.Path(root)
    need(report.get('schema')==1 and report.get('recipe')=='periodic-motion-v3' and report.get('complete') is True and report.get('checksPassed') is True,'Study incomplete/invalid')
    need(report['completedJobs']==9 and report['featureEncodings']==73728 and report['productiveUpdates']==18432,'Study counters')
    need(report['peakResidentBytes']<=512*1024*1024 and 0<report['elapsedSeconds']<=465,'Study resources')
    results=report['results'];need([(r['seed'],r['arm']) for r in results]==[(str(s),a) for s in SEEDS for a in ['fly','shuffled','direct']],'Nine fixed conditions')
    refs=report['artifacts'];need(len(refs)==84 and len({r['filename'] for r in refs})==84,'Artifact counts')
    kinds=collections.Counter(ref['kind'] for ref in refs);need(kinds=={'input-manifest':3,'epoch-checkpoint':72,'result':9},'Artifact kinds')
    for ref in refs:
        path=root/ref['filename'];need(path.name==ref['filename'] and not path.is_symlink() and path.is_file(),'Artifact path')
        need(sha(path.read_bytes())==ref['sha256'],'Artifact SHA256')
    identities={str(s):manifest(root/f'{s}-inputs.json',s) for s in SEEDS}
    graph_path=ROOT/'SignLanguageTranslate/Features/Training/VisualSNN/malecns-visual-patch-v1.json'
    need(sha(graph_path.read_bytes())==GRAPH_SHA,'Protected graph');graph=load(graph_path)
    fly={}
    for r in results:
        seed=int(r['seed']);arm=r['arm'];width=111 if arm=='direct' else 100
        need(r['recipe']=='periodic-motion-v3' and r['graphSHA256']==GRAPH_SHA and r['inputIdentity']==identities[str(seed)],'Result identities')
        expected_wiring='direct-no-recurrence' if arm=='direct' else sha(json.dumps(graph['connectome' if arm=='fly' else 'shuffled'],separators=(',',':')).encode())
        need(r['wiringSHA256']==expected_wiring and r['configuredGain']==.9 and r['effectiveRecurrenceGain']==(0 if arm=='direct' else .9),'Wiring/gain identity')
        need(r['originalHead']['width']==width and r['originalHead']['weights']==original_weights(seed,width),'Original head exact independent parity')
        need(r['finalHead']['width']==width and len(r['finalHead']['weights'])==4*(width+1) and all(math.isfinite(x) for x in r['finalHead']['weights']),'Final head')
        need(r['completedEpochs']==8 and r['updates']==2048 and len(r['history'])==8,'Epoch/update progress')
        expected_features={'train/normal','validation/normal'}|{s+'/'+c for s in TESTS for c in CONTROLS}
        need(set(r['featureHashes'])==expected_features and all(is_sha(h) for h in r['featureHashes'].values()),'Actual feature identities')
        for epoch,metric in enumerate(r['history'],1):
            need(metric['epoch']==epoch and metric['orderSHA256']==order_hash(seed,epoch) and math.isfinite(metric['onlineTrainCE']) and metric['onlineTrainCE']>=0,'History/order')
            score(metric['validation'])
            state=load(root/f'{seed}-{arm}-epoch{epoch}.json')
            need(state['recipe']=='periodic-motion-v3' and state['seed']==str(seed) and state['arm']==arm and state['inputIdentity']==r['inputIdentity'],'Checkpoint identity')
            need(state['completedEpoch']==epoch and state['updates']==epoch*256 and state['history']==r['history'][:epoch],'Full checkpoint history/counter')
            head=state['head'];need(head['width']==width and len(head['weights'])==4*(width+1) and all(math.isfinite(x) for x in head['weights']),'Checkpoint head')
            need(double_hash(head['weights'])==metric['headSHA256'],'Checkpoint head SHA')
            if epoch==8:need(head==r['finalHead'],'Final head binding')
        need(load(root/f'{seed}-{arm}-result.json')==r,'Result file binding')
        score(r['trainInitial']);score(r['trainFinal']);need(set(r['panels'])==set(TESTS),'Test panel set')
        panels={s:panel_reasons(r['panels'][s]) for s in TESTS}
        a=r['activity'];need(a['clips']==256 and 0<=a['nonzeroClips']<=256 and math.isfinite(a['rawMeanVariance']) and a['rawMeanVariance']>=0,'Activity shape')
        need(math.isfinite(a['noninputSpikeFraction']) and a['noninputSpikeFraction']>=0 and a['clippedVoltages']>=0,'Activity finite')
        if arm=='fly':
            shared=[]
            if a['nonzeroClips']<244:shared.append('activity-nonzero')
            if a['rawMeanVariance']<=1e-8:shared.append('activity-variance')
            if not 0<a['noninputSpikeFraction']<=.25:shared.append('activity-spikes')
            if a['clippedVoltages']!=0:shared.append('activity-clipping')
            if r['trainFinal']['meanCE']>=r['trainInitial']['meanCE']:shared.append('train-ce')
            fly[str(seed)]={s:shared+panels[s] for s in TESTS}
    admitted=all(not reasons for panels in fly.values() for reasons in panels.values())
    need(report['gates']==dict(valid=True,deviceAdmitted=admitted,reasons=[],flyPanels=fly),'Independent gate matrix differs')
    need(report['deviceAdmitted']==admitted,'Admission differs')
    return dict(valid=True,deviceAdmitted=admitted,completedJobs=9,uniqueNormalClips=5376,featureEncodings=73728,productiveUpdates=18432,checkpoints=72,flyPanels=fly)

def verify_receipt(path):
    path=pathlib.Path(path);receipt=load(path)
    need(receipt['accepted'] is True and receipt['recipe']=='periodic-motion-v3' and receipt['overallLimitSeconds']==600 and receipt['elapsedBeforeCommitSeconds']<600,'Closing receipt')
    evidence=path.parent/receipt['evidenceFilename'];summary=path.parent/receipt['summaryFilename']
    need(evidence.name==receipt['evidenceFilename'] and summary.name==receipt['summaryFilename'],'Closing reference paths')
    need(sha(evidence.read_bytes())==receipt['evidenceSHA256'] and sha(summary.read_bytes())==receipt['summarySHA256'],'Closing referenced SHA')
    report=load(evidence);root=path.parent/report['runner']['artifactsDirectory']
    verified=verify_study(report,root)
    need(receipt['deviceAdmitted']==verified['deviceAdmitted'],'Closing admission')
    need(sha((root/'compiled-kernel').read_bytes())==report['provenance']['binarySHA256'],'Binary provenance')
    need(sha((root/'review.json').read_bytes())==report['provenance']['reviewSHA256'],'Review provenance')
    for key,value in report['provenance'].items():
        if key.startswith('sha256:'):need(sha((ROOT/key[7:]).read_bytes())==value,'Current source SHA '+key)
    return verified

if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__);parser.add_argument('--receipt',type=pathlib.Path,required=True)
    args=parser.parse_args();print(json.dumps(verify_receipt(args.receipt),sort_keys=True,indent=2))
