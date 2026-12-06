"""Produce a private, self-contained clip replay from reloaded immutable model predictions."""
import argparse
import base64
import json
import os
from pathlib import Path
import re
import tempfile
import zipfile
from compare import BASE_REV as DATA_REV, read, require, sha as digest

BASELINE = "bilstm-include-v2-seed20261204"
REPO = "spsarolkar/isl-transformer-mlx"
FAMILIES = {
    "transformer-include-v2-seed20261204": "Transformer",
    "streaming-transformer-include-v2-seed20261204": "StreamingTransformer",
}

NAMES={"BiLSTM":"BiLSTM","Transformer":"Transformer","StreamingTransformer":"Streaming Transformer"}
BASELINE_REPO="spsarolkar/isl-bilstm-v2-mlx"
BASELINE_REV="1da2a8cb8ee738625aa68ef278fec02c6d76c620"

def generate(base,out):
    media=read(base/"demo-media/manifest.json")
    pairs=[(BASELINE,"BiLSTM"),*FAMILIES.items()]
    models=[]; cases={}
    for run_id,family in pairs:
        run=base/"runs"/run_id
        reg=read(run/"private-registry-receipt.json");parity=read(run/"private-preview-parity.json")
        expected_repo=BASELINE_REPO if family=="BiLSTM" else REPO
        require(reg["private"] and reg["reload_verified"] and reg["file_hashes_verified"]
                and reg["repo_id"]==parity["repo_id"]==expected_repo and parity["run_id"]==run_id
                and reg["revision"]==parity["revision"] and re.fullmatch("[a-f0-9]{40}",reg["revision"]), "Unverified private model")
        if family=="BiLSTM":require(reg["revision"]==BASELINE_REV,"Reference BiLSTM changed")
        stat=read(run/"test-metrics.json")
        require(stat["count"]==387 and stat["dataset_revision"]==DATA_REV and stat["checkpoint_sha256"]==reg["checkpoint_sha256"],"Model metrics disagree")
        models.append({"family":family,"name":NAMES[family],"repo_id":expected_repo,"revision":reg["revision"],**{k:stat[k] for k in ("top1","top5","macro_f1")}})
        cases[family]={c["video_id"]:c for c in parity["clips"] if c["evaluation_match"]}
    require(len(media)==3 and len({v['video_id'] for v in media})==3,"Unexpected demo selection")
    clips=[]
    for v in media:
        clip_id=v["video_id"];require(v["filename"]==clip_id+".m4v","Invalid media filename")
        mov=base/"demo-media"/v["filename"]
        require(mov.stat().st_size==v["bytes"] and digest(mov)==v["sha256"],"Video checksum mismatch")
        scores={}
        for m in models:
            row=cases[m["family"]][clip_id]
            require(row["reference_label"]==v["word"] and len(row["top5"])==5,"Reference mismatch")
            scores[m["family"]]=row["top5"]
        trace=cases["StreamingTransformer"][clip_id]["trace"]
        clips.append({"video_id":clip_id,"label":v["word"],"scores":scores,"trace":trace,"video":"data:video/mp4;base64,"+base64.b64encode(mov.read_bytes()).decode()})
    payload=json.dumps({"models":models,"clips":clips},ensure_ascii=True,separators=(",",":")).replace("<","\\u003c")
    html=Path(__file__).with_name("comparison.html").read_text().replace("__EVIDENCE__",payload)
    out.mkdir(mode=0o700,parents=True,exist_ok=True)
    with tempfile.TemporaryDirectory(dir=out) as d:
        stage=Path(d)
        (stage/"index.html").write_text(html)
        archive=stage/"private-comparison.zip"
        with zipfile.ZipFile(archive,"w",compression=zipfile.ZIP_DEFLATED) as z:z.write(stage/"index.html","index.html")
        with zipfile.ZipFile(archive) as z:require(z.namelist()==["index.html"] and z.read("index.html")==html.encode(),"Invalid offline archive")
        require(archive.stat().st_size<10*1024*1024,"Preview exceeds Paperclip private attachment size")
        os.replace(stage/"index.html",out/"private-comparison.html");os.replace(archive,out/archive.name)
    return {"html_sha256":digest(out/"private-comparison.html"),"zip_sha256":digest(out/"private-comparison.zip"),"zip_bytes":(out/"private-comparison.zip").stat().st_size,"models":models}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("base", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    os.umask(0o077)
    generate(args.base, args.output)
