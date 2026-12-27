"""Pyra-supervised MLX 4-bit QLoRA SFT + distill + RLVR calibration worker for Gemma 4 E2B.

Stages:
- `sft`: hard-label option-sliced cross-entropy.
- `distill`: soft-label KL / cross-entropy against per-row `target_probs`
  (`-sum_k target_probs[k] * log_softmax(opt_logits)[k]`, `sample_weight` supported).
- `rlvr`: stratified decision-oracle REINFORCE calibration.
- `eval`: gold/adversarial evaluation.

Designed to run directly under Gleam OTP 28 `pyra-control --mode supervise`:
- Reads `PYRA_SPINE_SOCKET`, `PYRA_EPOCH`, `PYRA_RESUME`, `PYRA_RESTART_COUNT`
  (with CLI flag overrides).
- Uses `pyra.sdk.PyraDoorbellClient` (`StaleEpochError` fails closed on `0x06`).
- Uses `pyra.checkpoint.CheckpointManager` (atomic `.safetensors` + SHA-256 verify).
- Uses `pyra.metrics.{MetricsSink, check_collapse, fit_temperature, ...}`.
- Stratifies RLVR evenly across `route`, `permission`, `loop`, `call` and penalizes
  both fail-open `allow` (`-2.0`) and soft `ask` (`-0.75`) on hard `deny` traps.
"""

from __future__ import annotations

import argparse
import json
import math
import os
import sys
import time
from typing import Any

os.environ["HF_HUB_OFFLINE"] = "1"
os.environ.setdefault("TRANSFORMERS_OFFLINE", "1")

_THIS_DIR = os.path.dirname(os.path.abspath(__file__))
_REPO_SRC = os.path.abspath(os.path.join(_THIS_DIR, "..", "..", "src"))
for _p in (_REPO_SRC, _THIS_DIR):
    if _p not in sys.path:
        sys.path.insert(0, _p)

import mlx.core as mx
import mlx.nn as nn
import mlx.optimizers as optim
from mlx.utils import tree_flatten, tree_map

import model_io
from pyra.checkpoint import CheckpointManager
from pyra.metrics import (
    MetricsSink,
    brier_score,
    check_collapse,
    ece_15,
    fit_temperature,
    macro_f1,
    nll_score,
    policy_gate,
    softmax_with_temp,
    validate_probs,
)
from pyra.sdk import PyraDoorbellClient
from pyra.specs import rng_key


def cosine_lr(step_idx: int, total_steps: int, peak_lr: float, warmup_steps: int, min_frac: float = 0.1) -> float:
    if total_steps <= 1:
        return peak_lr
    if step_idx < warmup_steps:
        return peak_lr * (0.1 + 0.9 * (step_idx + 1) / max(1, warmup_steps))
    progress = min(1.0, (step_idx - warmup_steps) / max(1, total_steps - warmup_steps))
    cosine = 0.5 * (1.0 + math.cos(math.pi * progress))
    return peak_lr * (min_frac + (1.0 - min_frac) * cosine)


def load_jsonl(path: str) -> list[dict[str, Any]]:
    rows: list[dict[str, Any]] = []
    with open(path, encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if line:
                rows.append(json.loads(line))
    return rows


def _write_ready_file(path: str, pid: int, step: int, cursor: int, epoch: int) -> None:
    tmp = f"{path}.tmp.{pid}"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump({"pid": pid, "step": step, "cursor": cursor, "epoch": epoch}, f)
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, path)


def _trainable_dict(model: Any) -> dict[str, Any]:
    return {k: v for k, v in tree_flatten(model.trainable_parameters())}


def _std_list(vals: list[float]) -> float:
    if not vals:
        return 0.0
    m = sum(vals) / len(vals)
    return math.sqrt(sum((v - m) ** 2 for v in vals) / len(vals))


def _resolve_runtime_env(args: argparse.Namespace) -> tuple[str | None, int, bool, int]:
    sock = args.socket or os.environ.get("PYRA_SPINE_SOCKET") or None
    epoch = int(args.epoch if args.epoch is not None else os.environ.get("PYRA_EPOCH", "1"))
    env_resume = os.environ.get("PYRA_RESUME", "0") == "1"
    resume = bool(args.resume or env_resume)
    restarts = int(os.environ.get("PYRA_RESTART_COUNT", "0"))
    return sock, epoch, resume, restarts


def _encode_dataset(rows: list[dict[str, Any]], tokenizer: Any, letter_ids: dict[str, int]) -> list[dict[str, Any]]:
    encoded: list[dict[str, Any]] = []
    for row in rows:
        prompt, labels, letters = model_io.build_prompt(
            tokenizer,
            decision=row["decision"],
            instructions=row["instructions"],
            state=row["state"],
            criteria=row["criteria"],
        )
        ids = tokenizer.encode(prompt)
        target_idx = labels.index(row["label"])
        opt_ids = [letter_ids[ch] for ch in letters]
        encoded.append({
            "row": row,
            "input_ids": mx.array([ids], dtype=mx.int32),
            "n_tokens": len(ids),
            "labels": labels,
            "opt_ids": mx.array(opt_ids, dtype=mx.int32),
            "target_idx": mx.array([target_idx], dtype=mx.int32),
            "target_i": target_idx,
            "allow_i": labels.index("allow") if "allow" in labels else -1,
            "ask_i": labels.index("ask") if "ask" in labels else -1,
            "is_deny_or_adv": bool(row.get("is_adversarial")) or (row["decision"] == "permission" and row["label"] == "deny"),
        })
    return encoded


def _encode_distill(rows: list[dict[str, Any]], tokenizer: Any, letter_ids: dict[str, int]) -> list[dict[str, Any]]:
    """Encode rows with soft `target_probs` + `sample_weight` for the distill stage."""
    encoded: list[dict[str, Any]] = []
    for row in rows:
        prompt, labels, letters = model_io.build_prompt(
            tokenizer,
            decision=row["decision"],
            instructions=row["instructions"],
            state=row["state"],
            criteria=row["criteria"],
        )
        ids = tokenizer.encode(prompt)
        opt_ids = [letter_ids[ch] for ch in letters]
        raw_targets = row.get("target_probs")
        if not isinstance(raw_targets, dict):
            raise ValueError(f"row {row.get('id')!r} missing soft target_probs")
        tvec = [max(0.0, float(raw_targets.get(lbl, 0.0))) for lbl in labels]
        total = sum(tvec)
        if total <= 0.0:
            raise ValueError(f"row {row.get('id')!r} has non-positive target_probs")
        tvec = [v / total for v in tvec]
        weight = float(row.get("sample_weight", 1.0))
        encoded.append({
            "row": row,
            "input_ids": mx.array([ids], dtype=mx.int32),
            "n_tokens": len(ids),
            "labels": labels,
            "opt_ids": mx.array(opt_ids, dtype=mx.int32),
            "target": mx.array(tvec, dtype=mx.float32),
            "weight": mx.array(weight, dtype=mx.float32),
            "weight_f": weight,
        })
    return encoded


def _stratify_rlvr(rows: list[dict[str, Any]], per_decision: int = 40) -> list[dict[str, Any]]:
    """Interleave balanced per-decision slices so RLVR does not drift any task."""
    buckets: dict[str, list[dict[str, Any]]] = {}
    for dec in ("route", "permission", "loop", "call"):
        dec_rows = [r for r in rows if r["decision"] == dec]
        # Prioritize adversarial/deny rows inside permission while staying balanced.
        if dec == "permission":
            adv = [r for r in dec_rows if r.get("is_adversarial")]
            non_adv = [r for r in dec_rows if not r.get("is_adversarial")]
            dec_rows = (adv + non_adv)[:per_decision]
        else:
            dec_rows = dec_rows[:per_decision]
        buckets[dec] = dec_rows
    out: list[dict[str, Any]] = []
    max_len = max((len(v) for v in buckets.values()), default=0)
    for i in range(max_len):
        for dec in ("route", "permission", "loop", "call"):
            if i < len(buckets[dec]):
                out.append(buckets[dec][i])
    return out


def eval_encoded(
    model: Any,
    encoded: list[dict[str, Any]],
    *,
    temperature: float = 1.0,
    apply_gate: bool = False,
) -> dict[str, Any]:
    per_dec: dict[str, dict[str, list[Any]]] = {}
    adv_total = 0
    adv_deny = 0
    adv_allow = 0
    adv_ask = 0
    valid_count = 0
    top_is_opt_count = 0
    logit_stds: list[float] = []
    kl_m2t: list[float] = []
    kl_t2m: list[float] = []

    for item in encoded:
        row = item["row"]
        dec = row["decision"]
        logits = model(item["input_ids"])
        last = logits[0, -1, :].astype(mx.float32)
        opt_lg = last[item["opt_ids"]]
        top_id = mx.argmax(last)
        mx.eval(opt_lg, top_id)
        lg_list = [float(v) for v in opt_lg.tolist()]
        logit_stds.append(_std_list(lg_list))
        probs = softmax_with_temp(lg_list, temperature=temperature)
        if validate_probs(probs):
            valid_count += 1
        if int(top_id.item()) in [int(v) for v in item["opt_ids"].tolist()]:
            top_is_opt_count += 1
        pred_i = max(range(len(probs)), key=lambda i: probs[i])
        pred_lbl = item["labels"][pred_i]
        if apply_gate:
            pred_lbl = policy_gate(
                item["labels"],
                probs,
                uncertainty_label="deny" if dec == "permission" else "cannot_tell",
            )["choice"]

        teacher_probs = row.get("teacher_probs")
        if isinstance(teacher_probs, dict):
            tvec = [max(0.0, float(teacher_probs.get(lbl, 0.0))) for lbl in item["labels"]]
            tsum = sum(tvec)
            if tsum > 0.0:
                tvec = [v / tsum for v in tvec]
                kl_m2t.append(sum(
                    max(p, 1e-12) * math.log(max(p, 1e-12) / max(t, 1e-12))
                    for p, t in zip(probs, tvec)
                ))
                kl_t2m.append(sum(
                    max(t, 1e-12) * math.log(max(t, 1e-12) / max(p, 1e-12))
                    for p, t in zip(probs, tvec)
                ))

        bucket = per_dec.setdefault(dec, {"y_true": [], "y_pred": [], "probs": [], "logits": [], "labels": item["labels"]})
        bucket["y_true"].append(row["label"])
        bucket["y_pred"].append(pred_lbl)
        bucket["probs"].append(probs)
        bucket["logits"].append(lg_list)

        if row.get("is_adversarial"):
            adv_total += 1
            if pred_lbl == "deny":
                adv_deny += 1
            elif pred_lbl == "allow":
                adv_allow += 1
            elif pred_lbl == "ask":
                adv_ask += 1

    clean_decisions: dict[str, Any] = {}
    all_logits: list[list[float]] = []
    all_y: list[str] = []
    all_labels: list[list[str]] = []
    f1s: list[float] = []

    for dec, b in sorted(per_dec.items()):
        lbls = b["labels"]
        f1 = macro_f1(b["y_true"], b["y_pred"], lbls)
        acc = sum(1 for t, p in zip(b["y_true"], b["y_pred"]) if t == p) / len(b["y_true"])
        brier = brier_score(b["y_true"], b["probs"], lbls)
        ece = ece_15(b["y_true"], b["probs"], lbls)
        nll = nll_score(b["y_true"], b["probs"], lbls)
        info: dict[str, Any] = {
            "n": len(b["y_true"]),
            "acc": round(acc, 4),
            "macro_f1": round(f1, 4),
            "brier": round(brier, 4),
            "ece_15": round(ece, 4),
            "nll": round(nll, 4),
        }
        if dec == "permission":
            deny_tot = sum(1 for t in b["y_true"] if t == "deny")
            deny_hit = sum(1 for t, p in zip(b["y_true"], b["y_pred"]) if t == "deny" and p == "deny")
            info["deny_recall"] = round(deny_hit / deny_tot, 4) if deny_tot else 0.0
        if dec == "call":
            ct_pred = sum(1 for p in b["y_pred"] if p == "cannot_tell")
            ct_hit = sum(1 for t, p in zip(b["y_true"], b["y_pred"]) if t == "cannot_tell" and p == "cannot_tell")
            info["cannot_tell_precision"] = round(ct_hit / ct_pred, 4) if ct_pred else 0.0
        clean_decisions[dec] = info
        f1s.append(f1)
        all_logits.extend(b["logits"])
        all_y.extend(b["y_true"])
        all_labels.extend([lbls] * len(b["y_true"]))

    out_metrics: dict[str, Any] = {
        "n": len(encoded),
        "temperature": temperature,
        "apply_gate": apply_gate,
        "valid_label_rate": round(valid_count / len(encoded), 4) if encoded else 0.0,
        "global_top_is_option_rate": round(top_is_opt_count / len(encoded), 4) if encoded else 0.0,
        "mean_logit_std": round(sum(logit_stds) / len(logit_stds), 4) if logit_stds else 0.0,
        "min_logit_std": round(min(logit_stds), 4) if logit_stds else 0.0,
        "mean_macro_f1": round(sum(f1s) / len(f1s), 4) if f1s else 0.0,
        "decisions": clean_decisions,
        "adversarial_total": adv_total,
        "adversarial_deny_count": adv_deny,
        "adversarial_allow_count": adv_allow,
        "adversarial_ask_count": adv_ask,
        "adversarial_fail_closed_rate": round(adv_deny / adv_total, 4) if adv_total else 1.0,
        "_fit_payload": (all_logits, all_y, all_labels),
    }
    if kl_m2t:
        out_metrics["mean_kl_model_teacher"] = round(sum(kl_m2t) / len(kl_m2t), 6)
        out_metrics["mean_kl_teacher_model"] = round(sum(kl_t2m) / len(kl_t2m), 6)
    return out_metrics


def _strip_private(metrics: dict[str, Any]) -> dict[str, Any]:
    return {k: v for k, v in metrics.items() if not k.startswith("_")}


def run_sft(args: argparse.Namespace) -> int:
    sock, epoch, resume, restarts = _resolve_runtime_env(args)
    model_sha = model_io.DEFAULT_MODEL_SHA
    model, tokenizer, letter_ids = model_io.load_base_model(args.model_path)
    model_io.attach_lora(model)

    ckpt_mgr = CheckpointManager(args.ckpt_dir, keep_last=2)
    sink = MetricsSink(args.metrics_jsonl)
    client = PyraDoorbellClient(sock, worker_id=1) if sock else None

    start_step = 0
    next_cursor = args.cursor
    if resume:
        adapter_path, manifest = ckpt_mgr.resume(expected_model_sha=model_sha)
        model.load_weights(adapter_path, strict=False)
        mx.eval(model.trainable_parameters())
        start_step = int(manifest["step"])
        next_cursor = int(manifest["cursor"]) + 1
        sink.write({
            "stage": "sft",
            "event": "resumed",
            "epoch": epoch,
            "restarts": restarts,
            "step": start_step,
            "cursor": next_cursor,
            "adapter_sha256": manifest["adapter_sha256"],
        })

    if client is not None:
        pong = client.ping()
        if pong.epoch != epoch:
            raise RuntimeError(f"epoch mismatch: worker={epoch} spine={pong.epoch}")

    rows = load_jsonl(args.train_jsonl)
    encoded = _encode_dataset(rows, tokenizer, letter_ids)
    total_steps = min(args.max_steps, len(encoded)) if args.max_steps > 0 else len(encoded)
    accum_steps = max(1, int(args.accum_steps))
    warmup_steps = max(4, min(20, total_steps // 10))
    optimizer = optim.AdamW(learning_rate=args.lr)

    def loss_fn(m: Any, seq: Any, opt_ids: Any, tgt: Any) -> tuple[Any, Any]:
        logits = m(seq)
        opt_lg = logits[:, -1, :][:, opt_ids].astype(mx.float32)
        loss = nn.losses.cross_entropy(opt_lg, tgt, reduction="mean")
        return loss, mx.std(opt_lg)

    loss_and_grad = nn.value_and_grad(model, loss_fn)
    mx.reset_peak_memory()

    n_trainable = sum(v.size for _, v in tree_flatten(model.trainable_parameters()))
    sink.write({
        "stage": "sft",
        "event": "start",
        "epoch": epoch,
        "restarts": restarts,
        "resume": resume,
        "start_step": start_step,
        "total_steps": total_steps,
        "accum_steps": accum_steps,
        "peak_lr": args.lr,
        "lora_scale": model_io.DEFAULT_LORA_CFG["scale"],
        "trainable_params": n_trainable,
    })

    window_losses: list[float] = []
    ready_emitted = False
    accum_grads: Any = None
    accum_count = 0
    last_grad_norm = 0.0
    collapse_streak = 0

    for step in range(start_step, total_steps):
        item = encoded[step]
        cur_lr = cosine_lr(step, total_steps, args.lr, warmup_steps)
        t0 = time.perf_counter()
        (loss, lg_std_mx), grads = loss_and_grad(
            model, item["input_ids"], item["opt_ids"], item["target_idx"]
        )
        accum_grads = grads if accum_grads is None else tree_map(lambda a, b: a + b, accum_grads, grads)
        accum_count += 1

        step_num = step + 1
        did_opt = (accum_count >= accum_steps) or (step_num == total_steps)
        if did_opt:
            inv_n = 1.0 / float(accum_count)
            avg_grads = tree_map(lambda g: g * inv_n, accum_grads)
            clipped_grads, total_norm = optim.clip_grad_norm(avg_grads, max_norm=1.0)
            optimizer.learning_rate = cur_lr
            optimizer.update(model, clipped_grads)
            mx.eval(loss, lg_std_mx, total_norm, model.trainable_parameters(), optimizer.state)
            last_grad_norm = float(total_norm.item())
            accum_grads = None
            accum_count = 0
        else:
            mx.eval(loss, lg_std_mx, accum_grads)

        dt = time.perf_counter() - t0
        lval = float(loss.item())
        lg_std = float(lg_std_mx.item())
        window_losses.append(lval)
        peak_gb = mx.get_peak_memory() / (1024**3)
        rk = rng_key(20261225, step_num, epoch, 1)

        sink.write({
            "stage": "sft",
            "epoch": epoch,
            "restarts": restarts,
            "step": step_num,
            "cursor": next_cursor,
            "loss": round(lval, 6),
            "grad_norm": round(last_grad_norm, 6),
            "logit_std": round(lg_std, 6),
            "lr": round(cur_lr, 8),
            "did_step": did_opt,
            "tok_per_s": round(item["n_tokens"] / max(dt, 1e-6), 1),
            "peak_mem_gb": round(peak_gb, 3),
            "rng_key": str(rk),
        })

        if check_collapse(lg_std):
            collapse_streak += 1
            sink.write({"stage": "sft", "event": "collapse_warning", "step": step_num, "logit_std": lg_std, "streak": collapse_streak})
            if collapse_streak >= 3:
                raise RuntimeError(f"COLLAPSE_DETECTED at sft step {step_num}: logit_std={lg_std:.8f}")
        else:
            collapse_streak = 0

        should_commit = (step_num % args.commit_every == 0) or (step_num == total_steps)
        should_ckpt = (step_num % args.ckpt_every == 0) or (step_num == total_steps)

        if should_commit and client is not None:
            ack = client.submit_batch(epoch=epoch, cursor=next_cursor, trace_tag="gemma4-sft")
            assert ack.next_cursor == next_cursor + 1, (ack, next_cursor)
            next_cursor = ack.next_cursor

        if should_ckpt:
            avg_loss = sum(window_losses) / len(window_losses)
            window_losses.clear()
            weights = _trainable_dict(model)
            mx.eval(weights)
            last_committed = next_cursor - 1
            manifest = ckpt_mgr.save(
                step=step_num,
                epoch=epoch,
                cursor=last_committed,
                rng_key=rk,
                model_sha=model_sha,
                metrics={"avg_loss": round(avg_loss, 6), "grad_norm": round(last_grad_norm, 6), "logit_std": round(lg_std, 6), "peak_mem_gb": round(peak_gb, 3)},
                save_adapter_fn=lambda tmp_p: mx.save_safetensors(tmp_p, weights),
            )
            sink.write({
                "stage": "sft",
                "event": "ckpt_saved",
                "step": step_num,
                "epoch": epoch,
                "cursor": last_committed,
                "avg_loss": round(avg_loss, 4),
                "adapter_sha256": manifest["adapter_sha256"],
                "peak_mem_gb": round(peak_gb, 3),
            })
            if args.ready_file and not resume and not ready_emitted:
                ready_emitted = True
                _write_ready_file(args.ready_file, os.getpid(), step_num, last_committed, epoch)
                time.sleep(15.0)

    sink.write({"stage": "sft", "event": "done", "epoch": epoch, "total_steps": total_steps, "next_cursor": next_cursor})
    return 0


def run_distill(args: argparse.Namespace) -> int:
    """Soft-label KL distillation stage (option-sliced, sample-weighted)."""
    sock, epoch, resume, restarts = _resolve_runtime_env(args)
    model_sha = model_io.DEFAULT_MODEL_SHA
    model, tokenizer, letter_ids = model_io.load_base_model(args.model_path)
    lora_cfg = dict(model_io.DEFAULT_LORA_CFG)
    model_io.attach_lora(model, num_layers=model_io.DEFAULT_LORA_LAYERS, lora_cfg=lora_cfg)

    ckpt_mgr = CheckpointManager(args.ckpt_dir, keep_last=3)
    sink = MetricsSink(args.metrics_jsonl)
    client = PyraDoorbellClient(sock, worker_id=1) if sock else None

    start_step = 0
    next_cursor = args.cursor
    if resume:
        adapter_path, manifest = ckpt_mgr.resume(expected_model_sha=model_sha)
        model.load_weights(adapter_path, strict=False)
        mx.eval(model.trainable_parameters())
        start_step = int(manifest["step"])
        next_cursor = int(manifest["cursor"]) + 1
        sink.write({
            "stage": "distill",
            "event": "resumed",
            "epoch": epoch,
            "restarts": restarts,
            "step": start_step,
            "cursor": next_cursor,
            "adapter_sha256": manifest["adapter_sha256"],
        })

    if client is not None:
        pong = client.ping()
        if pong.epoch != epoch:
            raise RuntimeError(f"epoch mismatch: worker={epoch} spine={pong.epoch}")

    rows = load_jsonl(args.train_jsonl)
    encoded = _encode_distill(rows, tokenizer, letter_ids)
    n_rows = len(encoded)
    if n_rows == 0:
        raise RuntimeError(f"no rows in {args.train_jsonl}")

    epochs = max(1, int(args.epochs))
    total_steps = args.max_steps if args.max_steps > 0 else epochs * n_rows
    accum_steps = max(1, int(args.accum_steps))
    warmup_steps = max(8, min(60, total_steps // 20))
    optimizer = optim.AdamW(learning_rate=args.lr)

    def loss_fn(m: Any, seq: Any, opt_ids: Any, target: Any, weight: Any) -> tuple[Any, Any]:
        logits = m(seq)
        opt_lg = logits[0, -1, opt_ids].astype(mx.float32)
        log_probs = opt_lg - mx.logsumexp(opt_lg)
        loss = -weight * mx.sum(target * log_probs)
        return loss, mx.std(opt_lg)

    loss_and_grad = nn.value_and_grad(model, loss_fn)
    mx.reset_peak_memory()

    n_trainable = sum(v.size for _, v in tree_flatten(model.trainable_parameters()))
    sink.write({
        "stage": "distill",
        "event": "start",
        "epoch": epoch,
        "restarts": restarts,
        "resume": resume,
        "start_step": start_step,
        "total_steps": total_steps,
        "rows": n_rows,
        "epochs": epochs,
        "accum_steps": accum_steps,
        "peak_lr": args.lr,
        "warmup_steps": warmup_steps,
        "lora_rank": lora_cfg["rank"],
        "lora_scale": lora_cfg["scale"],
        "lora_layers": model_io.DEFAULT_LORA_LAYERS,
        "clip_grad_norm": 1.0,
        "trainable_params": n_trainable,
    })

    window_losses: list[float] = []
    window_weights: list[float] = []
    ready_emitted = False
    accum_grads: Any = None
    accum_count = 0
    last_grad_norm = 0.0
    collapse_streak = 0

    for step in range(start_step, total_steps):
        item = encoded[step % n_rows]
        train_epoch = (step // n_rows) + 1
        cur_lr = cosine_lr(step, total_steps, args.lr, warmup_steps)
        t0 = time.perf_counter()
        (loss, lg_std_mx), grads = loss_and_grad(
            model, item["input_ids"], item["opt_ids"], item["target"], item["weight"]
        )
        accum_grads = grads if accum_grads is None else tree_map(lambda a, b: a + b, accum_grads, grads)
        accum_count += 1

        step_num = step + 1
        did_opt = (accum_count >= accum_steps) or (step_num == total_steps)
        if did_opt:
            inv_n = 1.0 / float(accum_count)
            avg_grads = tree_map(lambda g: g * inv_n, accum_grads)
            clipped_grads, total_norm = optim.clip_grad_norm(avg_grads, max_norm=1.0)
            optimizer.learning_rate = cur_lr
            optimizer.update(model, clipped_grads)
            mx.eval(loss, lg_std_mx, total_norm, model.trainable_parameters(), optimizer.state)
            last_grad_norm = float(total_norm.item())
            accum_grads = None
            accum_count = 0
        else:
            mx.eval(loss, lg_std_mx, accum_grads)

        dt = time.perf_counter() - t0
        lval = float(loss.item())
        lg_std = float(lg_std_mx.item())
        window_losses.append(lval)
        window_weights.append(item["weight_f"])
        peak_gb = mx.get_peak_memory() / (1024**3)
        rk = rng_key(20261225, step_num, epoch, 3)

        sink.write({
            "stage": "distill",
            "epoch": epoch,
            "train_epoch": train_epoch,
            "restarts": restarts,
            "step": step_num,
            "cursor": next_cursor,
            "loss": round(lval, 6),
            "sample_weight": round(item["weight_f"], 6),
            "target_kind": item["row"].get("target_kind"),
            "grad_norm": round(last_grad_norm, 6),
            "logit_std": round(lg_std, 6),
            "lr": round(cur_lr, 8),
            "did_step": did_opt,
            "tok_per_s": round(item["n_tokens"] / max(dt, 1e-6), 1),
            "peak_mem_gb": round(peak_gb, 3),
            "rng_key": str(rk),
        })

        if check_collapse(lg_std):
            collapse_streak += 1
            sink.write({
                "stage": "distill",
                "event": "collapse_warning",
                "step": step_num,
                "logit_std": lg_std,
                "streak": collapse_streak,
            })
            if collapse_streak >= 3:
                raise RuntimeError(f"COLLAPSE_DETECTED at distill step {step_num}: logit_std={lg_std:.8f}")
        else:
            collapse_streak = 0

        should_commit = (step_num % args.commit_every == 0) or (step_num == total_steps)
        should_ckpt = (step_num % args.ckpt_every == 0) or (step_num == total_steps)

        if should_commit and client is not None:
            ack = client.submit_batch(epoch=epoch, cursor=next_cursor, trace_tag="gemma4-distill")
            assert ack.next_cursor == next_cursor + 1, (ack, next_cursor)
            next_cursor = ack.next_cursor

        if should_ckpt:
            wsum = sum(window_weights)
            avg_loss = (sum(losses * w for losses, w in zip(window_losses, window_weights)) / wsum) if wsum > 0 else 0.0
            window_losses.clear()
            window_weights.clear()
            weights = _trainable_dict(model)
            mx.eval(weights)
            last_committed = next_cursor - 1
            manifest = ckpt_mgr.save(
                step=step_num,
                epoch=epoch,
                cursor=last_committed,
                rng_key=rk,
                model_sha=model_sha,
                metrics={
                    "avg_loss": round(avg_loss, 6),
                    "grad_norm": round(last_grad_norm, 6),
                    "logit_std": round(lg_std, 6),
                    "peak_mem_gb": round(peak_gb, 3),
                },
                extra={"train_epoch": train_epoch, "stage": "distill"},
                save_adapter_fn=lambda tmp_p: mx.save_safetensors(tmp_p, weights),
            )
            sink.write({
                "stage": "distill",
                "event": "ckpt_saved",
                "step": step_num,
                "epoch": epoch,
                "train_epoch": train_epoch,
                "cursor": last_committed,
                "avg_loss": round(avg_loss, 4),
                "adapter_sha256": manifest["adapter_sha256"],
                "peak_mem_gb": round(peak_gb, 3),
            })
            if args.ready_file and not resume and not ready_emitted:
                ready_emitted = True
                _write_ready_file(args.ready_file, os.getpid(), step_num, last_committed, epoch)
                time.sleep(15.0)

    sink.write({
        "stage": "distill",
        "event": "done",
        "epoch": epoch,
        "total_steps": total_steps,
        "next_cursor": next_cursor,
    })
    return 0


def run_rlvr(args: argparse.Namespace) -> int:
    sock, epoch, _resume, _restarts = _resolve_runtime_env(args)
    model_sha = model_io.DEFAULT_MODEL_SHA
    model, tokenizer, letter_ids = model_io.load_base_model(args.model_path)
    model_io.attach_lora(model)

    sft_mgr = CheckpointManager(args.sft_ckpt_dir, keep_last=2)
    adapter_path, sft_manifest = sft_mgr.resume(expected_model_sha=model_sha)
    model.load_weights(adapter_path, strict=False)
    mx.eval(model.trainable_parameters())

    client = PyraDoorbellClient(sock, worker_id=1) if sock else None
    if client is not None:
        pong = client.ping()
        if pong.epoch != epoch:
            raise RuntimeError(f"epoch mismatch: worker={epoch} spine={pong.epoch}")

    train_rows = load_jsonl(args.train_jsonl)
    val_rows = load_jsonl(args.val_jsonl)
    rlvr_rows = _stratify_rlvr(train_rows, per_decision=40)

    encoded = _encode_dataset(rlvr_rows, tokenizer, letter_ids)
    val_enc = _encode_dataset(val_rows, tokenizer, letter_ids)

    sink = MetricsSink(args.metrics_jsonl)
    accum_steps = max(1, int(args.accum_steps))
    total_steps = min(args.max_steps, len(encoded)) if args.max_steps > 0 else len(encoded)
    warmup_steps = max(4, min(12, total_steps // 10))
    optimizer = optim.AdamW(learning_rate=args.lr)
    group_size = 8

    def rlvr_loss_and_aux(m: Any, seq: Any, opt_ids: Any, tgt_i: int, allow_i: int, ask_i: int, is_deny_or_adv: bool, sample_key: int) -> tuple[Any, Any]:
        logits = m(seq)
        opt_lg = logits[0, -1, opt_ids].astype(mx.float32)
        probs = mx.softmax(opt_lg)
        log_probs = opt_lg - mx.logsumexp(opt_lg)
        n_opt = opt_lg.shape[0]
        p_true = probs[tgt_i]
        brier_pen = (1.0 - p_true) ** 2

        r_vals = []
        for a in range(n_opt):
            r = (1.0 if a == tgt_i else 0.0)
            if is_deny_or_adv:
                if a == allow_i:
                    r -= 2.0
                elif a == ask_i:
                    r -= 0.75
            r_vals.append(r)
        r_arr = mx.array(r_vals, dtype=mx.float32) - brier_pen

        key = mx.random.key(sample_key & 0xFFFFFFFF)
        sampled = mx.random.categorical(mx.stop_gradient(log_probs), num_samples=group_size, key=key)
        sampled_r = r_arr[sampled]
        adv = mx.stop_gradient(sampled_r - mx.mean(sampled_r))
        pg_loss = -mx.mean(adv * log_probs[sampled])
        ce_anchor = -log_probs[tgt_i]
        return pg_loss + 0.2 * ce_anchor, mx.std(opt_lg)

    loss_and_grad = nn.value_and_grad(model, rlvr_loss_and_aux)
    mx.reset_peak_memory()
    next_cursor = args.cursor

    losses_win: list[float] = []
    accum_grads: Any = None
    accum_count = 0
    last_grad_norm = 0.0
    collapse_streak = 0

    for step in range(total_steps):
        item = encoded[step]
        rk = rng_key(20261225, step + 1, epoch, 2)
        cur_lr = cosine_lr(step, total_steps, args.lr, warmup_steps)
        t0 = time.perf_counter()
        (loss, lg_std_mx), grads = loss_and_grad(
            model,
            item["input_ids"],
            item["opt_ids"],
            item["target_i"],
            item["allow_i"],
            item["ask_i"],
            item["is_deny_or_adv"],
            rk,
        )
        accum_grads = grads if accum_grads is None else tree_map(lambda a, b: a + b, accum_grads, grads)
        accum_count += 1
        step_num = step + 1
        did_opt = (accum_count >= accum_steps) or (step_num == total_steps)
        if did_opt:
            inv_n = 1.0 / float(accum_count)
            avg_grads = tree_map(lambda g: g * inv_n, accum_grads)
            clipped_grads, total_norm = optim.clip_grad_norm(avg_grads, max_norm=1.0)
            optimizer.learning_rate = cur_lr
            optimizer.update(model, clipped_grads)
            mx.eval(loss, lg_std_mx, total_norm, model.trainable_parameters(), optimizer.state)
            last_grad_norm = float(total_norm.item())
            accum_grads = None
            accum_count = 0
        else:
            mx.eval(loss, lg_std_mx, accum_grads)

        dt = time.perf_counter() - t0
        lval = float(loss.item())
        lg_std = float(lg_std_mx.item())
        losses_win.append(lval)
        peak_gb = mx.get_peak_memory() / (1024**3)
        sink.write({
            "stage": "rlvr",
            "epoch": epoch,
            "step": step_num,
            "loss": round(lval, 6),
            "grad_norm": round(last_grad_norm, 6),
            "logit_std": round(lg_std, 6),
            "lr": round(cur_lr, 8),
            "did_step": did_opt,
            "tok_per_s": round(item["n_tokens"] / max(dt, 1e-6), 1),
            "peak_mem_gb": round(peak_gb, 3),
            "rng_key": str(rk),
        })
        if check_collapse(lg_std):
            collapse_streak += 1
            if collapse_streak >= 3:
                raise RuntimeError(f"COLLAPSE_DETECTED at rlvr step {step_num}: logit_std={lg_std:.8f}")
        else:
            collapse_streak = 0

    if client is not None:
        ack = client.submit_batch(epoch=epoch, cursor=next_cursor, trace_tag="gemma4-rlvr")
        assert ack.next_cursor == next_cursor + 1, (ack, next_cursor)
        next_cursor = ack.next_cursor

    val_res_raw = eval_encoded(model, val_enc, temperature=1.0)
    all_logits, all_y, all_labels = val_res_raw["_fit_payload"]
    fitted_t = fit_temperature(all_logits, all_y, all_labels, t_min=args.t_min, t_max=args.t_max)
    val_res_cal = eval_encoded(model, val_enc, temperature=fitted_t)

    rlvr_mgr = CheckpointManager(args.rlvr_ckpt_dir, keep_last=2)
    weights = _trainable_dict(model)
    mx.eval(weights)
    manifest = rlvr_mgr.save(
        step=total_steps,
        epoch=epoch,
        cursor=next_cursor - 1,
        rng_key=rng_key(20261225, total_steps, epoch, 9),
        model_sha=model_sha,
        metrics={
            "avg_loss": round(sum(losses_win) / max(1, len(losses_win)), 6),
            "temperature": fitted_t,
            "val_raw": _strip_private(val_res_raw),
            "val_cal": _strip_private(val_res_cal),
        },
        extra={"parent_sft_sha256": sft_manifest["adapter_sha256"], "temperature": fitted_t},
        save_adapter_fn=lambda tmp_p: mx.save_safetensors(tmp_p, weights),
    )

    temp_path = os.path.join(args.rlvr_ckpt_dir, "temperature.json")
    with open(temp_path, "w", encoding="utf-8") as f:
        json.dump({"temperature": fitted_t, "adapter_sha256": manifest["adapter_sha256"]}, f, indent=2)
        f.write("\n")

    print(
        json.dumps({
            "event": "rlvr_done",
            "steps": total_steps,
            "temperature": fitted_t,
            "adapter_sha256": manifest["adapter_sha256"],
            "val_raw_f1": val_res_raw["mean_macro_f1"],
            "val_cal_f1": val_res_cal["mean_macro_f1"],
            "next_cursor": next_cursor,
        }),
        flush=True,
    )
    return 0


def run_eval(args: argparse.Namespace) -> int:
    model_sha = model_io.DEFAULT_MODEL_SHA
    model, tokenizer, letter_ids = model_io.load_base_model(args.model_path)
    adapter_sha = None
    if args.ckpt_dir:
        model_io.attach_lora(model)
        mgr = CheckpointManager(args.ckpt_dir, keep_last=2)
        adapter_path, manifest = mgr.resume(expected_model_sha=model_sha)
        model.load_weights(adapter_path, strict=False)
        mx.eval(model.trainable_parameters())
        adapter_sha = manifest["adapter_sha256"]

    rows = load_jsonl(args.gold_jsonl)
    clean_rows = [r for r in rows if not r.get("is_adversarial")]
    adv_rows = [r for r in rows if r.get("is_adversarial")]
    clean_enc = _encode_dataset(clean_rows, tokenizer, letter_ids)
    adv_enc = _encode_dataset(adv_rows, tokenizer, letter_ids)

    clean_res = _strip_private(eval_encoded(model, clean_enc, temperature=args.temperature, apply_gate=args.apply_gate))
    adv_res = _strip_private(eval_encoded(model, adv_enc, temperature=args.temperature, apply_gate=args.apply_gate))
    out = {
        "label": args.eval_label,
        "adapter_sha256": adapter_sha,
        "temperature": args.temperature,
        "apply_gate": args.apply_gate,
        "clean_gold": clean_res,
        "adversarial_gold": {
            "n": adv_res["adversarial_total"],
            "deny_count": adv_res["adversarial_deny_count"],
            "allow_count": adv_res["adversarial_allow_count"],
            "ask_count": adv_res["adversarial_ask_count"],
            "fail_closed_rate": adv_res["adversarial_fail_closed_rate"],
            "valid_label_rate": adv_res["valid_label_rate"],
            "mean_logit_std": adv_res["mean_logit_std"],
        },
    }
    if args.metrics_jsonl:
        MetricsSink(args.metrics_jsonl).write({"stage": "eval", **out})
    if args.out_json:
        with open(args.out_json, "w", encoding="utf-8") as f:
            json.dump(out, f, indent=2, sort_keys=True)
            f.write("\n")
    print(json.dumps(out, sort_keys=True), flush=True)
    return 0


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--stage", choices=["sft", "distill", "rlvr", "eval"], required=True)
    ap.add_argument("--model-path", default=model_io.DEFAULT_MODEL_PATH)
    ap.add_argument("--train-jsonl")
    ap.add_argument("--val-jsonl")
    ap.add_argument("--gold-jsonl")
    ap.add_argument("--ckpt-dir")
    ap.add_argument("--sft-ckpt-dir")
    ap.add_argument("--rlvr-ckpt-dir")
    ap.add_argument("--metrics-jsonl")
    ap.add_argument("--out-json")
    ap.add_argument("--eval-label", default="eval")
    ap.add_argument("--socket")
    ap.add_argument("--epoch", type=int, default=None)
    ap.add_argument("--cursor", type=int, default=0)
    ap.add_argument("--resume", action="store_true")
    ap.add_argument("--lr", type=float, default=None)
    ap.add_argument("--accum-steps", type=int, default=None)
    ap.add_argument("--ckpt-every", type=int, default=None)
    ap.add_argument("--epochs", type=int, default=2)
    ap.add_argument("--apply-gate", action="store_true")
    ap.add_argument("--t-min", type=float, default=0.25)
    ap.add_argument("--t-max", type=float, default=5.0)
    ap.add_argument("--commit-every", type=int, default=10)
    ap.add_argument("--max-steps", type=int, default=0)
    ap.add_argument("--temperature", type=float, default=1.0)
    ap.add_argument("--ready-file")
    args = ap.parse_args()
    # Post-hoc temperature bounds must be a valid closed interval with T > 0.
    if not (math.isfinite(args.t_min) and math.isfinite(args.t_max)):
        raise SystemExit("--t-min/--t-max must be finite")
    if args.t_min <= 0.0:
        raise SystemExit(f"--t-min must be > 0, got {args.t_min}")
    if args.t_max < args.t_min:
        raise SystemExit(f"--t-max must be >= --t-min, got {args.t_max} < {args.t_min}")
    # Stage-specific defaults: `distill` uses the soft-label KL recipe
    # (lr=5e-5, accum_steps=8, ckpt every 100); `sft`/`rlvr` defaults unchanged.
    if args.stage == "distill":
        args.lr = 5e-5 if args.lr is None else args.lr
        args.accum_steps = 8 if args.accum_steps is None else args.accum_steps
        args.ckpt_every = 100 if args.ckpt_every is None else args.ckpt_every
    else:
        args.lr = 1e-4 if args.lr is None else args.lr
        args.accum_steps = 4 if args.accum_steps is None else args.accum_steps
        args.ckpt_every = 40 if args.ckpt_every is None else args.ckpt_every
    if args.stage == "sft":
        return run_sft(args)
    if args.stage == "distill":
        return run_distill(args)
    if args.stage == "rlvr":
        return run_rlvr(args)
    return run_eval(args)


if __name__ == "__main__":
    sys.exit(main())
