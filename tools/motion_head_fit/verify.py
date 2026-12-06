#!/usr/bin/env python3
"""Independent saved-training-data arithmetic; no circuit execution or new fit."""
import argparse,collections,hashlib,importlib.util,json,math,pathlib,struct
ROOT=pathlib.Path(__file__).resolve().parents[2]
spec=importlib.util.spec_from_file_location('frozen_v3_arithmetic',ROOT/'tools/periodic_motion_learning/verify.py')
old=importlib.util.module_from_spec(spec);spec.loader.exec_module(old)
RECIPE='motion-head-fit-v1'

def need(condition,text):
    if not condition:raise ValueError(text)
def sha(data):return hashlib.sha256(data).hexdigest()
def load(path):return json.loads(pathlib.Path(path).read_text(),parse_constant=lambda s: (_ for _ in ()).throw(ValueError('Nonfinite JSON '+s)))
def near(a,b,tolerance=1e-9):return math.isfinite(a) and math.isfinite(b) and abs(a-b)<=tolerance*(1+abs(b))
def numeric_equal(actual,expected,text):
    if isinstance(expected,dict):
        need(set(actual)==set(expected),text+' keys')
        for key,value in expected.items():numeric_equal(actual[key],value,text+'/'+key)
    elif isinstance(expected,list):
        need(len(actual)==len(expected),text+' length')
        for a,b in zip(actual,expected):numeric_equal(a,b,text)
    elif isinstance(expected,float):need(near(actual,expected),text)
    else:need(actual==expected,text)
def read_matrix(data,width,labels):
    need(width in range(1,4097) and len(data)==256*width*8 and labels==[i%4 for i in range(256)],'Feature matrix shape/labels')
    flat=struct.unpack('<'+str(256*width)+'d',data);rows=[flat[i*width:(i+1)*width] for i in range(256)]
    need(all(all(math.isfinite(x) for x in row) and sum(x*x for x in row)<=1+3e-12 for row in rows),'Feature finite/unit norm')
    return rows

def calculate(head,rows,labels):
    width=head['width'];weights=head['weights'];need(len(weights)==4*(width+1) and all(math.isfinite(x) for x in weights),'Finite head shape')
    need(len(rows)==256 and len(labels)==256 and all(len(x)==width for x in rows),'Objective rows')
    gradient=[0.0]*len(weights);confusion=[0]*16;loss=0.0;minimum=1.0
    for x,label in zip(rows,labels):
        logits=[]
        for c in range(4):
            value=weights[c*(width+1)+width]
            for j in range(width):value += weights[c*(width+1)+j]*x[j]
            logits.append(value)
        largest=max(logits);exps=[math.exp(z-largest) for z in logits];total=sum(exps);p=[q/total for q in exps]
        loss+=largest+math.log(total)-logits[label];minimum=min(minimum,p[label]);confusion[label*4+max(range(4),key=lambda c:p[c])]+=1
        for c in range(4):
            delta=(p[c]-(c==label))/256;offset=c*(width+1)
            for j in range(width):gradient[offset+j]+=delta*x[j]
            gradient[offset+width]+=delta
    diagonal=[confusion[i*5] for i in range(4)];norm=math.sqrt(sum(w*w for w in weights));gnorm=math.sqrt(sum(g*g for g in gradient));gap=sum(w*g for w,g in zip(weights,gradient))+8*gnorm
    return dict(score=dict(confusion=confusion,meanCE=loss/256,total=256,correct=sum(diagonal),perClassCorrect=diagonal,recalls=[x/64 for x in diagonal]),gradient=gradient,norm=norm,gradientNorm=gnorm,gapRaw=gap,numericalGap=max(0,gap)+1e-10,minimumTrueProbability=minimum)
def check_evaluation(value,head,rows,labels):numeric_equal(value,calculate(head,rows,labels),'Objective/certificate recomputation')
def metric(iteration,e):return {k:e[k] for k in ['norm','gradientNorm','gapRaw','numericalGap','minimumTrueProbability']}|dict(iteration=iteration,ce=e['score']['meanCE'],correct=e['score']['correct'],perClassCorrect=e['score']['perClassCorrect'])
def representation(rows,labels):
    width=len(rows[0]);means=[[0.0]*width for _ in range(4)];groups={}
    for row,label in zip(rows,labels):
        for j,x in enumerate(row):means[label][j]+=x/64
        key=struct.pack('<'+str(width)+'d',*row);groups.setdefault(key,[0]*4)[label]+=1
    variances=[0.0]*4
    for row,label in zip(rows,labels):
        for j,x in enumerate(row):variances[label]+=(x-means[label][j])**2/(64*width)
    return dict(constantColumns=sum(all(row[j]==rows[0][j] for row in rows) for j in range(width)),zeroColumns=sum(all(row[j]==0 for row in rows) for j in range(width)),distinctRows=len(groups),collisionCeilingCorrect=sum(max(counts) for counts in groups.values()),classMeans=means,withinClassMeanVariance=variances,centroidDistances=[[math.sqrt(sum((a-b)**2 for a,b in zip(x,y))) for y in means] for x in means],collidedGroups=[groups[k] for k in sorted(groups) if sum(x>0 for x in groups[k])>1])
def moments(rows):
    width=len(rows[0]);mean=[0.0]*width;m2=[0.0]*width
    for count,row in enumerate(rows,1):
        for j,x in enumerate(row):
            delta=x-mean[j];mean[j]+=delta/count;m2[j]+=delta*(x-mean[j])
    variance=[max(0,v/len(rows)) for v in m2]
    return dict(count=len(rows),mean=mean,variance=variance,meanVariance=sum(variance)/width)
def activity_metadata(meta,rows):
    numeric_equal(meta['normalizedMoments'],moments(rows),'Normalized moments')
    raw=meta['rawMoments'];width=len(rows[0]);need(raw['count']==256 and len(raw['mean'])==width and len(raw['variance'])==width,'Raw moment shape')
    need(all(math.isfinite(x) for x in raw['mean']) and all(math.isfinite(x) and x>=0 for x in raw['variance']) and near(raw['meanVariance'],sum(raw['variance'])/width),'Raw moment values')
    a=meta['activity'];need(a['clips']==256 and a['nonzeroClips']==sum(any(x!=0 for x in row) for row in rows) and near(a['rawMeanVariance'],raw['meanVariance']),'Raw activity/features binding')
    need(a['clippedVoltages']==sum(a[p]['clippedVoltages'] for p in ['input','internalCells','output']),'Clipping total')
    cells=a['internalCells']['cells']+a['output']['cells'];spikes=a['internalCells']['spikes']+a['output']['spikes']
    need(near(a['noninputSpikeFraction'],spikes/(cells*18*256) if cells else 0),'Noninput fraction')
    for pop in [a[p] for p in ['input','internalCells','output']]+list(a['byType'].values()):
        need(all(type(pop[k]) is int and pop[k]>=0 for k in ['cells','spikes','activeCellClipPairs','clipsWithSpikes','clippedVoltages']),'Population counters')
        need(pop['spikes']<=pop['cells']*18*256 and pop['activeCellClipPairs']<=pop['cells']*256 and pop['clipsWithSpikes']<=256 and math.isfinite(pop['peakPreResetVoltage']),'Population bounds')

def outcome(baseline,reference,rep):
    fits=lambda e:e['score']['correct']>=244 and min(e['score']['perClassCorrect'])>=60
    a,b=fits(baseline['final']),fits(reference['final']);domain=baseline['final']['norm']<=8;comparable=domain and baseline['unclippedAgreement'];converged=reference['termination']=='gap-tolerance'
    delta=reference['final']['score']['meanCE']-baseline['final']['score']['meanCE'];witness=b and not a and comparable and delta< -1e-6
    interpretation=('both-training-fits' if a and b else 'baseline-training-fit' if a else 'improved-reference-training-fit' if witness else 'reference-training-fit-without-comparable-ce-improvement' if b else 'near-optimal-bounded-ce-without-training-fit' if converged else 'reference-cap-inconclusive')
    return dict(baselineFits=a,referenceFits=b,referenceConverged=converged,baselineWithinReferenceDomain=domain,baselineObjectiveComparable=comparable,exactCollisionCeilingBelow244=rep['collisionCeilingCorrect']<244,optimizationWitness=witness,ceReferenceMinusBaseline=delta,correctReferenceMinusBaseline=reference['final']['score']['correct']-baseline['final']['score']['correct'],interpretation=interpretation,deviceAdmitted=False)
def verify_inputs(path,synthetic=False):
    inputs=load(path);need(inputs['recipe']==RECIPE and inputs['seed']=='241' and inputs['panel']=='reference' and inputs['speed']==1,'Training-only source recipe')
    rng=241^0x243f6a8885a308d3;draws=[]
    for _ in range(4):rng,draw=old.next_rng(rng);draws.append((draw>>11)/9007199254740992)
    need((inputs['deltaX'],inputs['deltaY'],inputs['contrast'])==(draws[0],draws[1],.7+.2*draws[2]),'Actual raster nuisances')
    clips=inputs['clips'];need(len(clips)==256,'Source clip count');unique=set()
    for i,clip in enumerate(clips):
        q,label=divmod(i,4);prefix='synthetic-head-fit-fixture' if synthetic else 'motion-benchmark-audit-v1';need(clip['sourceID']==f'{prefix}/241/reference/{q%8}-{q//8}/{label}' and clip['label']==label,'Source identity/order')
        need(old.is_sha(clip['inputSHA256']) and clip['inputSHA256'] not in unique,'Source pixel identity');unique.add(clip['inputSHA256'])
        need(len(clip['frameSHA256'])==18 and all(old.is_sha(x) for x in clip['frameSHA256']),'Frame identities')
    expected=[]
    for t in range(18):
        hs=[sorted(c['frameSHA256'][t] for c in clips if c['label']==label) for label in range(4)]
        need(all(h==hs[0] and len(set(h))==64 for h in hs),'Fixed-frame balance')
        expected.append([sha(('\n'.join(h)+'\n').encode()) for h in hs])
    need(inputs['frameBalance']==dict(balanced=True,counts=[[64]*4]*18,uniqueCounts=[[64]*4]*18,digests=expected),'Frame balance evidence')
    return sha(pathlib.Path(path).read_bytes())
def verify_study(report,root,allowSynthetic=False):
    root=pathlib.Path(root)
    synthetic=report.get('provenance',{}).get('syntheticFixture')=='true'
    need(not synthetic or allowSynthetic,'Synthetic fixture is not scientific evidence')
    need(report.get('schema')==1 and report.get('recipe')==RECIPE and report.get('seed')=='241' and report.get('complete') is True and report.get('checksPassed') is True and report.get('deviceAdmitted') is False,'Diagnostic completion/admission')
    need(report['completedFits']==6 and report['featureEncodings']==768 and report['productiveUpdates']==6144,'Diagnostic counters')
    need(0<report['elapsedSeconds']<=465 and 0<=report['peakResidentBytes']<=512*1024*1024,'Diagnostic resources')
    comps=report['comparisons'];need([c['arm'] for c in comps]==['fly','shuffled','direct'],'Three matched arms/six fits')
    refs=report['artifacts'];need(len({x['filename'] for x in refs})==len(refs),'Duplicate artifact reference')
    refmap={x['filename']:x for x in refs}
    for ref in refs:
        path=root/ref['filename'];need(path.name==ref['filename'] and not path.is_symlink() and path.is_file(),'Artifact path')
        need(path.stat().st_size<=16*1024*1024 and sha(path.read_bytes())==ref['sha256'],'Artifact SHA/size')
    input_identity=verify_inputs(root/'241-inputs.json',synthetic=synthetic);expected_names={'241-inputs.json'};steps=0
    graph=load(ROOT/'SignLanguageTranslate/Features/Training/VisualSNN/malecns-visual-patch-v1.json')
    for comp in comps:
        arm=comp['arm'];width=111 if arm=='direct' else 100;meta=load(root/f'{arm}-features.json');labels=meta['labels']
        need(meta['recipe']==RECIPE and meta['seed']=='241' and meta['arm']==arm and meta['width']==width and meta['count']==256 and meta['graphSHA256']==old.GRAPH_SHA,'Feature metadata')
        need(comp['recipe']==RECIPE and comp['seed']=='241' and comp['inputIdentity']==input_identity==meta['inputIdentity'],'Matched actual inputs')
        data=(root/f'{arm}-features.bin').read_bytes();need(sha(data)==meta['featureSHA256']==comp['featureSHA256'],'Shared matrix binding')
        rows=read_matrix(data,width,labels);rep=representation(rows,labels);numeric_equal(meta['representation'],rep,'Representation checks');activity_metadata(meta,rows)
        wiring='direct-no-recurrence' if arm=='direct' else sha(json.dumps(graph['connectome' if arm=='fly' else 'shuffled'],separators=(',',':')).encode())
        need(meta['wiringSHA256']==wiring,'Wiring identity')
        initial=dict(width=width,weights=old.original_weights(241,width));need(comp['originalHead']==initial,'Original head')
        baseline,reference=comp['baseline'],comp['reference'];check_evaluation(baseline['initial'],initial,rows,labels);check_evaluation(baseline['final'],baseline['head'],rows,labels)
        need(len(baseline['history'])==8 and math.isfinite(baseline['productionParityError']) and baseline['productionParityError']>=0,'Baseline epochs/parity')
        for epoch,entry in enumerate(baseline['history'],1):
            need(entry['epoch']==epoch and entry['updates']==epoch*256 and entry['orderSHA256']==old.order_hash(241,epoch) and math.isfinite(entry['onlineCE']) and entry['onlineCE']>=0,'Baseline progress/order')
            name=f'{arm}-baseline-epoch{epoch}.json';expected_names.add(name);state=load(root/name)
            need(state['recipe']==RECIPE and state['seed']=='241' and state['solver']=='baseline' and state['arm']==arm and state['featureSHA256']==comp['featureSHA256'] and state['inputIdentity']==input_identity,'Baseline state identity')
            need(state['history']==baseline['history'][:epoch] and state['epoch']==entry and old.double_hash(state['head']['weights'])==entry['headSHA256'],'Baseline state/history binding')
            check_evaluation(entry['evaluation'],state['head'],rows,labels)
            if epoch==8:need(state['head']==baseline['head'] and entry['evaluation']==baseline['final'],'Baseline final binding')
        need(near(baseline['productionParityError'],0,1e-12) if baseline['unclippedAgreement'] else True,'Unclipped parity')
        need(baseline['unclippedAgreement']==(baseline['final']['minimumTrueProbability']>1e-12 and baseline['productionParityError']<=1e-12),'Baseline objective comparability')
        check_evaluation(reference['final'],reference['head'],rows,labels)
        history=reference['history'];n=len(history)-1;need(0<=n<=8192 and type(reference['projections']) is int and 0<=reference['projections']<=n,'Reference cap/projections');steps+=n
        numeric_equal(history[0],metric(0,calculate(initial,rows,labels)),'Reference same initialization')
        for i,item in enumerate(history):
            need(item['iteration']==i and item['norm']<=8 and item['gapRaw']>= -1e-10 and item['minimumTrueProbability']>1e-12,'Reference feasible progress')
            need(all(math.isfinite(item[k]) for k in ['ce','norm','gradientNorm','gapRaw','numericalGap','minimumTrueProbability']),'Finite history')
            need(near(item['numericalGap'],max(0,item['gapRaw'])+1e-10,1e-12),'History gap formula')
            need(item['correct']==sum(item['perClassCorrect']) and len(item['perClassCorrect'])==4 and all(0<=x<=64 for x in item['perClassCorrect']),'History counts')
            if i:need(item['ce']<=history[i-1]['ce']+1e-10,'Monotone reference CE')
            if i<n:need(item['numericalGap']>1e-4,'Reference must stop at first convergence')
        final=reference['final'];need(reference['termination']==('gap-tolerance' if final['numericalGap']<=1e-4 else 'iteration-cap'),'Termination meaning')
        if reference['termination']=='iteration-cap':need(n==8192,'Reference fixed cap')
        numeric_equal(history[-1],metric(n,final),'Final reference history')
        points=[0]+list(range(128,n+1,128))
        if n%128:points.append(n)
        segments=[];concatenated=[]
        for iteration in points:
            segment_name=f'{arm}-reference-history-{iteration}.json';state_name=f'{arm}-reference-step{iteration}.json';expected_names.update([segment_name,state_name])
            segment=load(root/segment_name);concatenated+=segment;segments.append(refmap[segment_name]);state=load(root/state_name)
            need(state['recipe']==RECIPE and state['seed']=='241' and state['solver']=='reference' and state['arm']==arm and state['inputIdentity']==input_identity and state['featureSHA256']==comp['featureSHA256'] and state['iteration']==iteration,'Reference state identity')
            need(state['historySegments']==segments and concatenated==history[:iteration+1],'Full reference segmented history')
            check_evaluation(state['evaluation'],state['head'],rows,labels);numeric_equal(history[iteration],metric(iteration,state['evaluation']),'Checkpoint metric')
            if iteration==n:need(state['head']==reference['head'] and state['evaluation']==final,'Reference full final state')
        for solver,value in [('baseline',baseline),('reference',reference)]:
            name=f'{arm}-{solver}-result.json';expected_names.add(name);need(load(root/name)==value,'Fit result binding')
        numeric_equal(comp['outcome'],outcome(baseline,reference,rep),'Outcome/witness/admission')
        expected_names.update([f'{arm}-features.bin',f'{arm}-features.json'])
    need(set(refmap)==expected_names,'Missing/extra/mismatched artifacts')
    need(report['referenceSteps']==steps and report['referenceGradientEvaluations']==steps+3 and report['baselineGradientEvaluations']==27 and report['productionScoreEvaluations']==9,'Actual evaluation counters')
    return dict(valid=True,completedFits=6,featureEncodings=768,productiveUpdates=6144,referenceSteps=steps,deviceAdmitted=False,outcomes={c['arm']:c['outcome'] for c in comps},artifacts=len(refs))
def verify_receipt(path):
    path=pathlib.Path(path);receipt=load(path);need(receipt['recipe']==RECIPE and receipt['accepted'] is True and receipt['deviceAdmitted'] is False and receipt['elapsedBeforeCommitSeconds']<600,'Closing receipt')
    evidence=path.parent/receipt['evidenceFilename'];summary=path.parent/receipt['summaryFilename']
    need(evidence.name==receipt['evidenceFilename'] and summary.name==receipt['summaryFilename'] and sha(evidence.read_bytes())==receipt['evidenceSHA256'] and sha(summary.read_bytes())==receipt['summarySHA256'],'Closing references')
    report=load(evidence);root=path.parent/report['runner']['artifactsDirectory'];verified=verify_study(report,root)
    need(load(root/'protected-before.json')==load(root/'protected-after.json') and report['runner']['protectedFilesUnchanged'] is True,'Protected raw files')
    need(sha((root/'compiled-kernel').read_bytes())==report['provenance']['binarySHA256'],'Binary identity')
    need(sha((root/'review.json').read_bytes())==report['provenance']['reviewSHA256'],'Review identity')
    for name,field in [('protected-before.json','protectedBeforeSHA256'),('protected-after.json','protectedAfterSHA256')]:
        need(sha((root/name).read_bytes())==report['runner'][field],'Protected inventory SHA')
    for key,value in report['provenance'].items():
        if key.startswith('sha256:'):need(sha((ROOT/key[7:]).read_bytes())==value,'Current source '+key)
    return verified
if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__);parser.add_argument('--receipt',type=pathlib.Path,required=True);args=parser.parse_args();print(json.dumps(verify_receipt(args.receipt),sort_keys=True,indent=2))
