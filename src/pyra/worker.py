"""Deterministic CPU batch worker speaking Pyra's 32-byte BE UDS doorbell protocol.

Pure Python stdlib only — zero external dependencies, zero edits to pyproject.toml or uv.lock.
"""

from __future__ import annotations

import argparse
import hashlib
import os
import socket
import struct
import sys
import tempfile
import time

FRAME_STRUCT = struct.Struct("!BBHQII12s")
FRAME_SIZE = FRAME_STRUCT.size

OP_SUBMIT_BATCH = 0x04
OP_ACK = 0x05


def batch_trace_id(cursor: int) -> bytes:
    """Deterministic 96-bit batch digest prefix for a given cursor."""
    return hashlib.sha256(f"pyra-batch-v1:{cursor}".encode("utf-8")).digest()[:12]


def write_ready_file(path: str, pid: int) -> None:
    """Atomically write PID to ready-file via temp file in the same directory + os.replace."""
    parent = os.path.dirname(os.path.abspath(path))
    os.makedirs(parent, exist_ok=True)
    fd, tmp_path = tempfile.mkstemp(prefix=".pyra-ready-", dir=parent)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(f"{pid}\n")
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp_path, path)
    except Exception:
        try:
            os.unlink(tmp_path)
        except OSError:
            pass
        raise


def recv_exact(sock: socket.socket, n: int) -> bytes:
    buf = bytearray()
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise EOFError(f"unexpected EOF after {len(buf)}/{n} bytes")
        buf.extend(chunk)
    return bytes(buf)


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Pyra deterministic CPU batch worker")
    parser.add_argument("--socket", required=True, help="AF_UNIX SOCK_STREAM doorbell socket path")
    parser.add_argument("--epoch", required=True, type=int, help="Active ring epoch")
    parser.add_argument("--cursor", default=0, type=int, help="Starting batch cursor")
    parser.add_argument("--total-batches", required=True, type=int, help="Total batch count")
    parser.add_argument("--worker-id", default=1, type=int, help="Worker ID (1..255)")
    parser.add_argument("--pause-on-cursor", default=None, type=int, help="Cursor to pause before")
    parser.add_argument("--pause-ms", default=3000, type=int, help="Pause duration in milliseconds")
    parser.add_argument("--ready-file", default=None, help="Atomic PID file written before pause")
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    if not (1 <= args.worker_id <= 255):
        print(f"worker-id must be in 1..255, got {args.worker_id}", file=sys.stderr)
        return 2
    if args.cursor < 0 or args.total_batches < 0 or args.cursor > args.total_batches:
        print("invalid cursor/total-batches range", file=sys.stderr)
        return 2

    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
        sock.connect(args.socket)
        for cursor in range(args.cursor, args.total_batches):
            if args.pause_on_cursor is not None and cursor == args.pause_on_cursor:
                if args.ready_file:
                    write_ready_file(args.ready_file, os.getpid())
                time.sleep(max(0, args.pause_ms) / 1000.0)

            trace_id = batch_trace_id(cursor)
            frame = FRAME_STRUCT.pack(
                OP_SUBMIT_BATCH,
                args.worker_id,
                0,
                args.epoch,
                cursor % 16,
                cursor,
                trace_id,
            )
            sock.sendall(frame)
            reply = recv_exact(sock, FRAME_SIZE)
            op, _wid, _flags, r_epoch, _committed, _next_cursor, _digest = FRAME_STRUCT.unpack(reply)
            if op != OP_ACK or r_epoch != args.epoch:
                print(
                    f"batch cursor={cursor} rejected: op={op:#x} reply_epoch={r_epoch} expected={args.epoch}",
                    file=sys.stderr,
                )
                return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
