"""Zero-copy DLPack over Pyra's shared-memory arena, checked against torch.

Every assertion here is about identity, not equality of values: the tensor a
consumer gets must read the writer's pages, and mutating those pages must be
visible without anything being copied.
"""

import gc
import socket

import pytest
import torch
import pyra_native


def arena_pair(capacity):
    """A writer arena and a reader that mapped the same pages over SCM_RIGHTS."""
    writer = pyra_native.PyraArena(capacity)
    a, b = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
    writer.send_fd(a.fileno())
    reader = pyra_native.PyraArena.recv_fd(b.fileno(), writer.capacity)
    return writer, reader, a, b


def publish(writer, shape, dtype, values=None):
    offset = writer.data_offset
    epoch = writer.publish(0, offset, shape, dtype)
    if values is not None:
        writer.write_bytes(0, values)
    return epoch


def test_float32_tensor_is_zero_copy_and_live():
    writer, reader, a, b = arena_pair(1 << 16)
    shape = [4, 8]
    raw = torch.arange(32, dtype=torch.float32).numpy().tobytes()
    publish(writer, shape, "float32", raw)

    view = reader.view(0, "float32")
    t = torch.from_dlpack(view)

    assert tuple(t.shape) == (4, 8)
    assert t.dtype == torch.float32
    # The consumer's storage is the mapping, not a copy of it.
    assert t.data_ptr() == view.data_ptr()
    assert float(t.sum()) == float(sum(range(32)))

    # A write through the writer's arena shows up in the live tensor.
    writer.write_bytes(0, torch.tensor([[4242.0] * 8] * 4, dtype=torch.float32).numpy().tobytes())
    assert float(t[0, 0]) == 4242.0
    assert float(t[3, 7]) == 4242.0

    a.close()
    b.close()


def test_int64_tensor_is_zero_copy_and_live():
    writer, reader, a, b = arena_pair(1 << 16)
    values = torch.arange(-16, 16, dtype=torch.int64).reshape(4, 8)
    publish(writer, [4, 8], "int64", values.numpy().tobytes())

    view = reader.view(0, "int64")
    t = torch.from_dlpack(view)
    assert t.dtype == torch.int64
    assert tuple(t.shape) == (4, 8)
    assert t.data_ptr() == view.data_ptr()
    assert torch.equal(t, values)

    writer.write_bytes(0, torch.full((4, 8), -7, dtype=torch.int64).numpy().tobytes())
    assert int(t[0, 0]) == -7 and int(t[3, 7]) == -7

    a.close()
    b.close()


def test_the_tensor_outlives_every_python_handle():
    writer, reader, a, b = arena_pair(1 << 16)
    publish(writer, [2, 2], "float32", torch.ones(2, 2).numpy().tobytes())
    view = reader.view(0, "float32")
    t = torch.from_dlpack(view)
    assert float(t.sum()) == 4.0

    # Drop every handle that could be holding the mapping: the capsule's
    # manager_ctx is now the only owner.
    del writer, reader, view
    gc.collect()

    assert float(t.sum()) == 4.0
    assert float(t[1, 1]) == 1.0
    del t
    gc.collect()

    a.close()
    b.close()


def test_the_reader_sees_the_writers_pages_not_a_copy():
    writer, reader, a, b = arena_pair(1 << 16)
    publish(writer, [1024], "float32", torch.zeros(1024).numpy().tobytes())
    view = reader.view(0, "float32")
    t = torch.from_dlpack(view)

    payload = torch.arange(1024, dtype=torch.float32).numpy().tobytes()
    writer.write_bytes(0, payload)
    assert torch.equal(t, torch.arange(1024, dtype=torch.float32))
    # And the same bytes are what the reader's own copy sees.
    assert reader.read_bytes(0) == payload

    a.close()
    b.close()


def test_dlpack_protocol_details():
    writer, reader, a, b = arena_pair(1 << 16)
    publish(writer, [3], "float32", torch.zeros(3).numpy().tobytes())
    view = reader.view(0, "float32")
    assert view.__dlpack_device__() == (1, 0)
    assert view.byte_len == 12
    assert view.epoch == 1
    assert view.is_current()

    with pytest.raises(ValueError):
        view.__dlpack__(copy=True)
    with pytest.raises(ValueError):
        view.__dlpack__(dl_device=(2, 0))
    # A consumer that understands a newer DLPack is fine; an older one is not.
    assert view.__dlpack__(max_version=(9, 0)) is not None
    with pytest.raises(ValueError):
        view.__dlpack__(max_version=(0, 5))

    # A newer publish makes the old view stale.
    publish(writer, [3], "float32", torch.ones(3).numpy().tobytes())
    assert not view.is_current()

    a.close()
    b.close()


@pytest.mark.parametrize(
    "shape, dtype",
    [
        ([], "float32"),          # ndim 0
        ([1] * 9, "float32"),     # ndim 9
        ([4, -1], "float32"),     # negative extent
        ([4], "float16x"),        # unknown dtype
    ],
)
def test_the_carat_guard_refuses_bad_descriptors(shape, dtype):
    writer = pyra_native.PyraArena(1 << 16)
    with pytest.raises(ValueError):
        writer.publish(0, writer.data_offset, shape, dtype)


def test_the_carat_guard_refuses_a_span_past_the_arena():
    writer = pyra_native.PyraArena(1 << 16)
    # 4096 float32s is 16 KiB; starting 8 KiB from the end cannot fit.
    with pytest.raises(ValueError):
        writer.publish(0, writer.capacity - 8192, [4096], "float32")


def test_the_reader_refuses_a_dtype_that_does_not_match_the_slot():
    writer, reader, a, b = arena_pair(1 << 16)
    publish(writer, [4], "float32", torch.zeros(4).numpy().tobytes())
    with pytest.raises(ValueError):
        reader.view(0, "int64")
    a.close()
    b.close()


def test_a_stale_epoch_is_reported():
    writer = pyra_native.PyraArena(1 << 16)
    first = publish(writer, [4], "float32", torch.zeros(4).numpy().tobytes())
    publish(writer, [4], "float32", torch.ones(4).numpy().tobytes())
    with pytest.raises(ValueError):
        writer.check_epoch(0, first)
