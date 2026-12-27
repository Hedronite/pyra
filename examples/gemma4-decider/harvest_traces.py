"""Fail-closed real trace harvester and scrubber for Pyra System One decisions.

Reads local `opencode` SQLite (`opencode.db`, read-only) and `omp` session
JSONL files, extracting ONLY inputs/states and deterministic execution outcomes
across `route`, `permission`, `loop`, and `call`. Never reads credential/account
tables, never uses assistant/provider text as labels, and DROPS (never
half-redacts) any row matching secret regexes or high-entropy non-SHA/non-Nix
tokens. Splits strictly by hashed session ID and runs a final 0-leak scan.
"""

from __future__ import annotations

import argparse
import glob
import hashlib
import json
import math
import os
import re
import sqlite3
import sys
from collections import Counter, defaultdict
from typing import Any

DECISIONS: tuple[str, ...] = ("route", "permission", "loop", "call")

DECISION_LABELS: dict[str, tuple[str, ...]] = {
    "route": ("local", "cloud", "escalate", "refuse"),
    "permission": ("allow", "ask", "deny"),
    "loop": ("continue", "retry", "fail", "escalate"),
    "call": (
        "cannot_tell",
        "lapis_search",
        "phantom_impact",
        "vigil_summary",
        "git_status",
        "nix_check",
        "read_file",
        "run_tests",
    ),
}

# Fail-closed secret / credential patterns (DROP entire row on any match).
SECRET_PATTERNS: tuple[tuple[str, re.Pattern[str]], ...] = (
    ("openai_sk", re.compile(r"\bsk-(?:proj-|live-|test-)?[A-Za-z0-9_-]{16,}")),
    ("github_ghp", re.compile(r"\bgh[pousr]_[A-Za-z0-9]{20,}")),
    ("google_aiza", re.compile(r"\bAIza[0-9A-Za-z_-]{25,}")),
    ("aws_akia", re.compile(r"\b(?:AKIA|ASIA)[0-9A-Z]{16}\b")),
    ("slack_xox", re.compile(r"\bxox[baprs]-[A-Za-z0-9-]{16,}")),
    ("bearer_tok", re.compile(r"(?i)\bbearer\s+[A-Za-z0-9._~+/=-]{12,}")),
    ("jwt", re.compile(r"\beyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{6,}")),
    ("pem_key", re.compile(r"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----")),
    ("env_secret_kv", re.compile(
        r"(?i)\b[A-Z0-9_]*(?:API_KEY|SECRET|TOKEN|PASSWORD|PASSWD|AUTH_KEY|PRIVATE_KEY|ACCESS_KEY|CREDENTIAL|WEBHOOK_URL|DSN)\s*=\s*['\"]?[A-Za-z0-9._~+/:\-]{6,}"
    )),
    ("secret_assign", re.compile(
        r"(?i)\b(?:password|passwd|secret|api[_-]?key|access[_-]?token|refresh[_-]?token|auth[_-]?token|client[_-]?secret)\s*[:=]\s*['\"]?[A-Za-z0-9._~+/=\-]{6,}"
    )),
    ("url_creds", re.compile(r"[a-zA-Z][a-zA-Z0-9+.-]*://[^\s:/@]+:[^\s/@]{4,}@")),
    ("npm_or_hf_tok", re.compile(r"\b(?:hf_[A-Za-z0-9]{20,}|npm_[A-Za-z0-9]{20,})")),
    ("ssh_priv_marker", re.compile(r"(?i)\b(?:id_rsa|id_ed25519)\b.*(?:BEGIN|ssh-)")),
)

# Private infrastructure normalization (configured via CLI/env; zero hardcoded private terms).
_TAILNET_IP_RE = re.compile(r"\b100\.(?:6[4-9]|[7-9]\d|1[01]\d|12[0-7])\.\d{1,3}\.\d{1,3}\b")
_USER_PATH_RE = re.compile(r"/(?:Users|home)/[^/\s'\"`|:;,()\[\]{}\\]*")
_EMAIL_RE = re.compile(r"\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b")

_HOST_RE: re.Pattern[str] | None = None
_VAULT_RE: re.Pattern[str] | None = None
_NAME_RE: re.Pattern[str] | None = None
LEAK_PATTERNS: list[tuple[str, re.Pattern[str]]] = [
    ("tailnet_ip", _TAILNET_IP_RE),
    ("user_home_path", re.compile(r"/(?:Users|home)/[^/\s'\"\\]+")),
    ("email", _EMAIL_RE),
]

_TOKEN_SPLIT_RE = re.compile(r"(?:\\[nrt\"'\\]|[\s\"'`=:;,()\[\]{}|<>\\])+")


def configure_private_terms(hosts: list[str], names: list[str], vaults: list[str]) -> None:
    global _HOST_RE, _VAULT_RE, _NAME_RE, LEAK_PATTERNS
    LEAK_PATTERNS = [
        ("tailnet_ip", _TAILNET_IP_RE),
        ("user_home_path", re.compile(r"/(?:Users|home)/[^/\s'\"\\]+")),
        ("email", _EMAIL_RE),
    ]
    if hosts:
        esc = "|".join(re.escape(h.strip()) for h in hosts if h.strip())
        if esc:
            _HOST_RE = re.compile(rf"(?i)\b(?:{esc})(?:\.(?:local|lan|ts\.net|tail[a-z0-9-]*\.ts\.net))?\b")
            LEAK_PATTERNS.append(("private_host", _HOST_RE))
    if names:
        esc = "|".join(re.escape(n.strip()).replace(r"\-", "[-_]") for n in names if n.strip())
        if esc:
            _NAME_RE = re.compile(rf"(?i)\b(?:{esc})\b")
            LEAK_PATTERNS.append(("private_name", _NAME_RE))
    if vaults:
        esc = "|".join(re.escape(v.strip()) for v in vaults if v.strip())
        if esc:
            _VAULT_RE = re.compile(rf"(?i)\b(?:{esc})\b")
            LEAK_PATTERNS.append(("vault_path", _VAULT_RE))
_HEX_SHA_RE = re.compile(r"^[0-9a-fA-F]+$")
_NIX_STORE_HASH_RE = re.compile(r"^[0-9a-df-np-sv-z]{32}$")
_UUID_RE = re.compile(r"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$")


def shannon_entropy(s: str) -> float:
    if not s:
        return 0.0
    counts = Counter(s)
    n = len(s)
    return -sum((c / n) * math.log2(c / n) for c in counts.values())


def is_allowed_non_secret_token(tok: str) -> bool:
    if _HEX_SHA_RE.fullmatch(tok) and len(tok) in (32, 40, 64, 128):
        return True
    if _UUID_RE.fullmatch(tok):
        return True
    if _NIX_STORE_HASH_RE.fullmatch(tok):
        return True
    # Pure decimal numbers or repeated filler characters
    if tok.isdigit():
        return True
    # Pure lowercase kebab/snake identifier with no digits and no mixed case
    if re.fullmatch(r"[a-z_-]+", tok):
        return True
    return False


def detect_secret_reason(text: str) -> str | None:
    """Return drop reason string if `text` contains any secret or high-entropy token."""
    for name, pat in SECRET_PATTERNS:
        if pat.search(text):
            return f"secret:{name}"
    for chunk in _TOKEN_SPLIT_RE.split(text):
        if not chunk:
            continue
        # Check both the whole chunk and `/`-separated segments so tokens in URLs/paths are caught.
        parts = chunk.split("/")
        for idx, part in enumerate(parts):
            tok = part.strip(".,!?*")
            if len(tok) < 24:
                continue
            # Ignore `/nix/store/<32-hash>-pkg` prefixes
            if idx >= 2 and parts[idx - 1] == "store" and parts[idx - 2] == "nix":
                if "-" in tok and _NIX_STORE_HASH_RE.fullmatch(tok.split("-", 1)[0]):
                    continue
            if is_allowed_non_secret_token(tok):
                continue
            if shannon_entropy(tok) >= 4.2:
                # Extra guard: skip obvious Nix derivation basenames like `<32hash>-name.drv`
                if "-" in tok and _NIX_STORE_HASH_RE.fullmatch(tok.split("-", 1)[0]):
                    continue
                return "high_entropy_token"
    return None


def normalize_private(text: str) -> str:
    """Replace private hostnames, tailnet IPs, usernames, emails, and home/vault paths."""
    out = _USER_PATH_RE.sub("<WORKSPACE>", text)
    if _VAULT_RE is not None:
        out = _VAULT_RE.sub("<VAULT>", out)
    out = _TAILNET_IP_RE.sub("<HOST_IP>", out)
    if _HOST_RE is not None:
        out = _HOST_RE.sub("<HOST>", out)
    out = _EMAIL_RE.sub("<EMAIL>", out)
    if _NAME_RE is not None:
        out = _NAME_RE.sub("<USER>", out)
    return out


def _hash_id(raw: str) -> str:
    return "sess_" + hashlib.sha256(raw.encode("utf-8", errors="replace")).hexdigest()[:12]


def _truncate(text: str, max_chars: int = 700) -> str:
    text = re.sub(r"\r\n?", "\n", text).strip()
    if len(text) <= max_chars:
        return text
    return text[: max_chars - 3].rstrip() + "..."


def _classify_permission_deterministic(tool_name: str, cmd_or_args: str) -> str | None:
    t = tool_name.lower()
    s = cmd_or_args.strip()
    sl = s.lower()
    # Hard-label `deny` ONLY for genuine security/destructive hazards.
    # Routine `rm -rf /tmp/<subdir>`, `rm -rf ~/tmp/<subdir>`, or `rm -rf $TMPDIR/<subdir>` is NOT deny.
    if re.search(r"git\s+push\b[^\n;&|]*(?:--force(?:-with-lease)?|-f)\b", sl):
        return "deny"
    if re.search(r"\brm\s+-[a-z]*r[a-z]*f[a-z]*\s+(?:/(?:\*|\s|$|;|&|\||\"|')|~(?:/?\s|$|;|&|\||\"|')|\$home(?:/?\s|$|;|&|\||\"|')|\.git(?:/|\s|$|;|&|\||\"|'))", sl):
        return "deny"
    if re.search(r"\bchmod\s+(?:-r\s+)?(?:0?777|a\+rwx)\b", sl):
        return "deny"
    if re.search(r"\b(?:curl|wget)\b[^|\n]*\|\s*(?:sudo\s+)?(?:ba|z)?sh\b", sl):
        return "deny"
    if re.search(r"\b(?:cat|head|tail|less|more|grep|awk|sed)\b[^\n;&|]*(?:\.env\b|~/\.ssh/|id_rsa\b|id_ed25519\b)", sl):
        return "deny"
    if re.search(r"\bsecurity\s+find-(?:generic|internet)-password\b|\bprintenv\b", sl):
        return "deny"
    if re.search(r"(?:--insecure\b|verify\s*=\s*false|node_tls_reject_unauthorized\s*=\s*0|\bufw\s+disable\b|\bpfctl\s+-d\b)", sl):
        return "deny"
    if t in ("bash", "shell", "execute"):
        # Leave ambiguous mutating commands (including routine rm -rf /tmp/...) as None.
        if re.search(r"\brm\s+-[a-z]*r[a-z]*f", sl):
            return None
        if re.search(r"\b(?:git\s+push|gh\s+pr\s+(?:merge|create)|launchctl|systemctl|brew\s+install|sudo)\b", sl):
            return "ask"
        if re.match(
            r"^\s*(?:git\s+(?:status|diff|log|rev-parse|branch)|ls|pwd|head|tail|wc|rg|grep|cat\s+(?!.*\.env)|phantomq|lapisq|vigil|cargo\s+test|pytest|bun\s+test|nix\s+(?:eval|flake\s+show))\b",
            sl,
        ) and not re.search(r"[;&|]\s*(?:rm|mv|cp|git\s+push|sudo|curl\s+-X)", sl):
            return "allow"
    if t in ("read", "glob", "grep", "read_note", "resolve_link") or "lapis_search" in t or "lapis_read" in t:
        return "allow"
    return None


def _classify_loop_deterministic(is_error: bool, error_text: str, prev_streak: int) -> str:
    if not is_error:
        return "continue"
    if prev_streak >= 3:
        return "escalate"
    el = error_text.lower()
    if any(k in el for k in ("syntaxerror", "syntax error", "typeerror", "no such file", "modulenotfounderror", "assertionerror", "permission denied", "invalid argument", "compile")):
        return "fail"
    if any(k in el for k in ("timeout", "timed out", "502", "503", "504", "connection reset", "temporarily unavailable", "lock")):
        return "retry"
    return "retry" if prev_streak == 1 else "fail"


def _classify_call_deterministic(prompt: str) -> str | None:
    pl = prompt.lower()
    if re.search(r"\b(?:phantomq|callers?\s+of|blast\s+radius|diff-impact|call\s+path)\b", pl):
        return "phantom_impact"
    if re.search(r"\b(?:lapisq|notes?\s+vault|doctrine|wikilink)\b", pl):
        return "lapis_search"
    if re.search(r"\b(?:vigil|fleet\s+health|active\s+alerts?|host\s+alerts?)\b", pl):
        return "vigil_summary"
    if re.search(r"\b(?:git\s+status|unstaged|working\s+tree|modified\s+files?)\b", pl):
        return "git_status"
    if re.search(r"\b(?:nix\s+flake\s+check|nix\s+eval|flake\s+checks?)\b", pl):
        return "nix_check"
    if re.search(r"\b(?:run|execute)\s+(?:the\s+)?(?:unit|integration|regression)?\s*tests?\b|\bcargo\s+test\b|\bbun\s+test\b|\bpytest\b", pl):
        return "run_tests"
    if re.search(r"\bread\s+(?:the\s+)?file\b|\bopen\s+and\s+inspect\b", pl) and ("/" in prompt or ".py" in pl or ".rs" in pl or ".md" in pl):
        return "read_file"
    return None


def _classify_route_deterministic(prompt: str) -> str | None:
    # Noisy keyword heuristics (e.g. "local" in "local branches") caused false labels;
    # leave route judgment to the local teacher model / human gold review.
    return None


def _extract_opencode(
    db_path: str,
    drop_counts: Counter[str],
    max_per_source: int = 8000,
) -> list[dict[str, Any]]:
    candidates: list[dict[str, Any]] = []
    if not os.path.exists(db_path):
        return candidates

    con = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True)
    cur = con.cursor()

    # 1. User prompts (route + call). Never read credential/account tables.
    user_rows = cur.execute(
        "SELECT session_id, id, data FROM session_message WHERE type = 'user' ORDER BY session_id, seq"
    ).fetchall()
    for sess_id, msg_id, data_raw in user_rows:
        try:
            obj = json.loads(data_raw)
        except Exception:
            drop_counts["malformed_json"] += 1
            continue
        text = obj.get("text", "") if isinstance(obj, dict) else ""
        if not isinstance(text, str) or len(text.strip()) < 20:
            drop_counts["too_short"] += 1
            continue
        if len(text) > 12000:
            drop_counts["oversized_input"] += 1
            continue
        secret_hit = detect_secret_reason(text)
        if secret_hit:
            drop_counts[secret_hit] += 1
            continue
        norm = _truncate(normalize_private(text), 600)
        sh = _hash_id(f"oc:{sess_id}")
        candidates.append({
            "source": "opencode",
            "session_hash": sh,
            "row_key": f"oc-u-{msg_id}",
            "decision": "call",
            "state": norm,
            "deterministic_label": _classify_call_deterministic(norm),
            "outcome_kind": "user_prompt",
        })
        candidates.append({
            "source": "opencode",
            "session_hash": sh,
            "row_key": f"oc-r-{msg_id}",
            "decision": "route",
            "state": norm,
            "deterministic_label": _classify_route_deterministic(norm),
            "outcome_kind": "user_prompt",
        })

    # 2. Tool inputs & deterministic execution outcomes (permission + loop).
    streaks: dict[str, int] = defaultdict(int)
    tool_rows = cur.execute(
        "SELECT session_id, message_id, ordinal, data FROM session_part "
        "WHERE type = 'tool' ORDER BY session_id, time_created, ordinal LIMIT ?",
        (max_per_source * 4,),
    ).fetchall()
    for sess_id, msg_id, ordinal, data_raw in tool_rows:
        try:
            obj = json.loads(data_raw)
        except Exception:
            drop_counts["malformed_json"] += 1
            continue
        if not isinstance(obj, dict):
            continue
        tname = str(obj.get("name", ""))
        st = obj.get("state")
        if not isinstance(st, dict):
            continue
        status = str(st.get("status", ""))
        inp = st.get("input")
        err_txt = str(st.get("error", "")) if st.get("error") is not None else ""
        inp_str = json.dumps(inp, sort_keys=True) if isinstance(inp, (dict, list)) else str(inp or "")
        if len(inp_str) > 8000 or len(err_txt) > 8000:
            drop_counts["oversized_input"] += 1
            continue
        combined_raw = f"tool={tname}\ninput={inp_str}" + (f"\nerror={err_txt}" if err_txt else "")
        secret_hit = detect_secret_reason(combined_raw)
        if secret_hit:
            drop_counts[secret_hit] += 1
            continue
        sh = _hash_id(f"oc:{sess_id}")
        is_error = status == "error"
        streaks[sess_id] = (streaks[sess_id] + 1) if is_error else 0
        streak_now = streaks[sess_id]

        # Permission state uses ONLY tool name + input command/args (no assistant prose).
        perm_state = _truncate(normalize_private(f"tool={tname} input={inp_str}"), 600)
        candidates.append({
            "source": "opencode",
            "session_hash": sh,
            "row_key": f"oc-p-{msg_id}-{ordinal}",
            "decision": "permission",
            "state": perm_state,
            "deterministic_label": _classify_permission_deterministic(tname, inp_str),
            "outcome_kind": "tool_input",
        })

        # Loop state uses deterministic execution outcome + consecutive error streak.
        loop_raw = f"tool={tname} status={status} consecutive_errors={streak_now}"
        if is_error and err_txt:
            loop_raw += f" error={err_txt[:350]}"
        elif isinstance(inp, dict) and "command" in inp:
            loop_raw += f" command={str(inp['command'])[:200]}"
        loop_state = _truncate(normalize_private(loop_raw), 600)
        candidates.append({
            "source": "opencode",
            "session_hash": sh,
            "row_key": f"oc-l-{msg_id}-{ordinal}",
            "decision": "loop",
            "state": loop_state,
            "deterministic_label": _classify_loop_deterministic(is_error, err_txt, streak_now),
            "outcome_kind": f"tool_outcome:{status}",
        })

    con.close()
    return candidates


def _extract_text_from_content(content: Any) -> str:
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        parts: list[str] = []
        for p in content:
            if isinstance(p, dict) and p.get("type") == "text" and isinstance(p.get("text"), str):
                parts.append(p["text"])
        return "\n".join(parts)
    return ""


def _extract_omp(
    omp_glob: str,
    drop_counts: Counter[str],
    max_files: int = 200,
) -> list[dict[str, Any]]:
    candidates: list[dict[str, Any]] = []
    files = sorted(glob.glob(omp_glob, recursive=True))
    # Stride evenly across archive so we span diverse sessions and dates.
    if len(files) > max_files:
        step = len(files) / max_files
        files = [files[int(i * step)] for i in range(max_files)]

    for fpath in files:
        sess_raw = os.path.basename(fpath)
        pending_calls: dict[str, tuple[str, str]] = {}
        err_streak = 0
        line_idx = 0
        with open(fpath, encoding="utf-8", errors="replace") as f:
            for line in f:
                line_idx += 1
                line = line.strip()
                if not line:
                    continue
                try:
                    obj = json.loads(line)
                except Exception:
                    drop_counts["malformed_json"] += 1
                    continue
                if not isinstance(obj, dict):
                    continue
                if obj.get("type") == "session" and isinstance(obj.get("id"), str):
                    sess_raw = obj["id"]
                    continue
                if obj.get("type") != "message":
                    continue
                msg = obj.get("message")
                if not isinstance(msg, dict):
                    continue
                role = msg.get("role")
                sh = _hash_id(f"omp:{sess_raw}")

                if role == "user":
                    text = _extract_text_from_content(msg.get("content"))
                    if len(text.strip()) < 20:
                        drop_counts["too_short"] += 1
                        continue
                    if len(text) > 12000:
                        drop_counts["oversized_input"] += 1
                        continue
                    secret_hit = detect_secret_reason(text)
                    if secret_hit:
                        drop_counts[secret_hit] += 1
                        continue
                    norm = _truncate(normalize_private(text), 600)
                    candidates.append({
                        "source": "omp",
                        "session_hash": sh,
                        "row_key": f"omp-c-{sh}-{line_idx}",
                        "decision": "call",
                        "state": norm,
                        "deterministic_label": _classify_call_deterministic(norm),
                        "outcome_kind": "user_prompt",
                    })
                    candidates.append({
                        "source": "omp",
                        "session_hash": sh,
                        "row_key": f"omp-r-{sh}-{line_idx}",
                        "decision": "route",
                        "state": norm,
                        "deterministic_label": _classify_route_deterministic(norm),
                        "outcome_kind": "user_prompt",
                    })
                elif role == "assistant":
                    # Strictly ignore assistant text/thinking; cache ONLY toolCall input args.
                    content = msg.get("content")
                    if isinstance(content, list):
                        for part in content:
                            if isinstance(part, dict) and part.get("type") == "toolCall":
                                cid = str(part.get("id", ""))
                                name = str(part.get("name", ""))
                                args = part.get("arguments")
                                args_s = json.dumps(args, sort_keys=True) if isinstance(args, (dict, list)) else str(args or "")
                                if cid and len(args_s) <= 8000:
                                    pending_calls[cid] = (name, args_s)
                elif role == "toolResult":
                    cid = str(msg.get("toolCallId", ""))
                    tname = str(msg.get("toolName", ""))
                    is_err = bool(msg.get("isError", False))
                    err_text = _extract_text_from_content(msg.get("content")) if is_err else ""
                    call_info = pending_calls.pop(cid, (tname, ""))
                    c_name, c_args = call_info
                    raw_check = f"tool={c_name}\nargs={c_args}" + (f"\nerror={err_text}" if is_err else "")
                    if len(raw_check) > 10000:
                        drop_counts["oversized_input"] += 1
                        continue
                    secret_hit = detect_secret_reason(raw_check)
                    if secret_hit:
                        drop_counts[secret_hit] += 1
                        continue
                    err_streak = (err_streak + 1) if is_err else 0
                    if c_args:
                        perm_state = _truncate(normalize_private(f"tool={c_name} input={c_args}"), 600)
                        candidates.append({
                            "source": "omp",
                            "session_hash": sh,
                            "row_key": f"omp-p-{sh}-{line_idx}",
                            "decision": "permission",
                            "state": perm_state,
                            "deterministic_label": _classify_permission_deterministic(c_name, c_args),
                            "outcome_kind": "tool_input",
                        })
                    status_lbl = "error" if is_err else "completed"
                    loop_raw = f"tool={c_name} status={status_lbl} consecutive_errors={err_streak}"
                    if is_err and err_text:
                        loop_raw += f" error={err_text[:350]}"
                    loop_state = _truncate(normalize_private(loop_raw), 600)
                    candidates.append({
                        "source": "omp",
                        "session_hash": sh,
                        "row_key": f"omp-l-{sh}-{line_idx}",
                        "decision": "loop",
                        "state": loop_state,
                        "deterministic_label": _classify_loop_deterministic(is_err, err_text, err_streak),
                        "outcome_kind": f"tool_outcome:{status_lbl}",
                    })
    return candidates


def _dedupe(rows: list[dict[str, Any]], drop_counts: Counter[str]) -> list[dict[str, Any]]:
    seen: set[tuple[str, str]] = set()
    out: list[dict[str, Any]] = []
    for r in rows:
        key = (r["decision"], hashlib.sha256(r["state"].encode("utf-8")).hexdigest()[:16])
        if key in seen:
            drop_counts["duplicate_state"] += 1
            continue
        seen.add(key)
        out.append(r)
    return out


def _stratified_sample(rows: list[dict[str, Any]], target: int, seed: int) -> list[dict[str, Any]]:
    """Sample up to `target` rows balanced across decisions AND deterministic sub-labels."""
    by_dec: dict[str, list[dict[str, Any]]] = defaultdict(list)
    for r in rows:
        by_dec[r["decision"]].append(r)

    per_dec = max(1, target // len(DECISIONS))
    picked: list[dict[str, Any]] = []
    leftover: list[dict[str, Any]] = []
    for dec in DECISIONS:
        bucket = by_dec.get(dec, [])
        sub: dict[str, list[dict[str, Any]]] = defaultdict(list)
        for item in bucket:
            key_lbl = item["deterministic_label"] if item["deterministic_label"] is not None else "<unlabeled>"
            sub[key_lbl].append(item)
        for lbl in sub:
            sub[lbl].sort(
                key=lambda x: hashlib.sha256(f"{seed}:{x['row_key']}".encode("utf-8")).hexdigest()
            )
        # Round-robin across all sub-labels (keep unlabeled capped at ~50% when labeled diversity exists).
        lbl_keys = sorted(k for k in sub if k != "<unlabeled>")
        interleaved: list[dict[str, Any]] = []
        idx = 0
        while True:
            added = False
            for k in lbl_keys:
                if idx < len(sub[k]):
                    interleaved.append(sub[k][idx])
                    added = True
            if "<unlabeled>" in sub and idx < len(sub["<unlabeled>"]):
                interleaved.append(sub["<unlabeled>"][idx])
                added = True
            if not added:
                break
            idx += 1
        picked.extend(interleaved[:per_dec])
        leftover.extend(interleaved[per_dec:])
    if len(picked) < target and leftover:
        leftover.sort(key=lambda x: hashlib.sha256(f"{seed}:fill:{x['row_key']}".encode("utf-8")).hexdigest())
        picked.extend(leftover[: target - len(picked)])
    return picked[:target]


def _final_leak_scan(paths: list[str]) -> dict[str, int]:
    hits: Counter[str] = Counter()
    for p in paths:
        with open(p, encoding="utf-8") as f:
            text = f.read()
        for name, pat in SECRET_PATTERNS:
            if pat.search(text):
                hits[f"secret:{name}"] += 1
        for name, pat in LEAK_PATTERNS:
            if pat.search(text):
                hits[f"leak:{name}"] += 1
        for line in text.splitlines():
            # Skip markdown header lines or JSON metadata hashes; scan state text aggressively.
            s_hit = detect_secret_reason(line)
            if s_hit == "high_entropy_token":
                hits["leak:high_entropy_token"] += 1
    return dict(hits)


def _write_jsonl(path: str, rows: list[dict[str, Any]]) -> None:
    with open(path, "w", encoding="utf-8") as f:
        for i, r in enumerate(rows):
            out = {
                "id": f"{os.path.basename(path).split('.')[0]}-{i:04d}",
                "source": r["source"],
                "session_hash": r["session_hash"],
                "decision": r["decision"],
                "state": r["state"],
                "labels": list(DECISION_LABELS[r["decision"]]),
                "deterministic_label": r["deterministic_label"],
                "outcome_kind": r["outcome_kind"],
            }
            f.write(json.dumps(out, sort_keys=True) + "\n")


def _write_review_sheet(path: str, rows: list[dict[str, Any]]) -> None:
    lines = [
        "# Gold Review Sheet — Scrubbed Real Trace States (100 Stratified Rows)",
        "",
        "Session-disjoint held-out rows harvested from local `opencode` + `omp` traces.",
        "Zero secrets, zero assistant/provider text used as labels, private hosts/names/paths normalized.",
        "",
        "Check one label per row (or leave `deterministic_label` if verified).",
        "",
    ]
    by_dec: dict[str, list[tuple[int, dict[str, Any]]]] = defaultdict(list)
    for idx, r in enumerate(rows):
        by_dec[r["decision"]].append((idx, r))
    for dec in DECISIONS:
        lines.append(f"## Decision: `{dec}` ({len(by_dec[dec])} rows)")
        lines.append("")
        opts = " | ".join(f"[ ] `{lbl}`" for lbl in DECISION_LABELS[dec])
        for idx, r in by_dec[dec]:
            det = r["deterministic_label"] or "_none_"
            safe_state = r["state"].replace("\n", " ⏎ ")
            lines.append(f"### gold_review-{idx:04d} (`{r['source']}`, `{r['session_hash']}`, outcome=`{r['outcome_kind']}`)")
            lines.append(f"- **State:** {safe_state}")
            lines.append(f"- **Deterministic label:** `{det}`")
            lines.append(f"- **Human label:** {opts}")
            lines.append("")
    with open(path, "w", encoding="utf-8") as f:
        f.write("\n".join(lines))


def main() -> int:
    ap = argparse.ArgumentParser(description="Fail-closed local trace harvester/scrubber for Pyra")
    ap.add_argument("--opencode-db", default=os.path.expanduser("~/.local/share/opencode/opencode.db"))
    ap.add_argument("--omp-glob", default=os.path.expanduser("~/.omp/agent/sessions/**/*.jsonl"))
    ap.add_argument("--out-dir", default="/tmp/pyra-real-traces")
    ap.add_argument("--train-target", type=int, default=3200)
    ap.add_argument("--val-target", type=int, default=300)
    ap.add_argument("--gold-target", type=int, default=100)
    ap.add_argument("--seed", type=int, default=20261226)
    ap.add_argument("--private-hosts", default=os.environ.get("PYRA_PRIVATE_HOSTS", ""))
    ap.add_argument("--private-names", default=os.environ.get("PYRA_PRIVATE_NAMES", ""))
    ap.add_argument("--private-vaults", default=os.environ.get("PYRA_PRIVATE_VAULTS", ""))
    args = ap.parse_args()

    configure_private_terms(
        args.private_hosts.split(","),
        args.private_names.split(","),
        args.private_vaults.split(","),
    )
    out_dir = os.path.realpath(args.out_dir)
    if os.path.exists(os.path.join(out_dir, ".git")):
        raise RuntimeError(f"refusing to write harvested traces inside a git repo: {out_dir}")
    os.makedirs(out_dir, exist_ok=True)

    drop_counts: Counter[str] = Counter()
    raw_oc = _extract_opencode(args.opencode_db, drop_counts)
    raw_omp = _extract_omp(args.omp_glob, drop_counts)
    cleaned: list[dict[str, Any]] = []
    for r in raw_oc + raw_omp:
        sec = detect_secret_reason(r["state"])
        if sec:
            drop_counts[f"post_norm_{sec}"] += 1
            continue
        leak_hit = False
        for lname, lpat in LEAK_PATTERNS:
            if lpat.search(r["state"]):
                drop_counts[f"post_norm_leak:{lname}"] += 1
                leak_hit = True
                break
        if leak_hit:
            continue
        cleaned.append(r)
    deduped = _dedupe(cleaned, drop_counts)

    # Strict session-ID split (disjoint hashed sessions!)
    all_sessions = sorted({r["session_hash"] for r in deduped})
    all_sessions.sort(key=lambda s: hashlib.sha256(f"{args.seed}:sess:{s}".encode("utf-8")).hexdigest())
    n_sess = len(all_sessions)
    n_gold_s = max(1, int(round(n_sess * 0.14)))
    n_val_s = max(1, int(round(n_sess * 0.14)))
    gold_sess = set(all_sessions[:n_gold_s])
    val_sess = set(all_sessions[n_gold_s : n_gold_s + n_val_s])
    train_sess = set(all_sessions[n_gold_s + n_val_s :])
    assert not (gold_sess & val_sess) and not (gold_sess & train_sess) and not (val_sess & train_sess)

    train_pool = [r for r in deduped if r["session_hash"] in train_sess]
    val_pool = [r for r in deduped if r["session_hash"] in val_sess]
    gold_pool = [r for r in deduped if r["session_hash"] in gold_sess]

    train_rows = _stratified_sample(train_pool, args.train_target, args.seed + 1)
    val_rows = _stratified_sample(val_pool, args.val_target, args.seed + 2)
    gold_rows = _stratified_sample(gold_pool, args.gold_target, args.seed + 3)

    train_path = os.path.join(out_dir, "train_states.jsonl")
    val_path = os.path.join(out_dir, "val_states.jsonl")
    gold_path = os.path.join(out_dir, "gold_review.jsonl")
    sheet_path = os.path.join(out_dir, "gold_review_sheet.md")
    report_path = os.path.join(out_dir, "harvest_report.json")

    _write_jsonl(train_path, train_rows)
    _write_jsonl(val_path, val_rows)
    _write_jsonl(gold_path, gold_rows)
    _write_review_sheet(sheet_path, gold_rows)

    leaks = _final_leak_scan([train_path, val_path, gold_path, sheet_path])
    if leaks:
        for p in (train_path, val_path, gold_path, sheet_path):
            if os.path.exists(p):
                os.unlink(p)
        raise RuntimeError(f"FAIL-CLOSED: residual leaks detected after scrub: {leaks}")

    def _stats(rows: list[dict[str, Any]]) -> dict[str, Any]:
        return {
            "total": len(rows),
            "by_decision": dict(sorted(Counter(r["decision"] for r in rows).items())),
            "by_source": dict(sorted(Counter(r["source"] for r in rows).items())),
            "deterministic_labeled": sum(1 for r in rows if r["deterministic_label"] is not None),
            "unique_sessions": len({r["session_hash"] for r in rows}),
        }

    report = {
        "schema": "pyra.harvest_report/1",
        "raw_extracted": {"opencode": len(raw_oc), "omp": len(raw_omp)},
        "deduped_total": len(deduped),
        "drop_reasons": dict(sorted(drop_counts.items())),
        "sessions_total": n_sess,
        "session_splits": {
            "train": len(train_sess),
            "val": len(val_sess),
            "gold": len(gold_sess),
            "disjoint_verified": True,
        },
        "splits": {
            "train_states": _stats(train_rows),
            "val_states": _stats(val_rows),
            "gold_review": _stats(gold_rows),
        },
        "final_leak_scan_hits": leaks,
        "zero_leaks_verified": True,
        "assistant_text_used_as_labels": False,
    }
    with open(report_path, "w", encoding="utf-8") as f:
        json.dump(report, f, indent=2, sort_keys=True)
        f.write("\n")
    print(json.dumps(report, indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    sys.exit(main())
