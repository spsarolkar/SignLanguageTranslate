"""Corrected-split isolated-sign Transformers, including an incremental causal decoder."""
import json
import math
from pathlib import Path

import numpy as np
import torch
from safetensors.torch import load_file
from torch import nn
from torch.nn import functional as F

BODY = ['nose', 'neck', 'left_eye', 'right_eye', 'left_ear', 'right_ear', 'left_shoulder', 'right_shoulder', 'left_elbow', 'right_elbow', 'left_wrist', 'right_wrist', 'left_hip', 'right_hip', 'left_knee', 'right_knee', 'left_ankle', 'right_ankle']
HAND = ['wrist', 'thumb_cmc', 'thumb_mcp', 'thumb_ip', 'thumb_tip'] + [finger+'_'+part for finger in ['index','middle','ring','little'] for part in ['mcp','pip','dip','tip']]
GROUPS = [('body', BODY), ('left_hand', HAND), ('right_hand', HAND)]
INDEX = {key: {name:i for i,name in enumerate(names)} for key,names in GROUPS}
CAUSAL = 'StreamingTransformer'
TICK = 0.250
STRIDE = 3
STREAK = 3


def frame_features(frame):
    output = np.zeros((60,3), dtype=np.float32)
    body = {p['id']:p for p in frame.get('body') or []}
    center = body.get('neck') or body.get('nose') or {'x':0,'y':0}
    offset = 0
    for key,names in GROUPS:
        for point in frame.get(key) or []:
            j = INDEX[key].get(point['id'])
            if j is not None:
                output[offset+j] = (point['x']-center['x'],point['y']-center['y'],point['confidence'])
        offset += len(names)
    if not np.isfinite(output).all():
        raise ValueError('Nonfinite observation')
    return output.reshape(180)


def tokens(frames, causal):
    if not frames:
        raise ValueError('Empty clip')
    if causal:
        # Observation zero and every STRIDEth subsequent frame. Ending a clip
        # never changes a prior token. Intervening frames retain its last output.
        return np.stack([frame_features(f) for f in frames[::STRIDE]])
    indices=np.rint(np.linspace(0,len(frames)-1,60)).astype(int)
    features=np.stack([frame_features(frames[index]) for index in indices])
    return features.reshape(20,3,180).mean(axis=1)


class Block(nn.Module):
    def __init__(self,d,heads,dropout):
        super().__init__()
        self.heads=heads
        self.norm1=nn.LayerNorm(d)
        self.qkv=nn.Linear(d,3*d)
        self.output=nn.Linear(d,d)
        self.norm2=nn.LayerNorm(d)
        self.ff=nn.Sequential(nn.Linear(d,2*d),nn.GELU(),nn.Dropout(dropout),nn.Linear(2*d,d))
        self.dropout=nn.Dropout(dropout)

    def attention(self,x,causal,mask=None,cache=None):
        b,n,d=x.shape
        q,k,v=self.qkv(self.norm1(x)).reshape(b,n,3,self.heads,d//self.heads).permute(2,0,3,1,4).unbind(0)
        if cache is not None:
            k=torch.cat((cache[0],k),dim=2)
            v=torch.cat((cache[1],v),dim=2)
        attended=F.scaled_dot_product_attention(q,k,v,attn_mask=mask,is_causal=causal)
        x=x+self.dropout(self.output(attended.transpose(1,2).reshape(b,n,d)))
        x=x+self.dropout(self.ff(self.norm2(x)))
        return x,(k,v)


class Classifier(nn.Module):
    def __init__(self,cfg):
        super().__init__()
        d=cfg['projection']
        self.causal=cfg['family']==CAUSAL
        self.projection=nn.Sequential(nn.Linear(180,d),nn.LayerNorm(d),nn.GELU())
        self.blocks=nn.ModuleList(Block(d,cfg['heads'],cfg['dropout']) for _ in range(cfg['layers']))
        self.final=nn.LayerNorm(d)
        self.head=nn.Sequential(nn.Dropout(cfg['dropout']),nn.Linear(d,cfg['classes']))
        self.register_buffer('rates',torch.exp(-math.log(10000.)*torch.arange(0,d,2,dtype=torch.float32)/d))

    def embed(self,x,offset=0):
        pos=torch.arange(offset,offset+x.shape[1],device=x.device,dtype=x.dtype)[:,None]*self.rates
        positional=torch.stack((pos.sin(),pos.cos()),dim=-1).flatten(-2)
        return self.projection(x)+positional

    def sequence(self,x):
        feats=self.embed(x)
        for block in self.blocks:
            feats,_=block.attention(feats,self.causal)
        feats=self.final(feats)
        if self.causal:
            count=torch.arange(1,feats.shape[1]+1,device=x.device)[None,:,None]
            return self.head(feats.cumsum(1)/count)
        return self.head(feats.mean(dim=1))

    def forward(self,x,lengths=None):
        seq=self.sequence(x)
        if not self.causal:
            return seq
        if lengths is None:
            return seq[:,-1]
        return seq[torch.arange(len(seq),device=x.device),lengths-1]

    def step(self,feature,state):
        if not self.causal:
            raise ValueError('Incremental inference requires a causal checkpoint')
        n,previous,total = state if state is not None else (0,[None]*len(self.blocks),0.)
        x=self.embed(feature.reshape(1,1,180),offset=n)
        caches=[]
        for block,kv in zip(self.blocks,previous):
            x,kv=block.attention(x,False,cache=kv)
            caches.append(kv)
        total=total+self.final(x)
        return self.head(total/(n+1))[0,0],(n+1,caches,total)


def load_model(bundle_dir):
    path=Path(bundle_dir)
    cfg=json.loads((path/'config.json').read_text())
    labels=json.loads((path/'labels.json').read_text())
    model=Classifier(cfg)
    model.load_state_dict(load_file(path/'best.safetensors'))
    return model.eval(),labels


def ranked(logits,labels):
    vals,indices=logits.softmax(-1).topk(5)
    return [{'label':labels[int(i)],'probability':float(v)} for i,v in zip(indices,vals)]


def trace_loaded(model,labels,frames):
    start=float(frames[0]['timestamp_s']);previous=-1.; tick=0;state=None
    events=[];streak=0;last=None;commit=None;logits=None
    def emit(t):
        nonlocal streak,last,commit
        probs=logits.softmax(-1);score,idx=probs.max(-1);label=labels[int(idx)]
        streak=streak+1 if label==last else 1
        last=label
        events.append({'time_s':t,'label':label,'probability':float(score)})
        if commit is None and streak>=STREAK:
            commit={'label':label,'time_s':t}
    with torch.inference_mode():
        for i,f in enumerate(frames):
            t=float(f['timestamp_s'])-start
            if not math.isfinite(t) or t<previous:raise ValueError('Nonmonotonic timestamp')
            # Emit preceding ticks before observing this frame (ties include it).
            while tick*TICK < t-1e-8:
                emit(tick*TICK);tick+=1
            if i%STRIDE==0:
                logits,state=model.step(torch.from_numpy(frame_features(f)),state)
            if abs(t-tick*TICK)<1e-8:
                emit(tick*TICK);tick+=1
            previous=t
    return {'events':events,'commit':commit,'duration_s':previous,'final_top5':ranked(logits,labels)}


def stream_trace(bundle_dir,frames):
    model,labels=load_model(bundle_dir)
    return trace_loaded(model,labels,frames)


def predict(bundle_dir,frames):
    model,labels=load_model(bundle_dir)
    with torch.inference_mode():
        x=torch.from_numpy(tokens(frames,model.causal))[None]
        return ranked(model(x)[0],labels)
