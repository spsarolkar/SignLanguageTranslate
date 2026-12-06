"""Label-independent downstream visual-projection/central extension of the v1 patch."""
import argparse
import collections
import hashlib
import json
from pathlib import Path
from prepare_atlas import pinned_sources,write_json
from prepare_visual_patch import reachable
from prepare_malecns import digest,signature,shuffled_control


def select_extension(base, annotations, edges, cap):
    protected={int(n['bodyId']) for n in base['nodes']}
    inputs=[int(base['nodes'][i]['bodyId']) for i in base['inputIndices']]
    outputs={int(base['nodes'][i]['bodyId']) for i in base['outputIndices']}
    extra=cap-len(protected)
    if extra<2: raise ValueError('No room for a projection-to-central path')
    def eligible(n,superclass):
        row=annotations.get(n,{})
        return n not in protected and row.get('status')=='Traced' and row.get('superclass')==superclass
    projection_weight=collections.Counter()
    for a,b,w in edges:
        if a in outputs and eligible(b,'visual_projection'): projection_weight[b]+=w
    ranked=sorted(projection_weight,key=lambda n:(-projection_weight[n],n))
    selected_p=set(ranked[:max(1,extra//2)])
    def central_scores(projections):
        scores=collections.Counter()
        for a,b,w in edges:
            if a in projections and eligible(b,'cb_intrinsic'): scores[b]+=w
        return scores
    scores=central_scores(selected_p)
    if not scores:
        all_scores=central_scores(set(ranked))
        if not all_scores: raise ValueError('No connected central readout')
        central=min(all_scores,key=lambda n:(-all_scores[n],n))
        parents=[(w,a) for a,b,w in edges if b==central and a in projection_weight]
        parent=min(parents,key=lambda p:(-p[0],p[1]))[1]
        selected_p={parent};scores=central_scores(selected_p)
    central_order=sorted(scores,key=lambda n:(-scores[n],n))
    selected_c=set(central_order[:min(extra-len(selected_p),len(central_order))])
    # Fill with connected projection recipients, then central cells supported by
    # retained projections. Protected core is never traded for graph size.
    for n in ranked:
        if len(selected_p)+len(selected_c)>=extra: break
        selected_p.add(n)
    scores=central_scores(selected_p)
    for n in sorted(scores,key=lambda n:(-scores[n],n)):
        if len(selected_p)+len(selected_c)>=extra: break
        selected_c.add(n)
    if not selected_c: raise ValueError('No retained central readout')
    readout=sorted(selected_c,key=lambda n:(-scores[n],n))[:50]
    return dict(ids=sorted(protected|selected_p|selected_c),inputs=inputs,outputs=readout,
                projectionIDs=sorted(selected_p),centralIDs=sorted(selected_c),nodeCap=cap)


def build(raw,base_path,output_dir):
    import numpy as np
    import pyarrow as pa
    import pyarrow.ipc as ipc
    import pyarrow.feather as feather
    sources=pinned_sources(raw);base=json.loads(base_path.read_text())
    annotations={int(r['bodyId']):r for r in feather.read_table(raw/sources[0]['filename']).to_pylist()}
    def batches():
        with pa.memory_map(str(raw/sources[1]['filename']),'r') as source:
            reader=ipc.open_file(source)
            for i in range(reader.num_record_batches):
                b=reader.get_batch(i);yield tuple(b.column(j).to_numpy() for j in range(3))
    core_outputs=[int(base['nodes'][i]['bodyId']) for i in base['outputIndices']]
    projections=np.array(sorted(n for n,r in annotations.items() if r.get('status')=='Traced' and r.get('superclass')=='visual_projection'),dtype=np.int64)
    central=np.array(sorted(n for n,r in annotations.items() if r.get('status')=='Traced' and r.get('superclass')=='cb_intrinsic'),dtype=np.int64)
    forward=[]
    for a,b,w in batches():
        mask=np.isin(a,core_outputs)&np.isin(b,projections)&(w>0)&(a!=b)
        forward.extend((int(x),int(y),int(z)) for x,y,z in zip(a[mask],b[mask],w[mask]))
    projected=sorted({b for a,b,w in forward})
    print('Projection recipients',len(projected),flush=True)
    for a,b,w in batches():
        mask=np.isin(a,projected)&np.isin(b,central)&(w>0)&(a!=b)
        forward.extend((int(x),int(y),int(z)) for x,y,z in zip(a[mask],b[mask],w[mask]))
    selections=[select_extension(base,annotations,forward,cap) for cap in [640,768,896,1024]]
    graph_edges=[collections.Counter() for _ in selections];boundaries=[collections.Counter() for _ in selections]
    union=sorted(set().union(*(set(s['ids']) for s in selections)))
    for a,b,w in batches():
        # Only this bounded union is retained as edge objects. Full boundary is
        # counted vectorially against every source pair, including fragments.
        mask=np.isin(a,union)&np.isin(b,union)&(a!=b)&(w>0)
        selected_rows=list(zip(a[mask],b[mask],w[mask]))
        for i,s in enumerate(selections):
            ids=set(s['ids']);inside_a=np.isin(a,s['ids']);inside_b=np.isin(b,s['ids'])
            boundaries[i]['retainedWeight']+=int(w[inside_a&inside_b&(a!=b)].sum())
            boundaries[i]['externalIncomingWeight']+=int(w[~inside_a&inside_b].sum())
            boundaries[i]['externalOutgoingWeight']+=int(w[inside_a&~inside_b].sum())
            output=np.isin(b,s['outputs'])
            boundaries[i]['outputIncomingRetainedWeight']+=int(w[inside_a&output&(a!=b)].sum())
            boundaries[i]['outputIncomingOmittedWeight']+=int(w[~inside_a&output].sum())
            for x,y,z in selected_rows:
                if int(x) in ids and int(y) in ids: graph_edges[i][(int(x),int(y))]+=int(z)
    core={int(n['bodyId']):n for n in base['nodes']}
    for s,weights,boundary in zip(selections,graph_edges,boundaries):
        index={n:i for i,n in enumerate(s['ids'])};nodes=[]
        for n in s['ids']:
            if n in core: nodes.append(core[n])
            else:
                r=annotations[n];nodes.append(dict(bodyId=str(n),type=r.get('type') or 'untyped',somaSide=r.get('somaSide'),column=None,columnMethod='downstream-connectivity-no-column',superclass=r['superclass']))
        edges=sorted([index[a],index[b],w] for (a,b),w in weights.items());inputs=[index[n] for n in s['inputs']];outputs=[index[n] for n in s['outputs']]
        assert set(outputs)<=reachable(len(nodes),edges,inputs)
        for attempt in range(16):
            control,swaps=shuffled_control(edges,seed=20261026+attempt)
            if set(outputs)<=reachable(len(nodes),control,inputs): break
        else: raise ValueError('No reachable matched shuffled control')
        assert signature(edges,len(nodes))==signature(control,len(nodes))
        obj=dict(version=2,dataset='male-cns:v1.0',selection='visual-central-extension-v2',nodes=nodes,center=base['center'],radius=base['radius'],halo=base['halo'],
            inputIndices=inputs,outputIndices=outputs,connectome=edges,shuffled=control,
            connectomeSHA256=digest([str(n) for n in s['ids']],edges),shuffledSHA256=digest([str(n) for n in s['ids']],control),
            swaps=swaps,shuffleSeed=20261026+attempt,boundary=dict(boundary),sourceSHA256=[r['sha256'] for r in sources],sourceURLs=[r['url'] for r in sources],
            baseArtifactSHA256=hashlib.sha256(base_path.read_bytes()).hexdigest(),selectionAudit=s,
            attribution=base['attribution'],limitations=base['limitations']+['Central readout cells receive retained visual-projection input; not a certified complete visual pathway.','Downstream extension preserves v1 input sampling; a fresh architecture experiment, not v1 checkpoint continuation.'])
        dest=output_dir/f'malecns-visual-central-{s["nodeCap"]}.json';write_json(dest,obj)
        print('Candidate',len(nodes),'readouts',len(outputs),'pairs',len(edges),'sha',hashlib.sha256(dest.read_bytes()).hexdigest(),flush=True)

if __name__=='__main__':
    p=argparse.ArgumentParser();p.add_argument('--raw',type=Path,required=True);p.add_argument('--base',type=Path,required=True);p.add_argument('--output',type=Path,required=True)
    a=p.parse_args();build(a.raw,a.base,a.output)
