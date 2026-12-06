"""Independently rebuild the frozen BiLSTM including all class logits on each corrected test clip."""
import argparse
import csv
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import platform
import shutil

import numpy as np
import torch
from safetensors.numpy import load_file as load_numpy
from safetensors.torch import load_file as load_torch

# Absolute logit bound fixed before the replay. Relative tolerance is zero.
ABSOLUTE_TOLERANCE = 0.0002


def sha(file):
    return hashlib.sha256(file.read_bytes()).hexdigest()


def digest_array(array, dtype):
    return hashlib.sha256(np.ascontiguousarray(array, dtype=dtype).tobytes()).hexdigest()


def read(path):
    return json.loads(path.read_text())


def sigmoid(x):
    return np.exp(-np.logaddexp(0, -x))


def recurrent_states(x, w, suffix):
    def param(name):
        return w["recurrent." + name + "_l0" + suffix]
    hidden = param("weight_hh").shape[1]
    h = np.zeros(hidden)
    cell = np.zeros(hidden)
    states = np.empty((len(x), hidden))
    x_gates = x @ param("weight_ih").T + param("bias_ih")
    hh_transpose = param("weight_hh").T
    bias = param("bias_hh")
    steps = range(len(x)) if not suffix else range(len(x)-1, -1, -1)
    for t in steps:
        i, f, g, o = np.split(x_gates[t] + h @ hh_transpose + bias, 4)
        cell = sigmoid(f)*cell + sigmoid(i)*np.tanh(g)
        h = sigmoid(o)*np.tanh(cell)
        states[t] = h
    return states


def independent(x, w, eps):
    # Float64, NumPy BLAS, explicit affine, population LayerNorm, ReLU, two recurrences, average and final affine.
    projected = x.astype(np.float64) @ w["input.0.weight"].T + w["input.0.bias"]
    centered = projected - projected.mean(axis=1, keepdims=True)
    normalized = centered / np.sqrt((centered**2).mean(axis=1, keepdims=True) + eps)
    signal = np.maximum(normalized*w["input.1.weight"] + w["input.1.bias"], 0.0)
    forward = recurrent_states(signal, w, "")
    backward = recurrent_states(signal, w, "_reverse")
    states = np.concatenate((forward, backward), axis=1)
    logits = states.mean(axis=0) @ w["head.1.weight"].T + w["head.1.bias"]
    return states, logits


def verify(root,out):
    os.umask(0o077)
    out.mkdir(mode=0o700,parents=True,exist_ok=True)
    trained = read(root/"comparison/comparison.json")
    ref = next(r for r in trained["models"] if r["family"]=="BiLSTM")
    runs = root/"runs"/ref["run_id"]
    bundle = runs/"best.safetensors"
    data = root/"tensors"
    meta = read(data/"dataset.json")
    assert sha(bundle)==ref["checkpoint_sha256"] and sha(runs/"classifier.py")==meta["preprocessing_source_sha256"]
    assert meta["revision"]==trained["dataset_revision"] and meta["split_sha256"]==trained["split_manifest_sha256"]
    for f in ["test-x.npy","test-y.npy","test-ids.json"]:
        assert sha(data/f)==meta["tensor_hashes"][f]
    labels = read(data/"labels.json")
    assert labels==read(runs/"labels.json")
    ids=read(data/"test-ids.json")
    with (root/"private-audits/2026-12-05-full-split-replay/all-clips-top1.csv").open() as f:
        prior={r["clip_id"]:r for r in csv.DictReader(f) if r["split"]=="test"}
    assert len(ids)==len(set(ids))==len(prior)==387 and set(ids)==set(prior) and len(labels)==262
    native_spec=importlib.util.spec_from_file_location("pinned_bilstm_classifier",runs/"classifier.py")
    native=importlib.util.module_from_spec(native_spec)
    native_spec.loader.exec_module(native)
    config=read(runs/"config.json")
    model=native.Classifier(config).eval()
    model.load_state_dict(load_torch(str(bundle)),strict=True)
    torch.set_num_threads(1)
    w={key:v.astype(np.float64) for key,v in load_numpy(str(bundle)).items()}
    x=np.load(data/"test-x.npy")
    y=np.load(data/"test-y.npy")
    assert x.shape==(387,60,180) and y.shape==(387,)
    rows=[];squares=[]
    with torch.inference_mode():
        for clip,arr,target in zip(ids,x,y,strict=True):
            assert labels[int(target)]==prior[clip]["correct_sign"]
            native_input=torch.from_numpy(arr[None])
            native_logits=model(native_input)[0].numpy()
            native_states=model.recurrent(model.input(native_input))[0][0].numpy()
            states,logits=independent(arr,w,model.input[1].eps)
            assert len(native_logits)==len(logits)==262 and np.isfinite(logits).all() and np.isfinite(native_logits).all()
            err=np.abs(logits-native_logits)
            hid=np.abs(states-native_states)
            top1_native=int(native_logits.argmax())
            top1_replay=int(logits.argmax())
            assert labels[top1_native]==prior[clip]["BiLSTM"]
            squares.append(float(np.square(err).sum()))
            rows.append(dict(video_id=clip,reference=labels[int(target)],logits_compared=len(err),
                             out_of_tolerance=int((err>ABSOLUTE_TOLERANCE).sum()),native_top1=labels[top1_native],
                             reconstructed_top1=labels[top1_replay],native_top5_order_matches=int(np.array_equal(np.argsort(-native_logits)[:5],np.argsort(-logits)[:5])),
                             max_abs_logit_error=float(err.max()),worst_class=labels[int(err.argmax())],
                             mean_abs_logit_error=float(err.mean()),max_abs_forward_state_error=float(hid[:,:64].max()),
                             max_abs_backward_state_error=float(hid[:,64:].max()),
                             native_logits_sha256_le_float32=digest_array(native_logits,"<f4"),independent_logits_sha256_le_float64=digest_array(logits,"<f8")))
    assert all(x["out_of_tolerance"]==0 and x["native_top1"]==x["reconstructed_top1"] for x in rows)
    with (out/"per-clip.csv").open("w",newline="") as f:
        writer=csv.DictWriter(f,fieldnames=list(rows[0]));writer.writeheader();writer.writerows(rows)
    worst=max(rows,key=lambda r:r["max_abs_logit_error"])
    total=sum(r["logits_compared"] for r in rows)
    summary=dict(status="passed", reference="Frozen PyTorch float32 native classifier, single CPU thread, evaluation mode.",
                 reconstruction="Independent float64 NumPy implementation, including the projection, layer normalization, two recurrent directions, mean readout and final projection. Only checkpoint parameters, source input, label order and documented LayerNorm epsilon are shared.",
                 dataset_revision=meta["revision"],split_manifest_sha256=meta["split_sha256"],run_id=ref["run_id"],
                 model_revision=ref["model_revision"],checkpoint_sha256=sha(bundle),native_classifier_sha256=sha(runs/"classifier.py"),
                 label_order_sha256=sha(data/"labels.json"),test_input_hashes={p:meta["tensor_hashes"][p] for p in ["test-x.npy","test-y.npy","test-ids.json"]},
                 clips=len(rows),classes=len(labels),class_logits_compared=total,single_direction_hidden_coordinates_compared=len(rows)*60*64,
                 absolute_logit_tolerance=ABSOLUTE_TOLERANCE,relative_logit_tolerance=0.0,
                 class_logits_exceeding_tolerance=sum(r["out_of_tolerance"] for r in rows),
                 maximum_abs_logit_error=worst["max_abs_logit_error"],worst_error_video_id=worst["video_id"],worst_error_class=worst["worst_class"],
                 mean_abs_logit_error=float(np.mean([r["mean_abs_logit_error"] for r in rows])), rms_logit_error=float(np.sqrt(sum(squares)/total)),
                 maximum_abs_forward_hidden_state_error=max(r["max_abs_forward_state_error"] for r in rows),
                 maximum_abs_backward_hidden_state_error=max(r["max_abs_backward_state_error"] for r in rows),
                 matching_top1_clips=sum(r["native_top1"]==r["reconstructed_top1"] for r in rows), matching_ordered_top5_clips=sum(r["native_top5_order_matches"] for r in rows),
                 correct_test_predictions=sum(r["native_top1"]==r["reference"] for r in rows),
                 runtime={"python":platform.python_version(),"numpy":np.__version__,"torch":torch.__version__,"machine":platform.machine()},
                 scope="Tests the saved CPU checkpoint and supplied preprocessed test tensors. This is numerical fidelity evidence; linguistic correctness, other checkpoints and device runtime are separate.")
    (out/"summary.json").write_text(json.dumps(summary,indent=2)+"\n")
    if Path(__file__).resolve() != (out/"bilstm_parity.py").resolve():
        shutil.copyfile(__file__,out/"bilstm_parity.py")
    print(json.dumps({k:summary[k] for k in ["clips","class_logits_compared","maximum_abs_logit_error","class_logits_exceeding_tolerance","matching_top1_clips","matching_ordered_top5_clips","maximum_abs_forward_hidden_state_error","maximum_abs_backward_hidden_state_error"]}),flush=True)


if __name__=="__main__":
    cli=argparse.ArgumentParser()
    cli.add_argument("data_root",type=Path)
    cli.add_argument("output",type=Path)
    args=cli.parse_args()
    verify(args.data_root,args.output)
