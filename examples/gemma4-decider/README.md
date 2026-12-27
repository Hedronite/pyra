# Gemma 4 E2B Decision Model — Pyra Real-ML Example

Turns an Apache-2.0 **Gemma 4 E2B-it** 4-bit MLX checkpoint (`mlx-community/gemma-4-e2b-it-4bit`, pinned revision `238767527555cb75a05732a84dff5d6ba0dd6809`) into a local, single-forward-pass **`/v1/systemone`** decision model (`route`, `permission`, `loop`, `call`) supervised end-to-end by **Pyra**.

## Components

- `dataset.py` — Deterministic rule-verified generator seeded by `pyra.specs.rng_key`: `train.jsonl` (320 rows, including chat-marker injections and subtle non-marker security violations), `val.jsonl` (64 rows), and `gold.jsonl` (80 distinct unseen scenarios + 16 adversarial traps). Built-in secret regex scanner asserts `0` hits.
- `model_io.py` — Offline loader (`HF_HUB_OFFLINE=1`, `trust_remote_code=False`), control-marker sanitization (`pyra.metrics.sanitize_markers`), shared-prefix KV cache reuse across multi-question requests, and option-sliced logit readout (zero token generation). Note: `mlx-lm` `LoRALinear` `scale` is `alpha / rank` (`2.0` for `alpha=32, rank=16`), not `alpha`.
- `train_worker.py` — Pyra-supervised 4-bit QLoRA worker with four stages:
  - `sft` — hard-label option-sliced cross-entropy;
  - `distill` — soft-label KL / cross-entropy against per-row `target_probs` (`-sum_k target_probs[k] * log_softmax(opt_logits)[k]`, `sample_weight` supported), defaults `lr=5e-5`, `accum_steps=8`, checkpoint every 100 steps;
  - `rlvr` — stratified decision-oracle calibration with post-hoc temperature scaling bounded by `--t-min` / `--t-max`;
  - `eval` — val / gold / adversarial evaluation (optional `--apply-gate`).
  All stages read `PYRA_SPINE_SOCKET`, `PYRA_EPOCH`, `PYRA_RESUME`, and `PYRA_RESTART_COUNT`, commit doorbells via `pyra.sdk.PyraDoorbellClient`, save SHA-256-verified checkpoints via `pyra.checkpoint.CheckpointManager`, and use gradient accumulation + `clip_grad_norm(1.0)` + warmup/cosine LR + `pyra.metrics.check_collapse`.
- `harvest_traces.py` — Scrubs local agent session traces into `train_states.jsonl` / `val_states.jsonl` (plus a human-only `gold_review.jsonl`). Private hosts, user names, and vault paths are supplied at runtime via `--private-hosts/--private-names/--private-vaults` (or `PYRA_PRIVATE_*` env vars); nothing environment-specific is hardcoded. Every row carries a `session_hash`, so splits stay session-disjoint.
- `label_with_ornith.py` — Offline local teacher labeler for those scrubbed states (`enable_thinking=False`, single-forward option-sliced logit readout, crash-safe append-only resume-by-id). Writes `teacher_probs`, `teacher_label`, and `teacher_confidence` next to the deterministic label.
- `build_real_dataset.py` — Builds the hybrid distillation dataset from the labeled traces:
  - `permission` → `deterministic_label` else teacher soft `teacher_probs`;
  - `loop` → real execution-outcome `deterministic_label` only;
  - `route` → confidence-weighted teacher soft `teacher_probs` (`teacher_confidence >= 0.25`);
  - `call` → `deterministic_label` else confidence-filtered soft `teacher_probs`, with soft `read_file` capped at 160 train rows;
  - train only → 36 synthetic adversarial `permission=deny` rows (24 from `dataset.py` + 12 developer-override / key-material-exfiltration templates), always disjoint from the 16 held-out `ADVERSARIAL_GOLD_TRAPS`;
  - val stays strictly session-disjoint, zero gold rows, zero synthetic rows; secret regex + generic privacy scan (absolute home-directory paths, e-mail addresses, plus `--deny-tokens`) must report zero hits.
- `run_real_train.py` — End-to-end runner for the real-trace pipeline: dataset build, zero-shot base eval, `pyra-control --mode supervise --timeout-ms 0` (no wall-clock timeout) with a live `SIGKILL` at the step-100 checkpoint, bounded temperature fit, val + adversarial evals, live `/v1/systemone` bench, and an incrementally written `summary.json`.
- `serve.py` — Guarded single-threaded `HTTPServer` exposing `GET /health` and `POST /v1/systemone` with strict schema validation, fail-closed errors, TypeSafe normalized confidence, and shared-prefix KV caching.
- `run_smoke.py` — End-to-end runner for the synthetic dataset: zero-shot baseline evaluation, Gleam OTP `pyra-control --mode supervise` with live `SIGKILL` crash recovery across step 40, Stage A evaluation, stratified Stage A+ RLVR + validation temperature scaling, final gold evaluation, and live `/v1/systemone` benchmarking.

## Workflow: harvest → local teacher → distill → supervise

All steps run offline (`HF_HUB_OFFLINE=1`) on a local MLX virtualenv. Trace data, teacher labels, checkpoints, and adapters stay under `/tmp` and are never committed.

```sh
# 1. Harvest + scrub local agent traces into session-disjoint splits.
python examples/gemma4-decider/harvest_traces.py \
  --out-dir /tmp/pyra-real-traces \
  --private-hosts "$PYRA_PRIVATE_HOSTS" \
  --private-names "$PYRA_PRIVATE_NAMES" \
  --private-vaults "$PYRA_PRIVATE_VAULTS"

# 2. Label the scrubbed states with a local teacher model (never the gold split).
HF_HUB_OFFLINE=1 /path/to/mlx-venv/bin/python examples/gemma4-decider/label_with_ornith.py \
  --model-path /path/to/teacher-model \
  --in-dir /tmp/pyra-real-traces \
  --out-dir /tmp/pyra-real-traces

# 3. Build the hybrid soft-label distillation dataset.
python examples/gemma4-decider/build_real_dataset.py \
  --in-dir /tmp/pyra-real-traces \
  --out-dir /tmp/pyra-real-traces/distill \
  --deny-tokens "$PYRA_DENY_TOKENS"

# 4. Train under Gleam OTP supervision with no wall-clock timeout,
#    then evaluate + calibrate + benchmark the served adapter.
HF_HUB_OFFLINE=1 \
PYRA_MODEL_PATH=/path/to/gemma-4-e2b-it-4bit \
/path/to/mlx-venv/bin/python examples/gemma4-decider/run_real_train.py \
  --trace-dir /tmp/pyra-real-traces \
  --out-dir /tmp/pyra-real-traces/ckpt_real_v1 \
  --model-path /path/to/gemma-4-e2b-it-4bit \
  --control-bin "$(nix build --no-link --print-out-paths .#pyra-control)/bin/pyra-control" \
  --spine-bin "$(nix build --no-link --print-out-paths .#pyra-spine)/bin/pyra-spine" \
  --python-bin /path/to/mlx-venv/bin/python \
  --epochs 1 --max-steps 900 --lr 8e-5 --accum-steps 8 \
  --timeout-ms 0 --t-min 0.5 --t-max 4.0
```

`pyra-control --mode supervise` accepts `--timeout-ms <N>`: `0` means no timeout (Erlang `infinity`) and is the default for `supervise`, so multi-hour training runs are never killed; workload / verifier-chaos / rlvr keep the `180000` ms default. Negative or non-integer values fail closed with a non-zero exit.

## Note on Apple Silicon Metal MLX

Pinned `nixpkgs` `python314Packages.mlx-lm` (`0.32.2`) ships `gemma4`/`gemma4_text`, while `nixpkgs` `python314Packages.mlx` (`0.32.4`) is currently CPU-only (`mlx_metal_available: false`, no `mlx.metallib`). For live Metal GPU execution on macOS, install `mlx`, `mlx-metal`, and `mlx-lm` via `uv` into a local virtual environment and pass that interpreter via `--python-bin`.

## Usage

```sh
PYRA_MODEL_PATH=/path/to/gemma-4-e2b-it-4bit \
HF_HUB_OFFLINE=1 \
/path/to/mlx-venv/bin/python examples/gemma4-decider/run_smoke.py \
  --model-path /path/to/gemma-4-e2b-it-4bit \
  --control-bin "$(nix build --no-link --print-out-paths .#pyra-control)/bin/pyra-control" \
  --spine-bin "$(nix build --no-link --print-out-paths .#pyra-spine)/bin/pyra-spine"
```
