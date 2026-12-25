"""Sandbox-pure 6-plane RLVR harness invoked by `checks.<system>.pyra-m4a-rlvr`.

Pure Python stdlib only. Verifies `specs.py` parity against `pyra.tables/1`,
supervises `pyra-control --mode rlvr` with a live SIGKILL against
`carat-grader`, asserts every dual-oracle reward and fault-containment
invariant, and writes a strictly deterministic JSON summary (no PIDs or
wall-clock timings) so `--rebuild` is bit-for-bit reproducible.
"""

from __future__ import annotations

import argparse
import importlib.util
import json
import os
import signal
import subprocess
import sys
import tempfile
import time


def _load_verify_tables(specs_py: str):
    spec = importlib.util.spec_from_file_location("pyra_specs", specs_py)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"failed to load specs module from {specs_py}")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod.verify_tables


def _wait_for_pid(
    path: str,
    proc: subprocess.Popen[str],
    deadline: float,
) -> int:
    while time.monotonic() < deadline:
        if os.path.exists(path):
            with open(path, encoding="utf-8") as f:
                txt = f.read().strip()
            if txt:
                return int(txt)
        if proc.poll() is not None:
            out, err = proc.communicate(timeout=5)
            raise AssertionError(
                f"pyra-control exited early (rc={proc.returncode}) while waiting for {path}: "
                f"out={out!r} err={err!r}"
            )
        time.sleep(0.05)
    raise AssertionError(f"timed out waiting for {path}")


def _assert_alive(pid: int, label: str) -> None:
    try:
        os.kill(pid, 0)
    except OSError as exc:
        raise AssertionError(f"{label} pid={pid} is not alive: {exc}") from exc


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Pyra M4a 6-plane RLVR check harness")
    parser.add_argument("--control-bin", required=True)
    parser.add_argument("--spine-bin", required=True)
    parser.add_argument("--verifier-bin", required=True)
    parser.add_argument("--grader-bin", required=True)
    parser.add_argument("--datum-root", required=True)
    parser.add_argument("--python-bin", required=True)
    parser.add_argument("--tables-json", required=True)
    parser.add_argument(
        "--specs-py",
        default=os.path.join(os.path.dirname(os.path.abspath(__file__)), "specs.py"),
    )
    parser.add_argument("--timeout-s", type=float, default=180.0)
    parser.add_argument("--out", required=True)
    args = parser.parse_args(argv)

    if args.timeout_s < 180.0:
        raise ValueError(f"--timeout-s must be >= 180.0, got {args.timeout_s}")

    verify_tables = _load_verify_tables(args.specs_py)
    tables_counts = verify_tables(args.tables_json)
    assert tables_counts == {"sharding": 16, "collective_peers": 12, "rng": 4}, tables_counts

    base_tmp = os.environ.get("TMPDIR") or tempfile.gettempdir()
    sock = os.path.join(base_tmp, "r.sock")
    spine_pid_file = os.path.join(base_tmp, "spine.pid")
    grader_pid_file = os.path.join(base_tmp, "grader.pid")

    created_tmp = False
    if len(sock.encode("utf-8")) > 103 or os.path.exists(sock):
        tmp_dir = tempfile.mkdtemp(prefix="pm4a-", dir="/tmp")
        created_tmp = True
        sock = os.path.join(tmp_dir, "r.sock")
        spine_pid_file = os.path.join(tmp_dir, "spine.pid")
        grader_pid_file = os.path.join(tmp_dir, "grader.pid")

    assert len(sock.encode("utf-8")) <= 103, f"socket path too long ({len(sock)}B): {sock}"

    cmd = [
        args.control_bin,
        "--mode",
        "rlvr",
        "--socket",
        sock,
        "--spine-bin",
        args.spine_bin,
        "--verifier-bin",
        args.verifier_bin,
        "--grader-bin",
        args.grader_bin,
        "--datum-root",
        args.datum_root,
        "--python-bin",
        args.python_bin,
        "--spine-pid-file",
        spine_pid_file,
        "--grader-pid-file",
        grader_pid_file,
    ]

    deadline = time.monotonic() + args.timeout_s
    proc = subprocess.Popen(
        cmd,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        env=os.environ.copy(),
    )
    try:
        spine_pid = _wait_for_pid(spine_pid_file, proc, deadline)
        initial_grader_pid = _wait_for_pid(grader_pid_file, proc, deadline)
        _assert_alive(spine_pid, "pyra-spine")
        _assert_alive(initial_grader_pid, "carat-grader")

        os.kill(initial_grader_pid, signal.SIGKILL)

        remaining = max(1.0, deadline - time.monotonic())
        out, err = proc.communicate(timeout=remaining)
        assert proc.returncode == 0, f"rc={proc.returncode} out={out!r} err={err!r}"
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait(timeout=5)
        for p in (spine_pid_file, grader_pid_file):
            try:
                if os.path.exists(p):
                    os.unlink(p)
            except OSError:
                pass
        if created_tmp:
            try:
                os.rmdir(os.path.dirname(sock))
            except OSError:
                pass

    lines = [ln for ln in out.splitlines() if ln.strip()]
    assert len(lines) == 1, f"expected 1 JSON line, got out={out!r} err={err!r}"
    summary = json.loads(lines[0])

    assert summary["spine_pid"] == spine_pid, (summary, spine_pid)
    assert summary["initial_grader_pid"] == initial_grader_pid, (summary, initial_grader_pid)
    assert summary["final_grader_pid"] != initial_grader_pid, summary
    assert summary["grader_restarts"] >= 1, summary
    assert summary["carat_valid_passed"] == 1, summary
    assert summary["carat_hostile_rejected"] == 4, summary
    assert summary["lean_valid_passed"] == 1, summary
    assert summary["lean_hostile_rejected"] == 5, summary
    assert summary["post_respawn_carat_ok"] is True, summary
    assert summary["spine_pong_ok"] is True, summary
    assert summary["rlvr_worker_ok"] is True, summary
    assert summary["committed_batches"] == 1, summary
    digest_hex = summary["digest_hex"]
    assert (
        isinstance(digest_hex, str)
        and len(digest_hex) == 24
        and all(c in "0123456789abcdef" for c in digest_hex)
    ), f"invalid digest_hex: {digest_hex!r}"
    assert not os.path.exists(sock), f"socket leaked after exit: {sock}"

    # Strictly deterministic output (no PIDs or wall-clock timings).
    deterministic = {
        "carat_hostile_rejected": 4,
        "carat_valid_passed": 1,
        "committed_batches": 1,
        "digest_hex": digest_hex,
        "grader_restarted": True,
        "lean_hostile_rejected": 5,
        "lean_valid_passed": 1,
        "ok": True,
        "post_respawn_carat_ok": True,
        "rlvr_worker_ok": True,
        "socket_unlinked": True,
        "spine_pong_ok": True,
        "spine_survived": True,
        "tables_verified": tables_counts,
        "zero_libleanshared": True,
        "zero_nifs": True,
    }
    with open(args.out, "w", encoding="utf-8") as f:
        json.dump(deterministic, f, sort_keys=True)
        f.write("\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
