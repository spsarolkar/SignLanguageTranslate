# Training-only motion activity calibration

Mac-only, one-process CPU diagnostic. It compiles the unchanged app motion
generator and baseline feature function with an instrumented recurrence. It
does not build/install the iPad app, modify its queue or train a classifier.
Use the existing Xcode Swift compiler and Python standard library.

```sh
/usr/bin/python3 -B -m unittest discover -s tools/motion_calibration -p 'test_*.py'
/usr/bin/python3 -B tools/motion_calibration/run.py --self-test
/usr/bin/python3 -B tools/motion_calibration/run.py \
  --output /tmp/slt-motion-calibration-20261101/report.json
```

The output must be a **new** file under `/tmp`; existing results are never
overwritten. Paths resolve independently of the invocation directory. Swift
compilation is bounded separately at 120 seconds. Calibration checks its
300-second deadline between clips, stops at its first error/expiry, and exports
completed, partial and pending cases. A cooperative boundary cannot interrupt a
native operation already in progress. The outer process watchdog is 330 seconds.

The fixed grid is gains 0.3/0.6/0.9/1.2, fly/shuffled wiring and seeds 11/29/47,
128 original training clips each: 24 cases, 3,072 clip evaluations. Only the
training split is generated; labels and an optimizer are never consumed. The
0.3 cases must match the unmodified baseline's normalized features exactly on
every clip. Independent tiny fixtures check spikes, reset, clipping and voltage
statistics rather than trusting zero-feature parity alone.

Reports include paired pixel-input digests, raw feature variance/norms, activity
and spike fractions by population/type, zero vectors, clipping, errors, timing,
compiler/OS context, source fingerprints and the protected graph fingerprint.
`internalCells` excludes the input and output populations; `noninputSpikeFraction`
includes internal and output cells and divides spikes by cells × 18 × completed
clips. Raw variance is population variance across clips, averaged over features.

A gain is only an activity candidate when **every fly training seed** meets the
approved coverage/variance/spike/clipping screen and all cases completed with
valid baseline parity. The smallest passing gain is nominated for both wiring
arms. This provides no recognition-accuracy claim or automatic device admission.
No candidate means stop; the tool does not add gain values or retry cases.

Approved design and exact cutoffs:
`docs/superpowers/specs/2026-11-01-motion-signal-calibration-design.md`.
