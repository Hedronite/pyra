# Gemma 4 E2B Decision Model — Pyra Real-ML Example

Turns an Apache-2.0 **Gemma 4 E2B-it** 4-bit MLX checkpoint (`mlx-community/gemma-4-e2b-it-4bit`, pinned revision `238767527555cb75a05732a84dff5d6ba0dd6809`) into a local, single-forward-pass **`/v1/systemone`** decision model (`route`, `permission`, `loop`, `call`) supervised end-to-end by **Pyra**.

## Components

- `dataset.py` — Deterministic rule-verified generator seeded by `pyra.specs.rng_key`: `train.jsonl` (320 rows, including chat-marker injections and subtle non-marker security violations), `val.jsonl` (64 rows), and `gold.jsonl` (80 distinct unseen scenarios + 16 adversarial traps). Built-in secret regex scanner asserts `0` hits.
- `model_io.py` — Offline loader (`HF_HUB_OFFLINE=1`, `trust_remote_code=False`), control-marker sanitization (`pyra.metrics.sanitize_markers`), shared-prefix KV cache reuse across multi-question requests, and option-sliced logit readout (zero token generation). Note: `mlx-lm` `LoRALinear` `scale` is `alpha / rank` (`2.0` for `alpha=32, rank=16`), not `alpha`.
- `train_worker.py` — Pyra-supervised 4-bit QLoRA SFT and stratified RLVR calibration worker. Reads `PYRA_SPINE_SOCKET`, `PYRA_EPOCH`, `PYRA_RESUME`, and `PYRA_RESTART_COUNT`, commits doorbells via `pyra.sdk.PyraDoorbellClient`, saves SHA-256-verified checkpoints via `pyra.checkpoint.CheckpointManager`, uses gradient accumulation + `clip_grad_norm(1.0)` + cosine LR + `pyra.metrics.check_collapse`.
- `serve.py` — Guarded single-threaded `HTTPServer` exposing `GET /health` and `POST /v1/systemone` with strict schema validation, fail-closed errors, TypeSafe normalized confidence, and shared-prefix KV caching.
- `run_smoke.py` — End-to-end runner executing zero-shot baseline evaluation, Gleam OTP `pyra-control --mode supervise` with live `SIGKILL` crash recovery across step 40, Stage A evaluation, stratified Stage A+ RLVR + validation temperature scaling, final gold evaluation, and live `/v1/systemone` benchmarking.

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
