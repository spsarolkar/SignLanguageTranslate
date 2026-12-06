"""Private INCLUDE isolated-sign inference. Coordinates follow the released Apple Vision schema."""
import json
from pathlib import Path

import numpy as np
import torch
from safetensors.torch import load_file
from torch import nn

BODY = ['nose', 'neck', 'left_eye', 'right_eye', 'left_ear', 'right_ear', 'left_shoulder', 'right_shoulder', 'left_elbow', 'right_elbow', 'left_wrist', 'right_wrist', 'left_hip', 'right_hip', 'left_knee', 'right_knee', 'left_ankle', 'right_ankle']
HAND = ['wrist', 'thumb_cmc', 'thumb_mcp', 'thumb_ip', 'thumb_tip'] + [finger + '_' + part for finger in ['index', 'middle', 'ring', 'little'] for part in ['mcp', 'pip', 'dip', 'tip']]
GROUPS = [('body', BODY), ('left_hand', HAND), ('right_hand', HAND)]
INDEX = {key: {name: i for i, name in enumerate(names)} for key, names in GROUPS}
PREPROCESSING = {'name': 'apple-vision-canonical-60x180-v1', 'groups': dict(GROUPS), 'channels': ['x_minus_center_x','y_minus_center_y','confidence'], 'missing': 'zeros', 'center': 'neck then nose then (0,0)', 'time': 'nearest chronological frame at 60 equally spaced positions including endpoints; numpy rint ties to even', 'frames': 60, 'width': 180, 'scope': 'saved Apple Vision frames for one isolated sign'}


def preprocess(frames):
    if not frames:
        raise ValueError('An empty clip has no Apple Vision sequence')
    sampled = np.rint(np.linspace(0, len(frames) - 1, 60)).astype(int)
    output = np.zeros((60, 60, 3), dtype=np.float32)
    for t, source in enumerate(sampled):
        frame = frames[source]
        body = {point['id']: point for point in frame.get('body') or []}
        center = body.get('neck') or body.get('nose') or {'x': 0, 'y': 0}
        offset = 0
        for key, names in GROUPS:
            for point in frame.get(key) or []:
                index = INDEX[key].get(point['id'])
                if index is not None:
                    output[t, offset + index] = (point['x'] - center['x'], point['y'] - center['y'], point['confidence'])
            offset += len(names)
    if not np.isfinite(output).all():
        raise ValueError('Non-finite coordinates or confidence')
    return output.reshape(60, 180)


class Classifier(nn.Module):
    def __init__(self, cfg):
        super().__init__()
        self.input = nn.Sequential(nn.Linear(180, cfg['projection']), nn.LayerNorm(cfg['projection']), nn.ReLU())
        self.recurrent = nn.LSTM(cfg['projection'], cfg['hidden'], batch_first=True, bidirectional=True)
        self.head = nn.Sequential(nn.Dropout(cfg['dropout']), nn.Linear(2 * cfg['hidden'], cfg['classes']))

    def forward(self, x):
        sequence, _ = self.recurrent(self.input(x))
        return self.head(sequence.mean(dim=1))


def predict(bundle_dir, frames):
    path = Path(bundle_dir)
    cfg = json.loads((path/'config.json').read_text()); labels = json.loads((path/'labels.json').read_text())
    model = Classifier(cfg); model.load_state_dict(load_file(path/'best.safetensors')); model.eval()
    with torch.inference_mode():
        p, indices = model(torch.from_numpy(preprocess(frames)).unsqueeze(0)).softmax(-1)[0].topk(5)
    return [{'label': labels[i], 'probability': float(v)} for i, v in zip(indices, p)]
