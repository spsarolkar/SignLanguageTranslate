"""Pinned MaleCNS atlas. Geometry is in micrometres; absent soma stays absent."""
import argparse
import concurrent.futures
import hashlib
import json
import math
import urllib.request
from pathlib import Path

SWC_ORIGIN='https://storage.googleapis.com/flyem-male-cns/v1.0/segmentation/skeletons-malecns/skeletons-swc/'
ATTRIBUTION='MaleCNS v1.0: HHMI Janelia FlyEM, University of Cambridge, MRC LMB and Google Research. CC BY 4.0. Derived simplified geometry; no endorsement.'

def parse_swc(text, max_vertices=250000):
    nodes={}
    for line in text.splitlines():
        if not line.strip() or line.lstrip().startswith('#'): continue
        parts=line.split()
        if len(parts)!=7: raise ValueError('SWC row must have seven columns')
        key,kind=int(parts[0]),int(parts[1]);xyz=[float(x)*0.008 for x in parts[2:5]]
        radius=float(parts[5]);parent=int(parts[6])
        if key<=0 or key in nodes or not all(math.isfinite(x) and abs(x)<10000 for x in xyz) or not math.isfinite(radius) or radius<0:
            raise ValueError('Invalid SWC vertex')
        nodes[key]=[key,*xyz,parent]
        if len(nodes)>max_vertices: raise ValueError('SWC vertex limit exceeded')
    if not nodes: raise ValueError('Empty SWC')
    complete=set()
    for key in nodes:
        chain=set();current=key
        while current!=-1 and current not in complete:
            if current not in nodes or current in chain: raise ValueError('Unknown parent or cycle')
            chain.add(current);current=nodes[current][-1]
        complete.update(chain)
    return [nodes[n] for n in sorted(nodes)]

def simplify(nodes, limit):
    if limit<=0: return []
    by_id={n[0]:n for n in nodes};children={n[0]:[] for n in nodes}
    for n in nodes:
        if n[-1]!=-1: children[n[-1]].append(n[0])
    # Collapse only continuous unbranched chains. Sampling skips whole branches,
    # never invents a connection across different neurites.
    segments=[]
    for node in nodes:
        if node[-1]==-1 or len(children[node[0]])!=1:
            for child in children[node[0]]:
                target=child
                while len(children[target])==1: target=children[target][0]
                segments.append(node[1:4]+by_id[target][1:4])
    if len(segments)>limit: segments=[segments[i*len(segments)//limit] for i in range(limit)]
    return [[round(v,4) for v in row] for row in segments]

def catalogue_rows(annotations):
    rows=[]
    for row in sorted(annotations,key=lambda r:int(r['bodyId'])):
        soma=row.get('somaLocation')
        xyz=[round(float(v)*0.008,4) for v in soma] if soma is not None and len(soma)==3 else None
        rows.append([str(row['bodyId']),row.get('type') or '',row.get('status') or '',row.get('superclass') or '',row.get('class') or '',row.get('somaSide') or '',xyz])
    return rows

def pinned_sources(raw):
    sources=json.loads((raw/'sources.json').read_text())
    for source in sources:
        h=hashlib.sha256()
        with (raw/source['filename']).open('rb') as stream:
            for block in iter(lambda:stream.read(8*1024*1024),b''): h.update(block)
        if h.hexdigest()!=source['sha256']: raise ValueError('Pinned source hash mismatch')
    return sources

def write_json(path,obj):
    path.parent.mkdir(parents=True,exist_ok=True)
    path.write_text(json.dumps(obj,separators=(',',':'),ensure_ascii=True,allow_nan=False)+'\n')

def build_catalogue(raw,output):
    import pyarrow.feather as feather
    sources=pinned_sources(raw)
    rows=catalogue_rows(feather.read_table(raw/sources[0]['filename']).to_pylist())
    obj=dict(version=1,dataset='male-cns:v1.0',units='um',sourceScale=0.008,
             axes='MaleCNS EM XYZ; non-mirrored',sources=sources,attribution=ATTRIBUTION,rows=rows)
    write_json(output,obj)
    return obj

def model_geometry(graph_path,catalogue,cache,output):
    graph=json.loads(graph_path.read_text());cache.mkdir(parents=True,exist_ok=True)
    def fetch(node):
        body=node['bodyId'];url=SWC_ORIGIN+body+'.swc';path=cache/(body+'.swc')
        try:
            if not path.exists():
                with urllib.request.urlopen(url,timeout=40) as response:
                    data=response.read(16*1024*1024+1)
                if len(data)>16*1024*1024: raise ValueError('Oversized SWC')
                parse_swc(data.decode('utf8'));path.write_bytes(data)
            data=path.read_bytes();nodes=parse_swc(data.decode('utf8'))
            return dict(bodyId=body,sourceURL=url,sha256=hashlib.sha256(data).hexdigest(),sourceVertices=len(nodes),segments=simplify(nodes,192))
        except Exception as error: return dict(bodyId=body,error=str(error))
    with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool: rows=list(pool.map(fetch,graph['nodes']))
    # Independently compare measured somata and raw SWC extents for soma-bearing
    # cells: both must share the stated non-mirrored 8nm EM frame, not a template.
    somas={row[0]:row[-1] for row in catalogue['rows'] if row[-1] is not None}
    distances=[]
    for row in rows:
        soma=somas.get(row['bodyId'])
        if soma and row.get('segments'):
            distances.append(min(math.dist(soma,line[i:i+3]) for line in row['segments'] for i in (0,3)))
    if not distances or sorted(distances)[len(distances)//2]>30: raise ValueError('Soma/SWC registration check failed')
    obj=dict(version=1,dataset='male-cns:v1.0',units='um',sourceScale=0.008,graphSHA256=hashlib.sha256(graph_path.read_bytes()).hexdigest(),
        simplification='Unbranched chains collapsed, deterministic branch subsampling to 192 segments/cell; not full morphology',
        attribution=ATTRIBUTION,registrationMedianNearestAnchorUm=sorted(distances)[len(distances)//2],rows=rows)
    write_json(output,obj);return obj

def adjacency_buckets(edges, bucket_count=4096):
    buckets={}
    for a,b,w in edges:
        for cell,partner,direction in [(int(a),int(b),'out'),(int(b),int(a),'in')]:
            buckets.setdefault(cell%bucket_count,{}).setdefault(str(cell),[]).append([str(partner),int(w),direction])
    return buckets

def build_adjacency_pack(raw, output, work, bucket_count=4096):
    if work.exists() and any(work.iterdir()): raise ValueError("Use a fresh work directory; appending would duplicate source rows")
    if output.exists() and any(output.iterdir()): raise ValueError("Use a fresh output directory")
    import collections
    import pyarrow as pa
    import pyarrow.ipc as ipc
    sources=pinned_sources(raw);work.mkdir(parents=True,exist_ok=True);output.mkdir(parents=True,exist_ok=True)
    import numpy as np
    total=0
    with pa.memory_map(str(raw/sources[1]['filename']),'r') as source:
        reader=ipc.open_file(source);pieces=[];pending=0
        def flush(pieces):
            block=np.concatenate(pieces)
            for direction, columns in [('out',(0,1,2)),('in',(1,0,2))]:
                values=block[:,columns];buckets=values[:,0]%bucket_count
                order=np.argsort(buckets,kind='stable');values=values[order];buckets=buckets[order]
                cuts=np.flatnonzero(np.diff(buckets))+1
                for rows in np.split(values,cuts):
                    bucket=int(rows[0,0])%bucket_count
                    with (work/f'{bucket}.tsv').open('a') as target:
                        target.write(''.join(f'{a}\t{b}\t{w}\t{direction}\n' for a,b,w in rows))
        for index in range(reader.num_record_batches):
            batch=reader.get_batch(index)
            arrays=[batch.column(i).to_numpy() for i in range(3)]
            pieces.append(np.column_stack(arrays));pending+=len(arrays[0]);total+=len(arrays[0])
            if pending>=2_000_000:
                flush(pieces);pieces=[];pending=0;print('Adjacency rows',total,flush=True)
        if pieces: flush(pieces)
    files=[]
    for bucket in range(bucket_count):
        path=work/f'{bucket}.tsv';rows={}
        if path.exists():
            with path.open() as stream:
                for line in stream:
                    cell,partner,weight,direction=line.rstrip().split('\t')
                    rows.setdefault(cell,[]).append([partner,int(weight),direction])
        dest=output/f'{bucket}.json';write_json(dest,rows);data=dest.read_bytes()
        if len(data)>4*1024*1024: raise ValueError('Adjacency chunk exceeds reader budget')
        files.append(dict(name=dest.name,bytes=len(data),sha256=hashlib.sha256(data).hexdigest()))
    write_json(output/'manifest.json',dict(version=1,dataset='male-cns:v1.0',bucketCount=bucket_count,
        sourceSHA256=[x['sha256'] for x in sources],files=files,edgeRows=total,attribution=ATTRIBUTION))
    print('Adjacency pack bytes',sum(x['bytes'] for x in files),'rows',total,flush=True)

if __name__=='__main__':
    p=argparse.ArgumentParser();p.add_argument('--raw',type=Path,required=True);p.add_argument('--catalogue',type=Path,required=True)
    p.add_argument('--graph',type=Path);p.add_argument('--cache',type=Path);p.add_argument('--geometry',type=Path)
    a=p.parse_args();cat=build_catalogue(a.raw,a.catalogue)
    print('Catalogue',len(cat['rows']),a.catalogue.stat().st_size,flush=True)
    if a.graph:
        result=model_geometry(a.graph,cat,a.cache,a.geometry)
        print('Geometry',len(result['rows']),'available',sum('segments' in row for row in result['rows']),a.geometry.stat().st_size,flush=True)
