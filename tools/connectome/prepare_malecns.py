#!/usr/bin/env python3
"""Derive a bounded MaleCNS graph/control. PyArrow is an offline tooling-only dependency."""
import argparse
import hashlib
import json
import random
from pathlib import Path


def digest(ids, edges):
    text = ','.join(ids) + '\n' + ''.join(','.join(map(str, row)) + '\n' for row in edges)
    return hashlib.sha256(text.encode()).hexdigest()


def shuffled_control(edges, seed=20261021):
    if len(edges) < 2: raise ValueError("At least two edges are required")
    rng = random.Random(seed)
    rows = [list(row) for row in sorted(edges)]
    pairs = {(s, t) for s, t, _ in rows}
    goal = 10 * len(rows)
    done = 0
    for _ in range(max(1000, goal * 100)):
        i, j = rng.sample(range(len(rows)), 2)
        a, b, w = rows[i]
        c, d, v = rows[j]
        if a == c or b == d or a == d or c == b or (a, d) in pairs or (c, b) in pairs:
            continue
        pairs.remove((a, b)); pairs.remove((c, d))
        pairs.add((a, d)); pairs.add((c, b))
        rows[i] = [a, d, w]; rows[j] = [c, b, v]
        done += 1
        if done == goal:
            break
    if done < len(rows):
        raise ValueError('Insufficient successful degree-preserving swaps')
    return sorted(rows), done


def signature(edges, count):
    incoming = [0] * count
    outgoing = [0] * count
    weights = [[] for _ in range(count)]
    for s, t, w in edges:
        incoming[t] += 1; outgoing[s] += 1; weights[s].append(w)
    return incoming, outgoing, [sorted(x) for x in weights]


def build(raw, output, count=512):
    import numpy as np
    import pyarrow as pa
    import pyarrow.feather as feather
    import pyarrow.ipc as ipc
    sources = json.loads((raw / 'sources.json').read_text())
    for source in sources:
        sha = hashlib.sha256()
        with (raw / source['filename']).open('rb') as f:
            for block in iter(lambda: f.read(8 * 1024 * 1024), b''): sha.update(block)
        if sha.hexdigest() != source['sha256']: raise ValueError('Raw source fingerprint mismatch')
    annotations = feather.read_table(raw / sources[0]['filename'], columns=['bodyId', 'status', 'superclass'])
    accepted = np.array(sorted(row['bodyId'] for row in annotations.to_pylist()
        if row['status'] == 'Traced' and row['superclass']), dtype=np.int64)
    strength = np.zeros(len(accepted), dtype=np.int64)
    graphfile = raw / sources[1]['filename']

    def batches():
        with pa.memory_map(str(graphfile), 'r') as source:
            reader = ipc.open_file(source)
            for index in range(reader.num_record_batches):
                batch = reader.get_batch(index)
                yield tuple(batch.column(j).to_numpy() for j in range(3))

    print('Selecting nodes from', len(accepted), 'annotated Traced neurons', flush=True)
    for pre, post, weight in batches():
        a = np.searchsorted(accepted, pre); b = np.searchsorted(accepted, post)
        mask = (a < len(accepted)) & (b < len(accepted)) & (pre != post) & (weight > 0)
        a = np.minimum(a, len(accepted)-1); b = np.minimum(b, len(accepted)-1)
        mask &= (accepted[a] == pre) & (accepted[b] == post)
        np.add.at(strength, a[mask], weight[mask]); np.add.at(strength, b[mask], weight[mask])
    ranked = np.lexsort((accepted, -strength))[:count]
    selected = np.sort(accepted[ranked])
    indices = {int(n): i for i, n in enumerate(selected)}
    collected = {}
    print('Collecting induced graph for', len(selected), 'nodes', flush=True)
    for pre, post, weight in batches():
        mask = np.isin(pre, selected) & np.isin(post, selected) & (pre != post) & (weight > 0)
        for s, t, w in zip(pre[mask], post[mask], weight[mask]):
            pair = (indices[int(s)], indices[int(t)])
            collected[pair] = collected.get(pair, 0) + int(w)
    original = sorted([s, t, w] for (s, t), w in collected.items())
    control, swaps = shuffled_control(original)
    assert signature(original, count) == signature(control, count)
    original_pairs = {(s, t) for s, t, _ in original}
    overlap = sum((s, t) in original_pairs for s, t, _ in control)
    assert overlap < len(original)
    ids = [str(n) for n in selected]
    artifact = dict(version=1, dataset='male-cns:v1.0', neuronIds=ids, connectome=original,
        shuffled=control, connectomeSHA256=digest(ids, original), shuffledSHA256=digest(ids, control),
        seed=20261021, swaps=swaps, edgeOverlap=overlap,
        sourceURLs=[x['url'] for x in sources], sourceSHA256=[x['sha256'] for x in sources],
        licenseURL='https://creativecommons.org/licenses/by/4.0/',
        attribution='MaleCNS v1.0: HHMI Janelia FlyEM, University of Cambridge, MRC LMB and Google Research. CC BY 4.0. Derived subset and shuffled control; no endorsement.',
        selection='status=Traced and superclass present; highest total incoming+outgoing synapse count among accepted neurons; ties by numeric bodyId; induced directed subgraph; no self-loops; duplicate pairs summed. No INCLUDE labels used.')
    output.parent.mkdir(parents=True, exist_ok=True)
    output.write_text(json.dumps(artifact, separators=(',', ':'), sort_keys=True)+'\n')
    report = {key: artifact[key] for key in ['dataset','connectomeSHA256','shuffledSHA256','swaps','edgeOverlap']}
    report.update(nodes=len(ids), edges=len(original), acceptedNeurons=len(accepted), artifactBytes=output.stat().st_size, sources=sources)
    return report


def download(raw):
    import urllib.request
    pinned = [
        ('body-annotations-male-cns-v1.0-minconf-0.5.feather', '1780494878811468', 14483314, '2177e246113e4cfbf1e7772ec37c6da1955ff22e8063d0b1f833101f99a9a3b2'),
        ('connectome-weights-male-cns-v1.0-minconf-0.5.feather', '1780494887545976', 1051241946, 'e35da783d1c686b2b58b3b87cd6a403ae43bfcfba8bff28e08ef752c1a56afc1')]
    raw.mkdir(parents=True, exist_ok=True)
    sources = []
    for name, generation, size, expected in pinned:
        url = 'https://storage.googleapis.com/flyem-male-cns/v1.0/connectome-data/flat-connectome/' + name + '?generation=' + generation
        path = raw / name
        if not path.exists() or path.stat().st_size != size:
            temp = path.with_suffix('.partial')
            with urllib.request.urlopen(url, timeout=60) as response, temp.open('wb') as out:
                for data in iter(lambda: response.read(8 * 1024 * 1024), b''): out.write(data)
            temp.replace(path)
        sha = hashlib.sha256()
        with path.open('rb') as f:
            for data in iter(lambda: f.read(8 * 1024 * 1024), b''): sha.update(data)
        if path.stat().st_size != size or sha.hexdigest() != expected: raise ValueError('Pinned source checksum/size mismatch')
        sources.append(dict(url=url, filename=name, bytes=size, sha256=expected, generation=generation))
    (raw / 'sources.json').write_text(json.dumps(sources, indent=2))


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--raw', type=Path, required=True)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--download', action='store_true')
    args = parser.parse_args()
    if args.download: download(args.raw)
    print(json.dumps(build(args.raw, args.output), indent=2), flush=True)
