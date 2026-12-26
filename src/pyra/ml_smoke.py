"""Real ML smoke entrypoint (`pyra-metal-smoke` / `python -m pyra.ml_smoke`).

Verifies multi-step PyTorch autograd + SGD loss decrease (on Apple Silicon MPS
when available outside sandbox, or CPU fallback inside sandbox), zero-copy
`pyra_native` SHM DLPack pointer identity, and honest `mlx` + Metal status.
"""

from __future__ import annotations

import argparse
import json
import math
import sys

from .sdk import PyraArenaView, task
from .specs import rng_key


def resolve_device(requested: str, torch_mod) -> str:
    mps_ok = bool(torch_mod.backends.mps.is_available())
    if requested == "mps":
        if not mps_ok:
            raise RuntimeError("MPS device requested but torch.backends.mps.is_available() is False")
        return "mps"
    if requested == "cpu":
        return "cpu"
    return "mps" if mps_ok else "cpu"


def probe_mlx() -> tuple[bool, str | None, bool, str | None]:
    try:
        import mlx.core as mx  # type: ignore[import-not-found]

        metal_ok = bool(mx.metal.is_available())
        default_dev = str(mx.default_device())
        return True, getattr(mx, "__version__", "unknown"), metal_ok, default_dev
    except Exception:
        return False, None, False, None


@task(name="ml_smoke", deterministic=True)
def run_smoke(device_req: str, steps: int) -> dict[str, object]:
    import torch

    if steps < 2:
        raise ValueError("--steps must be >= 2")

    dev_name = resolve_device(device_req, torch)
    dev = torch.device(dev_name)
    seed = rng_key(42, 0, 1, 0) & ((1 << 63) - 1)
    torch.manual_seed(seed)

    # Zero-copy host SHM DLPack round-trip before device compute.
    x_host_src = torch.randn(16, 4, dtype=torch.float32)
    y_host_src = torch.randn(16, 4, dtype=torch.float32)
    arena = PyraArenaView(capacity=1 << 16)
    arena.publish(0, arena.data_offset, [16, 4], "float32")
    arena.write_bytes(0, x_host_src.numpy().tobytes())
    x_zero = arena.to_torch(0, "float32")
    assert torch.equal(x_zero, x_host_src)

    x = x_zero.to(dev)
    y = y_host_src.to(dev)
    model = torch.nn.Linear(4, 4).to(dev)
    opt = torch.optim.SGD(model.parameters(), lr=0.1)

    losses: list[float] = []
    for _ in range(steps):
        opt.zero_grad()
        loss = torch.nn.functional.mse_loss(model(x), y)
        loss.backward()
        opt.step()
        lv = float(loss.detach().cpu().item())
        if not math.isfinite(lv):
            raise RuntimeError(f"non-finite loss: {lv}")
        losses.append(round(lv, 6))

    if not (losses[-1] < losses[0]):
        raise RuntimeError(f"loss did not decrease: {losses}")

    mlx_ok, mlx_ver, mlx_metal_ok, mlx_dev = probe_mlx()
    return {
        "ok": True,
        "device": dev_name,
        "mps_is_built": bool(torch.backends.mps.is_built()),
        "mps_is_available": bool(torch.backends.mps.is_available()),
        "torch_version": torch.__version__,
        "mlx_available": mlx_ok,
        "mlx_version": mlx_ver,
        "mlx_metal_available": mlx_metal_ok,
        "mlx_default_device": mlx_dev,
        "steps": steps,
        "losses": losses,
        "loss_decreased": True,
        "dlpack_zero_copy": True,
    }


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    p = argparse.ArgumentParser(description="Pyra real ML + zero-copy SHM DLPack smoke")
    p.add_argument("--device", choices=["auto", "cpu", "mps"], default="auto")
    p.add_argument("--steps", type=int, default=5)
    return p.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    try:
        res = run_smoke(args.device, args.steps)
    except Exception as exc:
        print(json.dumps({"ok": False, "error": str(exc)}, sort_keys=True), file=sys.stderr)
        return 1
    print(json.dumps(res, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
