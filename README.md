# SignLanguageTranslate

An iPad application and a set of training and evaluation tools for isolated Indian Sign Language recognition. The iPad application extracts Apple Vision landmarks. The three Python models train and evaluate against the same corrected INCLUDE split.

| Task | Entry point |
| --- | --- |
| Build the app | Open `SignLanguageTranslate.xcodeproj` in Xcode and select the `SignLanguageTranslate` scheme. The simulator build does not need signing. |
| Prepare the corrected keypoints and train the BiLSTM | [Data and training guide](tools/mac_classifier/README.md) |
| Train the offline and streaming Transformers | [Transformer guide](tools/transformer_trials/README.md) |
| Compare models and reproduce the movement studies | [Analysis guide](tools/model_analysis/README.md) |
| Rebuild or verify split assignments | [Dataset split tools](tools/dataset_split/README.md) |

The corrected split contains 3,384 training, 486 validation and 387 held-out test clips across 262 labels. The model guides identify the exact private Hugging Face dataset revision. Existing keypoints can be used directly for training on a CPU. Extracting keypoints from new footage requires an Apple Vision workflow. Keep the dataset, credentials, experiment outputs and model checkpoints outside the source checkout.
