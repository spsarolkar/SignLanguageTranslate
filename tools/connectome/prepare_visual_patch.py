#!/usr/bin/env python3
"""Reproducible, bounded MaleCNS motion-motif ablation, not a complete eye model."""
import argparse
import collections
import hashlib
import json
from pathlib import Path
from prepare_malecns import shuffled_control, signature, digest

T4 = {'T4a', 'T4b', 'T4c', 'T4d'}
T5 = {'T5a', 'T5b', 'T5c', 'T5d'}
TYPES = T4 | T5 | {'L1','L2','L3','L5','Mi1','Mi4','Mi9','Tm1','Tm2','Tm3','Tm4','Tm9','C3','CT1','TmY15'}

def distance(point, center):
    q, r = point[0]-center[0], point[1]-center[1]
    return max(abs(q), abs(r), abs(q-r))

def reachable(count, edges, inputs):
    adjacency = [[] for _ in range(count)]
    for a,b,_ in edges: adjacency[a].append(b)
    seen=set(inputs); queue=list(inputs)
    for a in queue:
        for b in adjacency[a]:
            if b not in seen: seen.add(b); queue.append(b)
    return seen

def build(raw, output, radius=1, halo=2, center=(18,20)):
    import numpy as np
    import pyarrow as pa
    import pyarrow.feather as feather
    import pyarrow.ipc as ipc
    sources=json.loads((raw/'sources.json').read_text())
    for source in sources:
        h=hashlib.sha256()
        with (raw/source['filename']).open('rb') as stream:
            for block in iter(lambda: stream.read(8*1024*1024), b''): h.update(block)
        if h.hexdigest()!=source['sha256']: raise ValueError('Pinned source hash mismatch')
    annotations=feather.read_table(raw/sources[0]['filename'], columns=['bodyId','type','status','somaSide','assignedOlHex1','assignedOlHex2']).to_pylist()
    by_id={x['bodyId']:x for x in annotations if x['status']=='Traced' and x['type'] in TYPES}
    accepted=np.array(sorted(by_id),dtype=np.int64)
    def batches():
        with pa.memory_map(str(raw/sources[1]['filename']),'r') as src:
            reader=ipc.open_file(src)
            for i in range(reader.num_record_batches):
                b=reader.get_batch(i)
                yield tuple(b.column(j).to_numpy() for j in range(3))
    pieces=[]
    for p,q,w in batches():
        a=np.minimum(np.searchsorted(accepted,p),len(accepted)-1)
        b=np.minimum(np.searchsorted(accepted,q),len(accepted)-1)
        mask=(accepted[a]==p)&(accepted[b]==q)&(p!=q)&(w>0)
        if mask.any(): pieces.append(np.stack([p[mask],q[mask],w[mask]],axis=1))
    core=np.concatenate(pieces)
    coords={x['bodyId']:(int(x['assignedOlHex1']),int(x['assignedOlHex2'])) for x in by_id.values()
            if x['somaSide']=='R' and x['assignedOlHex1'] is not None and x['assignedOlHex2'] is not None}
    method={n:'assignedOlHex' for n in coords}
    for source,targets in [('L1',{'Tm3'}),('Mi1',T4),('Tm9',T5)]:
        best={}
        for u,v,w in core:
            u,v,w=int(u),int(v),int(w)
            if by_id[u]['type']==source and by_id[v]['type'] in targets and u in coords:
                candidate=(w,-u)
                if v not in best or candidate>best[v][0]: best[v]=(candidate,coords[u])
        for n,(_,column) in best.items():
            if n not in coords:
                coords[n]=column; method[n]='strongest-'+source+'-input-column-proxy'
    outputs={n for n in coords if by_id[n]['type'] in T4|T5 and distance(coords[n],center)<=radius}
    selected={n for n in coords if by_id[n]['type'] not in T4|T5 and distance(coords[n],center)<=radius+halo}|outputs
    # Soma side is NOT the innervation side for CT1. Select unpositioned
    # supporting cells by actual input to retained T4/T5, across both soma sides.
    for u,v,w in core:
        if int(v) in outputs and by_id[int(u)]['type'] in {'CT1','TmY15'}: selected.add(int(u))
    nodes=sorted(selected); index={n:i for i,n in enumerate(nodes)}
    if len(nodes)>1024: raise ValueError(f'{len(nodes)} cells exceeds the initial 1024-cell engineering cap')
    graph={}
    for u,v,w in core:
        if int(u) in index and int(v) in index:
            key=(index[int(u)],index[int(v)]);graph[key]=graph.get(key,0)+int(w)
    edges=sorted([a,b,w] for (a,b),w in graph.items())
    inputs=[index[n] for n in nodes if by_id[n]['type'] in {'L1','L2','L3'}]
    out=[index[n] for n in sorted(outputs)]
    seen=reachable(len(nodes),edges,inputs)
    if not out or not set(out)<=seen: raise ValueError('Disconnected input-to-output patch')
    shuffled,swaps=shuffled_control(edges,seed=20261022)
    assert signature(edges,len(nodes))==signature(shuffled,len(nodes))
    if not set(out)<=reachable(len(nodes),shuffled,inputs): raise ValueError('Control has unreachable outputs')
    # Full pinned graph boundary counts include fragments/untyped/excluded cells.
    totals=collections.Counter()
    for p,q,w in batches():
        ins=np.isin(p,nodes); outs=np.isin(q,nodes)
        totals['retainedWeight']+=int(w[ins&outs&(p!=q)].sum())
        totals['externalIncomingWeight']+=int(w[~ins&outs].sum())
        totals['externalOutgoingWeight']+=int(w[ins&~outs].sum())
        output_mask=np.isin(q,sorted(outputs))
        totals['outputIncomingRetainedWeight']+=int(w[ins&output_mask&(p!=q)].sum())
        totals['outputIncomingOmittedWeight']+=int(w[~ins&output_mask].sum())
    node_info=[]
    for n in nodes:
        c=coords.get(n)
        node_info.append(dict(bodyId=str(n),type=by_id[n]['type'],somaSide=by_id[n]['somaSide'],
            column=list(c) if c else None,columnMethod=method.get(n,'nonlocal-support-no-column')))
    artifact=dict(version=1,dataset='male-cns:v1.0',selection='right-motion-patch-v1',
        center=list(center),radius=radius,halo=halo,nodes=node_info,inputIndices=inputs,outputIndices=out,
        connectome=edges,shuffled=shuffled,connectomeSHA256=digest([str(n) for n in nodes],edges),
        shuffledSHA256=digest([str(n) for n in nodes],shuffled),swaps=swaps,
        boundary=dict(totals),countsByType=dict(sorted(collections.Counter(by_id[n]['type'] for n in nodes).items())),
        sourceSHA256=[x['sha256'] for x in sources],sourceURLs=[x['url'] for x in sources],
        licenseURL='https://creativecommons.org/licenses/by/4.0/',
        attribution='MaleCNS v1.0: HHMI Janelia FlyEM, University of Cambridge, MRC LMB and Google Research. Derived motion-motif ablation; no endorsement.',
        limitations=['Not a complete visual circuit; omitted inputs and feedback are quantified.',
            'T4/T5 and Tm3 column proxies use strongest named input, not measured neuron positions.',
            'Whole-field CT1 is collapsed to a point LIF unit; compartmental biology is not simulated.',
            'Shuffled control keeps neuron IDs, input/output mapping, directed degrees and outgoing weight multisets, but destroys spatial and cell-type wiring.',
            'No photoreceptor dynamics, neurotransmitter/receptor physiology or inherited sign-language knowledge.'])
    output.parent.mkdir(parents=True,exist_ok=True)
    output.write_text(json.dumps(artifact,separators=(',',':'))+'\n')
    print(json.dumps(dict(neurons=len(nodes),outputs=len(out),inputs=len(inputs),edges=len(edges),boundary=dict(totals),counts=artifact['countsByType']),indent=2))

if __name__=='__main__':
    p=argparse.ArgumentParser();p.add_argument('--raw',type=Path,required=True);p.add_argument('--output',type=Path,required=True)
    args=p.parse_args();build(args.raw,args.output)
