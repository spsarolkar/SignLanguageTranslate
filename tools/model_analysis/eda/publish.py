"""Build the public aggregate-only release material and private reproducibility packet."""
import csv
import hashlib
import json
import os
import shutil
import sys
import zipfile
from pathlib import Path
import matplotlib
matplotlib.use('Agg')
import matplotlib.pyplot as plt
import numpy as np
from matplotlib.ticker import PercentFormatter
from trials import write,sha
from motion import NAMES

def publish(p):
    os.umask(0o077)
    public=p/'public';public.mkdir(exist_ok=True)
    fetch=lambda name:json.loads((p/name).read_text())
    eda=fetch('eda-splits.json'); motion=fetch('motion-tests.json')['conditions']; tr=fetch('trial-results.json')
    kin=fetch('wrist-placement-controls.json')['counts']; matched=fetch('matched-errors.json');src=fetch('sources.json')
    assert sum(row['clips'] for row in eda.values())==4257
    assert sum(row['frames'] for row in eda.values())==273515
    assert all((r['labels']==262 and r['categories']==15 and r['total_frames_without_center']==0 and r['extractor_revision_known']==0) for r in eda.values())
    assert all(max(abs(q-40.) for q in r['frame_interval_range_ms'])<1e-7 for r in eda.values())
    analysis={'version':1,'study_date':'2026-12-05','title':'What motion changed the models’ answers?',
        'dataset':'Corrected INCLUDE isolated sign recognition','data_revision':src['dataset_revision'],'stored_timestep_ms':40,'all_clips':4257,'all_frames':273515,
        'evaluation':'Frozen-model interventions and augmentation comparisons use all 486 validation clips. The new trials never opened the test tensors. Descriptive split summaries cover all 4,257 clips.',
        'validation_scope':'Closed-set isolated recorded signs. Signer identities unavailable. The original validation split also selected the incumbent checkpoints. Diagnostic changes may produce unusual or anatomically inconsistent inputs.',
        'splits':eda,'movement_validation':{'clips':486,'models':NAMES,'conditions':motion,'geometry_controls_correct':kin,
           'method':'Pin each tracked hand to its first observed wrist in the neck-centred coordinate system, allowing its internal layout to change; or retain the wrist path and freeze each joint’s offset from its wrist on its first joint observation. Both preserve tracking confidence, missing slots, frame order and the unchanged body channel. Hand layout includes orientation as well as finger configuration. Additional whole-clip controls either fix wrists at their average location, keep redundant body-wrist offsets aligned, or reverse observed wrist positions. None is a live input policy.'},
        'same_sign_validation_matches':matched,
        'augmentation':{'start':'Identical frozen offline Transformer','epochs':4,'updates_per_arm':212,'seed':20261205,'validation':tr['validation'],'paired_clean':tr['paired_clean'],
           'candidate_selected':tr['promising_by_predeclared_gate'],'history':fetch('trial-history.json'),'decision':'Retain the current release checkpoint. Mild timing and scale changes failed to improve on ordinary matched fine-tuning of this checkpoint.'},
        'next_experiment':'Keep wrist trajectories and changes in the hand layout intact. Evaluate natural changes of signing pace and framing on new signers. Try an explicit wrist-path plus hand-relative representation as a separate train-only ablation with matched seeds and training budgets.',
        'sources':[{'label':'The INCLUDE dataset','url':'https://github.com/AI4Bharat/sign-language.ai4bharat.org/blob/master/docs/INCLUDE.md'},
                   {'label':'Word-level Deep Sign Language Recognition from Video, WACV 2020','url':'https://openaccess.thecvf.com/content_WACV_2020/html/Li_Word-Level_Deep_Sign_Language_Recognition_From_Video_A_New_Large-Scale_WACV_2020_paper.html'},
                   {'label':'ChaLearn signer-independent isolated sign language recognition challenge','url':'https://openaccess.thecvf.com/content/CVPR2021W/ChaLearn/papers/Sincan_ChaLearn_LAP_Large_Scale_Signer_Independent_Isolated_Sign_Language_Recognition_CVPRW_2021_paper.pdf'}]}
    analysis['sources'][1]['url']='https://openaccess.thecvf.com/content_WACV_2020/papers/Li_Word-level_Deep_Sign_Language_Recognition_from_Video_A_New_Large-scale_WACV_2020_paper.pdf'
    write(public/'eda-movement-study.json',analysis)
    fig,ax=plt.subplots(figsize=(8.6,4.0),layout='constrained')
    palette=['#918775','#0A6170','#AB4A28']
    modes=['Unchanged recordings','Reverse wrist paths','Fix hand layouts','Pin wrists to first position']
    ax.set_xlim(0,500); ax.set_ylim(-.67,3.60); yy=np.arange(4)[::-1]
    for j,name in enumerate(NAMES):
        vals=[motion['unchanged'][name]['correct'],kin['reverse_wrist_path_and_body_wrist'][name],motion['both_hand_shape'][name]['correct'],motion['both_wrist_path'][name]['correct']]
        off=(1-j)*.18
        ax.barh(yy+off,vals,height=.16,color=palette[j],label=name)
        for y,v in zip(yy+off,vals): ax.text(v+4,y,str(v),fontsize=8,va='center',color='#233240')
    ax.set_yticks(yy,modes);ax.spines[['top','right','left']].set_visible(False);ax.tick_params(axis='y',length=0)
    ax.set_xlabel('Correct answers on the same 486 validation clips');ax.legend(loc='upper center',bbox_to_anchor=(.47,1.20),frameon=False,ncol=3,fontsize=8.5)
    ax.grid(axis='x',color='#dde3e3');ax.set_axisbelow(True)
    fig.savefig(public/'movement-validation.png',dpi=180);plt.close(fig)
    fig,ax=plt.subplots(figsize=(7.2,3.6),layout='constrained');ax.set_xlim(-.3,4.55)
    hist=analysis['augmentation']['history'];ax.axhline(tr['validation']['frozen']['clean']['correct'],linestyle=':',c='#676960',lw=1)
    for arm,color,label,offset in [('matched_control',palette[1],'Ordinary fine-tuning',.48),('mild_augmentation',palette[2],'With scale and timing changes',-.72)]:
        rows=[r for r in hist if r['arm']==arm]; ys=[446]+[r['correct'] for r in rows]
        ax.plot(range(5),ys,'o-',c=color,label=label,lw=2);ax.text(4.1,ys[-1]+offset,f'{ys[-1]}/486',fontsize=9,c=color)
    ax.set_xticks(range(5));ax.set_xlabel('Additional training epoch');ax.set_ylabel('Correct validation answers');ax.grid(axis='y',color='#dde3e3')
    ax.set_ylim(min(r['correct'] for r in hist+[{'correct':446}])-2,max(r['correct'] for r in hist)+3)
    ax.spines[['top','right']].set_visible(False);ax.legend(frameon=False,fontsize=9,ncol=2,loc='upper center',bbox_to_anchor=(.5,1.18))
    fig.savefig(public/'augmentation-validation.png',dpi=180);plt.close(fig)
    story='''# What changed a sign prediction?

We started with saved Apple Vision measurements and three trained classifiers of isolated Indian Sign Language signs. The question was whether the models used the path of the hands, the layout of fingers around each wrist, or both. Every experiment here runs on the existing Mac data.

## First we counted what the models could see

The corrected dataset contains 4,257 clips, 273,515 recorded pose frames and 262 signs grouped into 15 categories. The counts are 3,384 training, 486 validation and 387 held-out test clips. The stored poses are 40 milliseconds apart. The median clip lasts 2.44 seconds in training and validation, and 2.40 seconds in test, measured from first to last pose. Validation included 85.3% of potential body points, 92.2% of left-hand points and 88.7% of right-hand points with positive tracking confidence. Those percentages describe detected slots across all frames. They are distinct from prediction confidence.

All labels occur in every split. Training support ranges from two to 18 clips per sign. On test, 137 signs appear once and the other 125 appear twice. The manifest supplies no signer identity, and the pose records have no recorded extractor revision. A new-signer evaluation and a versioned extractor are important before broader claims. The neck-or-nose fallback used by the models had at least one available anchor in every recorded frame.

## Then we changed one part of the movement

We replayed the original frozen checkpoints on all 486 validation recordings. All 1,458 original predictions matched the earlier recorded replay exactly. In one intervention we pinned both tracked hand wrists at their first observed location relative to the body anchor, allowing the fingers to keep changing relative to the wrist. In another we kept the wrist paths intact and held each hand landmark’s shape relative to its wrist at its first observed offset. This also removes changes in orientation. Frames, reported confidence and missing measurements were preserved. The separate body wrist landmarks were left alone in those two tests.

| Correct answers out of 486 validation clips | BiLSTM | Offline Transformer | Streaming Transformer at clip end |
|---|---:|---:|---:|
| Unchanged recording | 412 | 446 | 438 |
| Both detected hand wrists fixed at their initial positions | 8 | 10 | 19 |
| Both hand layouts around the wrists fixed | 95 | 105 | 110 |
| Both hands held at average wrist positions, hand-to-body-wrist offsets preserved | 22 | 40 | 64 |
| Only redundant body wrists moved to average locations | 384 | 420 | 412 |
| Observed wrist paths played in reverse order, hand layouts stay in chronological order and matching body wrists move with each hand | 113 | 139 | 169 |

The reverse-order control preserves every observed wrist position, but presents it at another point in the movement. The sharp loss suggests that timing of location relative to hand layout and the rest of the body matters to these checkpoints. Artificially fixing or reversing a hand can look anatomically strange, and the average/reversal controls use clip-end information. The results describe model dependence on these recordings. A qualified signer can assess the linguistic interpretation. The result for the offline Transformer when fixing just the named right wrist was 29 correct, versus 241 when fixing just the left wrist. The detector’s left and right labels alone do not establish a signer’s dominant hand.

For 32 validation labels the offline Transformer recognized one recording but missed another. Within those matched signs, the missed recording was a median 0.38 seconds shorter and its right-hand tracking coverage was a median 0.10 percentage points higher. Across this small cohort, blanket hand-tracking failure did not account for the errors. Signer, capture conditions and timing could all contribute. These paired recordings would be a useful place to collect more examples with known signers.

## Would mild augmentation help?

We wrote the comparison and acceptance criteria before fitting. Two private, sequential fine-tunes began with identical offline Transformer weights. Each used the same 3,384 training clips, seed, optimizer, batches and four extra epochs. One arm used the standard inputs. The other scaled the spatial coordinates by a random factor between 0.90 and 1.10 and applied a mild monotone time warp. The warp preserves ordering and endpoints and changes the original sampled position by at most about 2.3 steps out of 60. Neither operation mirrors a hand or swaps a label. Simulated changes are an engineering hypothesis and need confirmation on real signed examples.

| Final results on 486 original validation clips | Correct | Cross-entropy loss |
|---|---:|---:|
| Existing checkpoint | 446 | 0.295 |
| Four more epochs with original inputs | 453 | 0.241 |
| Four more epochs with mild scale and time augmentation | 451 | 0.242 |

The augmentation arm gained five answers over the starting checkpoint. Relative to the matched fine-tune, it recovered one and lost three. Under the four simulated scale or timing stresses, its average was 451.0 correct versus 449.75 for the matched control. The clean-validation promotion rule required five additional correct answers over both comparison arms, equal or lower loss, and a stress average at least as high. The augmentation failed the clean comparison. We kept the deployed weights and tested no candidate on the held-out test clips. A single seed and a validation set already used for model selection make these exploratory results.

## What we do with this result

Preserve both wrist paths and within-hand motion in the next representation. Compare a model with explicit wrist trajectory and hand-relative coordinates against the existing features, using matched seeds, compute and selection criteria on training and validation. Measure ordinary fine-tuning separately. Collect authorized new-signer examples at different speeds, signing styles, camera distances and hand visibility. Evaluate natural variations, recording failures as well as improvements. These experiments are independent of physical iPad testing.

The [original INCLUDE dataset description](https://github.com/AI4Bharat/sign-language.ai4bharat.org/blob/master/docs/INCLUDE.md), [word-level video recognition comparison](https://openaccess.thecvf.com/content_WACV_2020/papers/Li_Word-level_Deep_Sign_Language_Recognition_from_Video_A_New_Large-scale_WACV_2020_paper.pdf) and [signer-independent challenge](https://openaccess.thecvf.com/content/CVPR2021W/ChaLearn/papers/Sincan_ChaLearn_LAP_Large_Scale_Signer_Independent_Isolated_Sign_Language_Recognition_CVPRW_2021_paper.pdf) informed the evaluation questions. The counts and intervention results above are measured on our pinned release.
'''
    (public/'experiment-story.md').write_text(story)
    write(public/'action-ledger.json',[
        {'step':1,'question':'What is represented?','action':'Verify manifest SHA and each private shard, then count and inspect all splits.','evidence':'4,257 clips, 273,515 frames, 262 labels. Time step is 40 ms. Every test label has only one or two examples.'},
        {'step':2,'question':'Do the controls reproduce native inference?','action':'Replay every validation clip through the three unmodified checkpoints.','evidence':'1,458 of 1,458 argmax predictions matched the independently stored replay.'},
        {'step':3,'question':'Are wrist paths and changing hand layouts used?','action':'Preserve measurements and confidence, selectively pin or reorder wrist motion and freeze hand-relative geometry. Repeat with hand-to-body wrist alignment.','evidence':'Offline validation score was 446 unchanged, 105 with hand layouts held, 139 with wrist paths reversed and associated body wrists aligned.'},
        {'step':4,'question':'Can tracking failure explain mistakes?','action':'Compare descriptors within labels with both a correct and a missed validation example.','evidence':'In 32 such offline labels, median error clip was 0.38 s shorter, right-hand coverage was only 0.10 percentage points higher.'},
        {'step':5,'question':'Does augmentation outperform the same amount of extra training?','action':'Write acceptance protocol, train two short serial matched arms and compare clean and four fixed stress conditions on validation.','evidence':'Starting 446, ordinary fine-tune 453, mild scaling/timing fine-tune 451 of 486. Selection criterion failed; current checkpoint retained.'},
        {'step':6,'question':'What new evidence could improve the model?','action':'Specify a wrist-trajectory/hand-relative feature control and an independent capture plan with fresh signers.','evidence':'Proposed follow-up. No new-signer or live-device performance measured.'}])
    scripts=p/'reproduce';scripts.mkdir(exist_ok=True)
    for srcfile in ['trials.py','motion.py','placement.py','publish.py']:
        dest=scripts/srcfile
        source=Path(__file__).resolve().parent/srcfile
        if source.resolve()!=dest.resolve():shutil.copy2(source,dest)
    guide='''# Reproduction

Use the existing private INCLUDE release, its training Python environment with PyTorch, NumPy, Matplotlib and safetensors, and one idle Mac training slot. Create an empty private output folder. Use the files in reproduce/. For each of trials.py, motion.py, and placement.py in that order, run the script with two arguments: the INCLUDE root and the output folder. Run publish.py with just the output folder. The bounded comparison takes the same training.lock as the ordinary trainer. It stores metrics and validation predictions without writing model weights. The EDA and movement scripts use inference only. The files in public/ contain aggregate results with no per-clip identifiers, raw keypoints, footage or secret values. The remaining private tables contain study IDs and detailed research results. Keep them private.
'''
    (p/'REPRODUCE.md').write_text(guide)
    def make_zip(path,paths):
        with zipfile.ZipFile(path,'w',compression=zipfile.ZIP_DEFLATED,compresslevel=9) as z:
            for f in sorted(paths):z.write(f,str(f.relative_to(p)))
        with zipfile.ZipFile(path) as z:assert z.testzip() is None
    public_zip=p/'eda-story-public-assets.zip'
    make_zip(public_zip,list(public.iterdir()))
    private_zip=p/'eda-private-reproducibility.zip'
    private_files=[q for q in p.iterdir() if q.is_file() and q.suffix!='.zip' and q.name!='verification.json']
    make_zip(private_zip, private_files+list(scripts.iterdir())+list(public.iterdir()))
    write(p/'verification.json',{'private_sha256':sha(private_zip),'public_sha256':sha(public_zip),'sources_sha256':sha(p/'sources.json'),'public_files':{x.name:sha(x) for x in public.iterdir()}})
if __name__=='__main__':publish(Path(sys.argv[1]))
