# Reproducing the corrected INCLUDE model study

Use Python 3.12 and the environment in [mac_classifier](../mac_classifier/README.md). Keep the experiment directory outside the checkout. The scripts use the original split and run layout so that the saved model hashes and experiment receipts can be checked against the data used in the study.

* `comparison/compare.py --base ROOT --output OUT` checks the training receipts, split and per-clip predictions and produces a comparison. `comparison/demo.py ROOT OUT` builds a private offline three-model replay from the registered runs and their verified demo media.
* `audit/2026-12-05-full-split-replay/` holds the independent prediction replay. Set `SLT_EXPERIMENT_ROOT` to your private experiment directory. The replay reads the frozen runs, comparison, corrected inputs and the original demo provenance receipts.
* `audit/interpretability-20261205/` contains the attention, recurrent-state, landmark, temporal-window and streaming-decision analyses. For example, `analyze.py ROOT OUT` uses the frozen model references and the replay results.
* `eda/` contains the validation movement controls and matched augmentation trials. The original reproduction order is `trials.py ROOT OUT`, `motion.py ROOT OUT`, `placement.py ROOT OUT`, then `publish.py OUT`. The first command fits two short experimental models. The last command packages files locally.
* `comparison/check_ensemble.py ROOT OUT` re-evaluates a fixed equal-weight ensemble on validation data.

ROOT is the same experiment root used by the trainers. The historical study additionally uses its original comparison, model registry receipts, and private audit inputs. A fresh clone contains the analysis code. Fetch or regenerate the matching private inputs before reproducing the study. Keep per-clip results, checkpoints, footage and landmark tables in private storage.
