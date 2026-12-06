import gzip
import json
import os
import unittest
from pathlib import Path

import numpy as np
import torch
from classifier import CAUSAL,Classifier,trace_loaded,tokens


class CausalContract(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        torch.manual_seed(1789)
        torch.set_num_threads(2)
        cls.cfg=dict(classes=262,projection=64,heads=4,layers=2,dropout=.2)
        dataset = os.environ.get("SLT_DATASET_DIR")
        if dataset:
            shards = sorted((Path(dataset) / "data/apple-vision/validation").glob("*.jsonl.gz"))
            if not shards:
                raise ValueError("No validation shards found under SLT_DATASET_DIR")
            with gzip.open(shards[0], "rt") as stream:
                cls.frames = json.loads(next(stream))["frames"]
        else:
            # A moving hand and occasional missing landmarks exercise causal prefix
            # behavior even when a contributor has no access to the private corpus.
            cls.frames = [
                {"timestamp_s": i / 30, "body": [
                    {"id": "neck", "x": 0.5, "y": 0.55, "confidence": 1.0}
                ], "left_hand": [] if i % 7 == 0 else [
                    {"id": "wrist", "x": 0.2 + i / 180, "y": 0.4, "confidence": 0.9}
                ]}
                for i in range(65)
            ]
        cls.labels=[str(i) for i in range(262)]

    def test_cache_matches_batch_at_every_observation(self):
        model=Classifier(dict(self.cfg,family=CAUSAL)).eval()
        arr=torch.from_numpy(tokens(self.frames,True))
        with torch.inference_mode():
            reference=model.sequence(arr[None])[0]; state=None; steps=[]
            for f in arr:
                logits,state=model.step(f,state);steps.append(logits)
        self.assertLess(float((torch.stack(steps)-reference).abs().max()),1e-5)

    def test_prefix_predictions_do_not_depend_on_future(self):
        model=Classifier(dict(self.cfg,family=CAUSAL)).eval()
        n=len(self.frames)//2;prefix=trace_loaded(model,self.labels,self.frames[:n])
        other=trace_loaded(model,self.labels,self.frames)
        self.assertEqual(prefix['events'],other['events'][:len(prefix['events'])])
        with torch.inference_mode():
            arr=torch.from_numpy(tokens(self.frames,True))
            trimmed=torch.from_numpy(tokens(self.frames[:n],True))
            altered=arr.clone();altered[len(trimmed):]+=5
            a=model.sequence(arr[None])[:,:len(trimmed)]
            b=model.sequence(altered[None])[:,:len(trimmed)]
            self.assertTrue(torch.equal(a,b))

    def test_offline_input_and_output_contract(self):
        model=Classifier(dict(self.cfg,family='Transformer')).eval()
        array=tokens(self.frames,False)
        self.assertEqual(array.shape,(20,180))
        with torch.inference_mode():self.assertEqual(model(torch.from_numpy(array[None])).shape,(1,262))


if __name__=='__main__': unittest.main()
