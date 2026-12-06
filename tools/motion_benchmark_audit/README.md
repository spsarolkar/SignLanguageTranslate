# Training-free motion benchmark audit

Approved specification: `docs/superpowers/specs/2026-11-01-motion-benchmark-audit-design.md`.

This Mac-only tool checks a new periodic pixel stimulus. It never imports a neural
model, graph, optimizer, device framework or queue. The old motion source is
compiled only to reuse its RNG and clip value type; its renderer remains unchanged.

Run development fixtures without running the complete audit:

```sh
/usr/bin/python3 -B -m unittest discover -s tools/motion_benchmark_audit -p 'test_*.py'
/usr/bin/python3 -B tools/motion_benchmark_audit/run.py --self-test
```

The separately authorized, one-shot scientific invocation uses a fresh path:

```sh
/usr/bin/python3 -B tools/motion_benchmark_audit/run.py --output /tmp/slt-motion-benchmark-audit-20261101/report.json
```

It processes exactly three seeds, five panels, 64 phases and four directions:
3,840 clips. Every fixed-frame index must have identical actual pixel-hash
multisets across labels. The eight-candidate correlation oracle sees only pixels;
its direction and speed must be unambiguous and correct. The reported static25%
bound is structural, not measured neural accuracy. Passing this tool does not
establish that the current frozen circuit/readout can learn the stimulus.

The runner serializes compilation and execution, enforces a five-minute overall
budget with separate capped compiler/audit timeouts, and kills its own process
group on timeout or interruption. The audit has an internal soft deadline and
512MiB RSS cutoff and streams one clip at a time. Compiler RSS is separate.
Partial reports retain observed clips; if a hard failure leaves no Swift report,
progress is explicitly unknown rather than falsely measured as zero.

Detailed `.evidence.json` and a concise `.summary.txt` publish first. The primary
JSON is a closing acceptance receipt with their hashes, published only after
prerequisite exports succeed. The evidence uses `checksPassed`; only the closing
receipt's `accepted` field establishes overall acceptance. Each file publishes
atomically without replacing files or symlinks. A ten-second finalization reserve
and a parent deadline signal cover export work as well as child execution. A late
commit is withdrawn only if its inode belongs to this invocation; its immutable
bytes remain as `.uncommitted-*.json`, and the closing receipt reports failure.
The receipt names elapsed time before its final commit; stdout records measured
time through final publication, without falsely treating earlier timing as total.
SIGTERM/SIGINT propagate through process-group cleanup and retain failure evidence. A retained `.invocation.json` prevents duplicate starts at the same
output destination. If final publication fails, the fresh `.audit-staged-*.json`
path is retained and printed. These are evidence, not permission to retry. Never
rerun a scientific failure or change candidate parameters silently. Binaries and
all reports stay under `/tmp`; no frames are stored in the repo.
