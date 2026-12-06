"""Build an offline demo from three checksum-verified videos and published model predictions."""
import argparse
import base64
import hashlib
import json
import math
import os
import re
import tempfile
import zipfile
from pathlib import Path

CLIP_IDS = (
    "00427dcf610b8e4ba78fd14d3b05d120900e49da70f6174291a026d4c7bc1221",
    "012d05494ffb21b6ac49838304da6472fa1203f2885dd5958899136fc900565f",
    "02c6c835fad5f0e4f8191688f23d7ab4301955bf44237a047a74f54bad463315",
)
TEMPLATE = """<!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; media-src data:; script-src 'unsafe-inline'; style-src 'unsafe-inline'">
<title>Indian Sign Language · saved-clip model demo</title>
<style>
*{box-sizing:border-box}body{margin:0;background:#f3f2ec;color:#192821;font:16px/1.45 'Atkinson Hyperlegible Next',system-ui,sans-serif}
main{max-width:59rem;margin:0 auto;padding:clamp(1rem,4vw,3rem)}h1{font:500 clamp(1.9rem,5vw,3.5rem)/1.05 'Iowan Old Style',Georgia,serif;margin:.3rem 0 .65rem}p{margin:.3rem 0 1.1rem}
label{display:block;font-weight:650;margin-bottom:.35rem}select{font:inherit;color:inherit;background:white;border:1px solid #62756c;border-radius:.4rem;padding:.5rem .8rem;min-width:10rem}
article{display:grid;grid-template-columns:minmax(0,1.55fr) minmax(0,1fr);gap:1.5rem;margin:1.25rem 0}video{width:100%;aspect-ratio:4/3;object-fit:contain;background:#101b18;border-radius:.5rem}
dl,ol{margin:.1rem 0 1rem}dt{font-size:.85rem}dd{margin:0 0 .6rem;font-size:1.4rem;font-weight:600}details{margin:.6rem 0}li{margin-left:.1rem;padding:.1rem 0}footer{font-size:.82rem;color:#405248;word-break:break-word}@media(max-width:650px){article{grid-template-columns:1fr;gap:.7rem}}
</style><main><h1>Indian Sign Language recognition</h1><p>Try three saved clips from the held-out INCLUDE test set.</p>
<label for="choice">Choose a clip</label><select id="choice"></select><article><video id="clip" controls playsinline preload="metadata" aria-label="Selected sign language video"></video>
<section aria-live="polite"><dl><dt>Model prediction</dt><dd id="pred"></dd><dt>Correct label</dt><dd id="ref"></dd></dl>
<details><summary>Five most likely signs</summary><ol id="top"></ol></details></section></article>
<footer><span id="source"></span><br>Predictions were generated from Apple Vision keypoints using this saved model version.</footer></main>
<script type="application/json" id="record">__MODEL_RECORD__</script>
<script>
const record=JSON.parse(document.getElementById('record').textContent);
const el=id=>document.getElementById(id);
const selector=el('choice');
for(const [index,clip] of record.clips.entries()){const opt=document.createElement('option');opt.value=String(index);opt.textContent='Clip '+(index+1);selector.append(opt)}
function show(){const item=record.clips[Number(selector.value)];el('clip').src=item.video;
el('pred').textContent=item.top5[0].label;el('ref').textContent=item.reference_label;
const list=el('top');list.replaceChildren();for(const guess of item.top5){const row=document.createElement('li');row.textContent=guess.label+' · '+(guess.probability*100).toFixed(1)+'%';list.append(row)}}
el('source').textContent='Private model '+record.repo_id+' · '+record.revision;
selector.addEventListener('change',show);show();
</script></html>"""


def build_preview(run_dir, media_dir):
    parity = json.loads((run_dir / "private-preview-parity.json").read_bytes())
    repo, rev = parity["repo_id"], parity["revision"]
    if repo != "spsarolkar/isl-bilstm-v2-mlx" or not re.fullmatch(r"[0-9a-f]{40}", rev):
        raise ValueError("Expected the immutable revision of the private BiLSTM model")
    if parity["run_id"] != run_dir.name:
        raise ValueError("Prediction receipt belongs to another run")
    media_rows = json.loads((media_dir / "manifest.json").read_bytes())
    rows = {row["video_id"]: row for row in parity["clips"]}
    media = {row["video_id"]: row for row in media_rows}
    if len(rows) != len(parity["clips"]) or len(media) != len(media_rows) or set(media) != set(CLIP_IDS):
        raise ValueError("Unexpected or repeated demo clip in receipt or media")
    published = {"repo_id": repo, "revision": rev, "run_id": parity["run_id"], "clips": []}
    for clip_id in CLIP_IDS:
        row, video = rows[clip_id], media[clip_id]
        if row["evaluation_match"] is not True or row["reference_label"] != video["word"]:
            raise ValueError(f"Reloaded inference or reference label mismatch for {clip_id}")
        guesses = row["top5"]
        values = [guess["probability"] for guess in guesses]
        labels = [guess["label"] for guess in guesses]
        if (len(guesses) != 5 or len(set(labels)) != 5 or not all(isinstance(s, str) and s for s in labels)
                or not all(isinstance(p, (int, float)) and math.isfinite(p) and 0 <= p <= 1 for p in values)
                or values != sorted(values, reverse=True) or sum(values) > 1.00001):
            raise ValueError(f"Invalid top-five predictions for {clip_id}")
        if video["filename"] != clip_id + ".m4v":
            raise ValueError("Unexpected preview media name")
        data = (media_dir / video["filename"]).read_bytes()
        if len(data) != video["bytes"] or hashlib.sha256(data).hexdigest() != video["sha256"]:
            raise ValueError("Preview video did not match the staged manifest")
        published["clips"].append({"video_id": clip_id, "reference_label": row["reference_label"],
            "top5": guesses, "video": "data:video/mp4;base64," + base64.b64encode(data).decode("ascii")})
    record = json.dumps(published, ensure_ascii=True, separators=(",", ":")).replace("<", "\\u003c")
    html = TEMPLATE.replace("__MODEL_RECORD__", record).encode("utf-8")
    with tempfile.TemporaryDirectory(dir=run_dir) as tmp:
        working = Path(tmp)
        (working / "index.html").write_bytes(html)
        offline = working / "private-demo.zip"
        with zipfile.ZipFile(offline, "w", compression=zipfile.ZIP_DEFLATED) as archive:
            archive.write(working / "index.html", "index.html")
        with zipfile.ZipFile(offline) as archive:
            assert archive.namelist() == ["index.html"] and archive.read("index.html") == html
        digest = hashlib.sha256(offline.read_bytes()).hexdigest()
        os.replace(working / "index.html", run_dir / "private-demo.html")
        os.replace(offline, run_dir / offline.name)
    print(f"Private demo ready at {run_dir / 'private-demo.zip'} (SHA-256 {digest})")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--run-dir", type=Path, required=True)
    parser.add_argument("--media-dir", type=Path, required=True)
    args = parser.parse_args()
    build_preview(args.run_dir, args.media_dir)
