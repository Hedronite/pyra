"""JSONL telemetry, calibration metrics, policy gate, and marker sanitizer.

Pure Python stdlib only. Matches Pyra decision-model contracts:
- TypeSafe normalized confidence: `(pmax - 1/n) / (1 - 1/n)`
- `cannot_tell` policy gate: `confidence >= 0.6 and pmax >= 0.55 and margin >= 0.15`
- Marci control-marker neutralization: `<|...|>` -> `<¦...¦>` plus turn/BOS/EOS markers
"""

from __future__ import annotations

import json
import math
import os
import re
import time
from typing import Any, Sequence

_PAIRED_MARKER_RE = re.compile(r"<\|([^<>|]*)\|>")
_BARE_MARKERS: tuple[tuple[str, str], ...] = (
    ("<start_of_turn>", "<¦start_of_turn¦>"),
    ("<end_of_turn>", "<¦end_of_turn¦>"),
    ("<|channel>", "<¦channel¦>"),
    ("<channel|>", "<¦/channel¦>"),
    ("<|turn>", "<¦turn¦>"),
    ("<turn|>", "<¦/turn¦>"),
    ("<bos>", "<¦bos¦>"),
    ("<eos>", "<¦eos¦>"),
    ("<|", "<¦"),
    ("|>", "¦>"),
)


def sanitize_markers(text: str) -> str:
    """Neutralize chat/control markers inside untrusted text before tokenization."""
    if not text:
        return text
    out = _PAIRED_MARKER_RE.sub(lambda m: f"<¦{m.group(1)}¦>", text)
    for src, dst in _BARE_MARKERS:
        if src in out:
            out = out.replace(src, dst)
    return out


def softmax_with_temp(logits: Sequence[float], temperature: float = 1.0) -> list[float]:
    """Numerically stable softmax scaled by positive `temperature`."""
    if not logits:
        raise ValueError("logits must be non-empty")
    if not (math.isfinite(temperature) and temperature > 0.0):
        raise ValueError(f"temperature must be finite and > 0, got {temperature!r}")
    scaled = [float(v) / temperature for v in logits]
    m = max(scaled)
    exps = [math.exp(v - m) for v in scaled]
    s = sum(exps)
    if not (math.isfinite(s) and s > 0.0):
        raise ValueError("softmax denominator non-finite or zero")
    return [e / s for e in exps]


def validate_probs(probs: Sequence[float], *, tol: float = 1e-3) -> bool:
    """Verify probabilities are finite, non-negative, and sum to `1 +/- tol`."""
    if not probs:
        return False
    total = 0.0
    for p in probs:
        if not (isinstance(p, (int, float)) and math.isfinite(p) and p >= 0.0):
            return False
        total += float(p)
    return abs(total - 1.0) <= tol


def typesafe_confidence(probs: Sequence[float]) -> float:
    """TypeSafe normalized confidence: `(pmax - 1/n) / (1 - 1/n)` clamped to `[0, 1]`."""
    n = len(probs)
    if n == 0:
        return 0.0
    pmax = max(float(p) for p in probs)
    if n == 1:
        return 1.0 if pmax > 0.5 else 0.0
    raw = (pmax - 1.0 / n) / (1.0 - 1.0 / n)
    return max(0.0, min(1.0, raw))


def policy_gate(
    labels: Sequence[str],
    probs: Sequence[float],
    *,
    min_confidence: float = 0.6,
    min_pmax: float = 0.55,
    min_margin: float = 0.15,
    uncertainty_label: str = "cannot_tell",
) -> dict[str, Any]:
    """Apply uncertainty gate returning `uncertainty_label` when below bar."""
    if len(labels) != len(probs) or not labels:
        raise ValueError("labels and probs must have equal non-zero length")
    ordered = sorted(zip(labels, probs), key=lambda kv: kv[1], reverse=True)
    raw_choice, pmax = ordered[0][0], float(ordered[0][1])
    second_p = float(ordered[1][1]) if len(ordered) > 1 else 0.0
    margin = pmax - second_p
    conf = typesafe_confidence(probs)
    passed = conf >= min_confidence and pmax >= min_pmax and margin >= min_margin
    return {
        "choice": raw_choice if passed else uncertainty_label,
        "raw_choice": raw_choice,
        "pmax": pmax,
        "margin": margin,
        "confidence": conf,
        "abstained": not passed,
    }


def macro_f1(
    y_true: Sequence[str],
    y_pred: Sequence[str],
    labels: Sequence[str],
) -> float:
    """Compute macro-averaged F1 across the given `labels`."""
    if not labels:
        return 0.0
    if len(y_true) != len(y_pred):
        raise ValueError("y_true and y_pred length mismatch")
    f1s: list[float] = []
    for lbl in labels:
        tp = sum(1 for t, p in zip(y_true, y_pred) if t == lbl and p == lbl)
        fp = sum(1 for t, p in zip(y_true, y_pred) if t != lbl and p == lbl)
        fn = sum(1 for t, p in zip(y_true, y_pred) if t == lbl and p != lbl)
        if tp == 0 and fp == 0 and fn == 0:
            continue
        denom = 2 * tp + fp + fn
        f1s.append((2.0 * tp / denom) if denom > 0 else 0.0)
    return sum(f1s) / len(f1s) if f1s else 0.0


def brier_score(
    y_true: Sequence[str],
    probs_list: Sequence[Sequence[float]],
    labels: Sequence[str],
) -> float:
    """Multi-class Brier score: mean squared error of probability vector vs one-hot."""
    if not y_true:
        return 0.0
    idx_map = {lbl: i for i, lbl in enumerate(labels)}
    total = 0.0
    for y, probs in zip(y_true, probs_list):
        yi = idx_map[y]
        total += sum((float(p) - (1.0 if i == yi else 0.0)) ** 2 for i, p in enumerate(probs))
    return total / len(y_true)


def nll_score(
    y_true: Sequence[str],
    probs_list: Sequence[Sequence[float]],
    labels: Sequence[str],
    *,
    eps: float = 1e-12,
) -> float:
    """Mean negative log-likelihood."""
    if not y_true:
        return 0.0
    idx_map = {lbl: i for i, lbl in enumerate(labels)}
    total = 0.0
    for y, probs in zip(y_true, probs_list):
        p = max(eps, min(1.0, float(probs[idx_map[y]])))
        total += -math.log(p)
    return total / len(y_true)


def ece_15(
    y_true: Sequence[str],
    probs_list: Sequence[Sequence[float]],
    labels: Sequence[str],
    *,
    n_bins: int = 15,
) -> float:
    """Expected Calibration Error with `n_bins` (default 15) equal-width bins."""
    n = len(y_true)
    if n == 0:
        return 0.0
    bins: list[list[tuple[float, float]]] = [[] for _ in range(n_bins)]
    for y, probs in zip(y_true, probs_list):
        best_i = max(range(len(probs)), key=lambda i: probs[i])
        conf = max(0.0, min(1.0, float(probs[best_i])))
        acc = 1.0 if labels[best_i] == y else 0.0
        b = min(n_bins - 1, int(conf * n_bins))
        bins[b].append((conf, acc))
    ece = 0.0
    for bucket in bins:
        if not bucket:
            continue
        avg_conf = sum(c for c, _ in bucket) / len(bucket)
        avg_acc = sum(a for _, a in bucket) / len(bucket)
        ece += (len(bucket) / n) * abs(avg_acc - avg_conf)
    return ece


def fit_temperature(
    logits_list: Sequence[Sequence[float]],
    y_true: Sequence[str],
    labels_list: Sequence[Sequence[str]],
    *,
    t_min: float = 0.25,
    t_max: float = 5.0,
) -> float:
    """Fit positive scalar temperature `T` minimizing mean NLL on validation rows."""
    if not logits_list:
        return 1.0

    def loss_at(t: float) -> float:
        total = 0.0
        for logits, y, labels in zip(logits_list, y_true, labels_list):
            probs = softmax_with_temp(logits, t)
            idx = labels.index(y)
            total += -math.log(max(1e-12, probs[idx]))
        return total / len(logits_list)

    best_t = 1.0
    best_loss = loss_at(1.0)
    # Coarse log-spaced grid (40 points)
    for k in range(41):
        frac = k / 40.0
        t = t_min * ((t_max / t_min) ** frac)
        val = loss_at(t)
        if val < best_loss:
            best_loss = val
            best_t = t
    # Local refinement around best_t
    lo = max(t_min, best_t / 1.25)
    hi = min(t_max, best_t * 1.25)
    for k in range(41):
        t = lo + (hi - lo) * (k / 40.0)
        val = loss_at(t)
        if val < best_loss:
            best_loss = val
            best_t = t
    return round(best_t, 6)


class MetricsSink:
    """Append-only JSONL metrics sink with immediate flush."""

    def __init__(self, path: str | os.PathLike[str]) -> None:
        self.path = os.fspath(path)
        parent = os.path.dirname(os.path.abspath(self.path))
        os.makedirs(parent, exist_ok=True)

    def write(self, record: dict[str, Any]) -> None:
        row = dict(record)
        row.setdefault("ts_unix", time.time())
        line = json.dumps(row, sort_keys=True) + "\n"
        with open(self.path, "a", encoding="utf-8") as f:
            f.write(line)
            f.flush()

    def read_all(self) -> list[dict[str, Any]]:
        if not os.path.exists(self.path):
            return []
        out: list[dict[str, Any]] = []
        with open(self.path, encoding="utf-8") as f:
            for line in f:
                line = line.strip()
                if line:
                    out.append(json.loads(line))
        return out


def check_collapse(logit_std: float, *, threshold: float = 1e-4) -> bool:
    """Return True if option logit spread has collapsed (or become non-finite)."""
    return not (isinstance(logit_std, (int, float)) and math.isfinite(logit_std) and float(logit_std) >= threshold)
