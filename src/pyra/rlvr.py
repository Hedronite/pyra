"""Single-node RLVR policy-gradient compute worker over zero-copy SHM DLPack.

Seeds deterministically from `PyraSpecs.RngTree.rngKey`, runs a real PyTorch
REINFORCE update weighted by verified oracle rewards, and commits the episode
over Pyra's 32-byte BE `AF_UNIX` `SOCK_STREAM` doorbell protocol.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import math
import socket
import struct
import sys

from .sdk import PyraArenaView, task
from .specs import rng_key

FRAME_STRUCT = struct.Struct("!BBHQII12s")
FRAME_SIZE = FRAME_STRUCT.size
OP_SUBMIT_BATCH = 0x04
OP_ACK = 0x05


def _recv_exact(sock: socket.socket, n: int) -> bytes:
    buf = bytearray()
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise EOFError(f"unexpected EOF after {len(buf)}/{n} bytes")
        buf.extend(chunk)
    return bytes(buf)


@task(name="rlvr_reinforce_step", deterministic=True)
def run_reinforce_step(rewards: list[float], seed_step: int) -> dict[str, object]:
    import torch

    if not rewards:
        raise ValueError("rewards must be non-empty")

    seed = rng_key(42, seed_step, 1, 0) & ((1 << 63) - 1)
    torch.manual_seed(seed)

    batch = len(rewards)
    feat_dim = 4
    obs = torch.randn(batch, feat_dim, dtype=torch.float32)

    arena = PyraArenaView(capacity=1 << 16)
    arena.publish(0, arena.data_offset, [batch, feat_dim], "float32")
    arena.write_bytes(0, obs.numpy().tobytes())
    x = arena.to_torch(0, "float32")

    policy = torch.nn.Linear(feat_dim, 2)
    w_before = policy.weight.detach().clone()
    opt = torch.optim.SGD(policy.parameters(), lr=0.05)

    reward_t = torch.tensor(rewards, dtype=torch.float32)
    baseline = reward_t.mean()
    adv = reward_t - baseline if batch > 1 and float(reward_t.std(unbiased=False)) > 0.0 else reward_t

    actions = torch.tensor([1 if r > 0.0 else 0 for r in rewards], dtype=torch.long)
    logits = policy(x)
    log_probs = torch.nn.functional.log_softmax(logits, dim=-1)
    chosen_lp = log_probs.gather(1, actions.unsqueeze(1)).squeeze(1)
    loss = -(chosen_lp * adv).mean()

    opt.zero_grad()
    loss.backward()
    opt.step()

    loss_val = float(loss.detach().item())
    if not math.isfinite(loss_val):
        raise RuntimeError(f"non-finite RLVR loss: {loss_val}")
    delta_norm = float((policy.weight.detach() - w_before).norm().item())
    if delta_norm <= 0.0:
        raise RuntimeError("RLVR optimizer step produced zero weight update")

    return {
        "seed": str(seed),
        "batch": batch,
        "loss": round(loss_val, 6),
        "weight_delta_norm": round(delta_norm, 6),
        "dlpack_zero_copy": True,
    }


def submit_doorbell(
    sock_path: str,
    epoch: int,
    cursor: int,
    worker_id: int,
    trace_seed: str,
) -> dict[str, object]:
    trace_id = hashlib.sha256(trace_seed.encode("utf-8")).digest()[:12]
    frame = FRAME_STRUCT.pack(
        OP_SUBMIT_BATCH,
        worker_id,
        0,
        epoch,
        cursor % 16,
        cursor,
        trace_id,
    )
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
        s.settimeout(5.0)
        s.connect(sock_path)
        s.sendall(frame)
        reply = _recv_exact(s, FRAME_SIZE)
    op, _wid, _flags, r_ep, committed, next_cursor, digest = FRAME_STRUCT.unpack(reply)
    if op != OP_ACK or r_ep != epoch:
        raise RuntimeError(
            f"OP_SUBMIT_BATCH rejected: op={op:#x} reply_epoch={r_ep} expected={epoch}"
        )
    return {
        "committed": committed,
        "next_cursor": next_cursor,
        "digest_hex": digest.hex(),
        "epoch": r_ep,
    }


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    p = argparse.ArgumentParser(description="Pyra single-node RLVR compute worker")
    p.add_argument("--rewards", required=True, help="Comma-separated float rewards")
    p.add_argument("--socket", required=True, help="pyra-spine AF_UNIX SOCK_STREAM socket")
    p.add_argument("--epoch", required=True, type=int, help="Active ring epoch")
    p.add_argument("--cursor", default=0, type=int, help="Batch cursor to commit")
    p.add_argument("--seed-step", default=0, type=int, help="RngTree step index")
    p.add_argument("--worker-id", default=1, type=int, help="Worker ID (1..255)")
    return p.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    if not (1 <= args.worker_id <= 255):
        print(f"invalid --worker-id: {args.worker_id}", file=sys.stderr)
        return 2
    rewards = [float(x.strip()) for x in args.rewards.split(",") if x.strip()]
    step_info = run_reinforce_step(rewards, args.seed_step)
    trace_seed = f"pyra-rlvr-v1:{args.cursor}:{step_info['seed']}:{step_info['loss']:.6f}"
    ack = submit_doorbell(args.socket, args.epoch, args.cursor, args.worker_id, trace_seed)
    out = {"ok": True, **step_info, **ack}
    print(json.dumps(out, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
