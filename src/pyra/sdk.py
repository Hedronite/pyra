"""`@pyra.*` SDK decorators, zero-copy `PyraArenaView`, and `PyraDoorbellClient`.

Strictly honors Plane 5 boundaries: zero `multiprocessing`, zero `pickle`,
and zero `asyncio` socket servers.
"""

from __future__ import annotations

import hashlib
import os
import socket
import struct
from dataclasses import dataclass
from typing import Any, Callable, TypeVar

F = TypeVar("F", bound=Callable[..., Any])

FRAME_STRUCT = struct.Struct("!BBHQII12s")
FRAME_SIZE = FRAME_STRUCT.size
TRACE_ID_LEN = 12

OP_PING = 0x01
OP_PONG = 0x02
OP_FENCE_EPOCH = 0x03
OP_SUBMIT_BATCH = 0x04
OP_ACK = 0x05
OP_ERR_STALE_EPOCH = 0x06
OP_ERR_INVALID = 0x07
OP_QUERY_COMMITTED = 0x08


class DoorbellError(RuntimeError):
    """Raised when `pyra-spine` returns an error or invalid doorbell reply."""


class StaleEpochError(DoorbellError):
    """Raised when `pyra-spine` rejects a batch with `OP_ERR_STALE_EPOCH` (`0x06`)."""

    def __init__(self, sent_epoch: int, active_epoch: int) -> None:
        self.sent_epoch = int(sent_epoch)
        self.active_epoch = int(active_epoch)
        super().__init__(
            f"stale epoch rejected by pyra-spine: sent={self.sent_epoch}, active={self.active_epoch}"
        )


@dataclass(frozen=True)
class DoorbellAck:
    """Decoded 32-byte BE `pyra-spine` reply frame.

    Note: for `OP_SUBMIT_BATCH` / `OP_FENCE_EPOCH` / `OP_QUERY_COMMITTED`,
    `next_cursor` is the spine's *next expected* cursor (`last_committed + 1`),
    and `committed_count` is carried in the `slot_idx` field of `OP_ACK`.
    """

    op: int
    worker_id: int
    flags: int
    epoch: int
    committed_count: int
    next_cursor: int
    digest: bytes

    @property
    def digest_hex(self) -> str:
        return self.digest.hex()


def _recv_exact(sock: socket.socket, n: int) -> bytes:
    buf = bytearray()
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise EOFError(f"unexpected EOF after {len(buf)}/{n} bytes")
        buf.extend(chunk)
    return bytes(buf)


class PyraDoorbellClient:
    """Pure-stdlib 32-byte BE `AF_UNIX` `SOCK_STREAM` client for `pyra-spine`.

    Cursor semantics: `submit_batch(epoch, cursor)` submits batch `cursor`
    (starting at `0`) and receives `DoorbellAck.next_cursor == cursor + 1`
    from `pyra-spine` (idempotent if `cursor < next_cursor`).
    """

    def __init__(
        self,
        socket_path: str | os.PathLike[str],
        *,
        worker_id: int = 1,
        timeout_s: float = 10.0,
    ) -> None:
        self.socket_path = os.fspath(socket_path)
        self.worker_id = int(worker_id)
        if not (0 <= self.worker_id <= 255):
            raise ValueError(f"worker_id must be in 0..255, got {self.worker_id}")
        self.timeout_s = float(timeout_s)

    def _exchange(
        self,
        op: int,
        *,
        worker_id: int | None = None,
        epoch: int = 0,
        slot_idx: int = 0,
        cursor: int = 0,
        trace_id: bytes = b"\x00" * TRACE_ID_LEN,
    ) -> DoorbellAck:
        if len(trace_id) != TRACE_ID_LEN:
            raise ValueError(f"trace_id must be exactly {TRACE_ID_LEN} bytes")
        wid = self.worker_id if worker_id is None else int(worker_id)
        payload = FRAME_STRUCT.pack(op, wid, 0, epoch, slot_idx, cursor, trace_id)
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
            s.settimeout(self.timeout_s)
            s.connect(self.socket_path)
            s.sendall(payload)
            rep = FRAME_STRUCT.unpack(_recv_exact(s, FRAME_SIZE))
        return DoorbellAck(
            op=rep[0],
            worker_id=rep[1],
            flags=rep[2],
            epoch=rep[3],
            committed_count=rep[4],
            next_cursor=rep[5],
            digest=rep[6],
        )

    def ping(self) -> DoorbellAck:
        """Send `OP_PING` (`0x01`) and return `OP_PONG` (`0x02`) reply with active `epoch`."""
        ack = self._exchange(OP_PING)
        if ack.op != OP_PONG:
            raise DoorbellError(f"expected OP_PONG (0x02), got 0x{ack.op:02x}")
        return ack

    def fence_epoch(self) -> DoorbellAck:
        """Send supervisor `OP_FENCE_EPOCH` (`0x03`, `worker_id=0`) bumping epoch by 1."""
        ack = self._exchange(OP_FENCE_EPOCH, worker_id=0)
        if ack.op != OP_ACK:
            raise DoorbellError(f"OP_FENCE_EPOCH failed with op=0x{ack.op:02x}")
        return ack

    def query_committed(self) -> DoorbellAck:
        """Send `OP_QUERY_COMMITTED` (`0x08`) returning count, `next_cursor`, and rolling digest."""
        ack = self._exchange(OP_QUERY_COMMITTED)
        if ack.op != OP_ACK:
            raise DoorbellError(f"OP_QUERY_COMMITTED failed with op=0x{ack.op:02x}")
        return ack

    def submit_batch(
        self,
        *,
        epoch: int,
        cursor: int,
        slot_idx: int | None = None,
        trace_id: bytes | None = None,
        trace_tag: str = "pyra-batch-v1",
    ) -> DoorbellAck:
        """Submit batch `cursor` under `epoch`.

        Raises `StaleEpochError` when `pyra-spine` returns `OP_ERR_STALE_EPOCH` (`0x06`).
        On success, returns `DoorbellAck` where `ack.next_cursor` is the next expected
        cursor (`cursor + 1` for a newly committed batch).
        """
        if trace_id is None:
            trace_id = hashlib.sha256(
                f"{trace_tag}:{int(epoch)}:{int(cursor)}".encode("utf-8")
            ).digest()[:TRACE_ID_LEN]
        slot = (int(cursor) % 16) if slot_idx is None else int(slot_idx)
        ack = self._exchange(
            OP_SUBMIT_BATCH,
            epoch=int(epoch),
            slot_idx=slot,
            cursor=int(cursor),
            trace_id=trace_id,
        )
        if ack.op == OP_ERR_STALE_EPOCH:
            raise StaleEpochError(int(epoch), ack.epoch)
        if ack.op != OP_ACK:
            raise DoorbellError(
                f"OP_SUBMIT_BATCH failed: op=0x{ack.op:02x} epoch={ack.epoch} next_cursor={ack.next_cursor}"
            )
        return ack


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
