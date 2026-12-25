"""`@pyra.*` SDK decorators and zero-copy `PyraArenaView` over `pyra_native`.

Strictly honors Plane 5 boundaries: zero `multiprocessing`, zero `pickle`,
and zero `asyncio` socket servers.
"""

from __future__ import annotations

from dataclasses import dataclass
from typing import Any, Callable, TypeVar

F = TypeVar("F", bound=Callable[..., Any])


@dataclass(frozen=True)
class TaskMeta:
    name: str
    deterministic: bool = True


@dataclass(frozen=True)
class KernelMeta:
    module: str
    datum_header: str


def task(
    name: str | None = None,
    *,
    deterministic: bool = True,
) -> Callable[[F], F]:
    """Register metadata on a pure Pyra compute task function."""

    def decorator(fn: F) -> F:
        meta = TaskMeta(name=name or fn.__name__, deterministic=deterministic)
        setattr(fn, "__pyra_task__", meta)
        return fn

    return decorator


def rlvr_kernel(
    *,
    module: str,
    datum_header: str,
) -> Callable[[F], F]:
    """Register Carat datum contract metadata on an RLVR kernel candidate."""

    def decorator(fn: F) -> F:
        meta = KernelMeta(module=module, datum_header=datum_header)
        setattr(fn, "__pyra_kernel__", meta)
        return fn

    return decorator


class PyraArenaView:
    """Thin typed wrapper over `pyra_native.PyraArena` for zero-copy DLPack tensors."""

    def __init__(self, capacity: int = 1 << 20, arena: Any | None = None) -> None:
        if arena is None:
            import pyra_native

            arena = pyra_native.PyraArena(capacity)
        self._arena = arena

    @property
    def capacity(self) -> int:
        return int(self._arena.capacity)

    @property
    def data_offset(self) -> int:
        return int(self._arena.data_offset)

    @property
    def fd(self) -> int:
        return int(self._arena.fd)

    def publish(self, slot: int, offset: int, shape: list[int], dtype: str) -> int:
        return int(self._arena.publish(slot, offset, shape, dtype))

    def epoch(self, slot: int) -> int:
        return int(self._arena.epoch(slot))

    def check_epoch(self, slot: int, epoch: int) -> None:
        self._arena.check_epoch(slot, epoch)

    def write_bytes(self, slot: int, data: bytes) -> int:
        return int(self._arena.write_bytes(slot, data))

    def read_bytes(self, slot: int) -> bytes:
        return bytes(self._arena.read_bytes(slot))

    def view(self, slot: int, dtype: str) -> Any:
        """Return a zero-copy `PyraTensorView` for explicit `dtype` matching slot."""
        return self._arena.view(slot, dtype)

    def to_torch(self, slot: int, dtype: str) -> Any:
        """Export published slot zero-copy via `torch.from_dlpack`, verifying pointer identity."""
        import torch

        v = self.view(slot, dtype)
        tensor = torch.from_dlpack(v)
        if tensor.data_ptr() != v.data_ptr():
            raise RuntimeError("DLPack import was not zero-copy")
        return tensor
