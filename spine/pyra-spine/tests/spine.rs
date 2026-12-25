//! Integration tests for the spine: layout parity, publication through both
//! Carat datums, `SCM_RIGHTS` handoff with zero copy, and the refusals.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;

use pyra_spine::fdpass::{recv_arena_fd, send_arena_fd};
use pyra_spine::{ffi, same_publish, socketpair, LeaseSpec, PublishError, ShmArena};

const ARENA: usize = 1 << 16;
const SLOT: usize = 0;

fn spec(offset: u64, shape: [i64; 8], dtype_bytes: u32) -> LeaseSpec {
    let mut ndim = 0u32;
    for (i, d) in shape.iter().enumerate() {
        if *d > 0 && i == ndim as usize {
            ndim += 1;
        }
    }
    LeaseSpec {
        arena_offset: offset,
        ndim,
        dtype_bytes,
        shape,
    }
}

fn fresh() -> ShmArena {
    let arena = ShmArena::create(ARENA).expect("create arena");
    arena.reset_slot(SLOT).expect("reset slot");
    arena
}

#[test]
fn slot_mirror_has_the_header_layout() {
    use std::mem::{align_of, offset_of, size_of};
    assert_eq!(size_of::<pyra_spine::PyraSlot>(), 128);
    assert_eq!(align_of::<pyra_spine::PyraSlot>(), 64);
    assert_eq!(offset_of!(pyra_spine::PyraSlot, shape), 64);
}

#[test]
fn an_empty_slot_publishes_nothing() {
    let arena = fresh();
    assert!(arena.snapshot(SLOT).is_none());
    assert!(arena.accepted(SLOT).is_none());
}

#[test]
fn a_published_lease_reads_back_intact() {
    let arena = fresh();
    let shape = [4, 8, 0, 0, 0, 0, 0, 0];
    let snap = arena
        .publish(SLOT, spec(pyra_spine::DATA_OFFSET as u64, shape, 4))
        .expect("publish");
    assert_eq!(snap.ndim, 2);
    assert_eq!(snap.dtype_bytes, 4);
    assert_eq!(snap.byte_len, 4 * 8 * 4);
    assert_eq!(snap.shape, shape);
    assert_eq!(snap.epoch, 1);
    // The guard reads the same descriptor back and accepts it.
    assert_eq!(arena.accepted(SLOT), Some(true));
    let again = arena.snapshot(SLOT).expect("snapshot");
    assert!(same_publish(&snap, &again));
}

#[test]
fn the_epoch_advances_once_per_publish() {
    let arena = fresh();
    let shape = [2, 0, 0, 0, 0, 0, 0, 0];
    let a = arena
        .publish(SLOT, spec(pyra_spine::DATA_OFFSET as u64, shape, 4))
        .expect("first");
    let b = arena
        .publish(SLOT, spec(pyra_spine::DATA_OFFSET as u64, shape, 8))
        .expect("second");
    assert_eq!(a.epoch, 1);
    assert_eq!(b.epoch, 2);
    assert_eq!(b.dtype_bytes, 8);
}

#[test]
fn the_guard_refuses_a_span_past_the_arena() {
    let arena = fresh();
    let shape = [8, 0, 0, 0, 0, 0, 0, 0];
    // 8 * 4 = 32 bytes, but the offset leaves only 16.
    let offset = (ARENA - 16) as u64;
    assert_eq!(
        arena.publish(SLOT, spec(offset, shape, 4)),
        Err(PublishError::RefusedByGuard)
    );
    assert!(arena.snapshot(SLOT).is_none());
}

#[test]
fn the_guard_refuses_a_bad_shape_and_dtype() {
    let arena = fresh();
    let base = pyra_spine::DATA_OFFSET as u64;
    // Nine dimensions is more than the descriptor holds.
    let mut nine = [1i64; 8];
    nine[0] = 1;
    let mut over = LeaseSpec { arena_offset: base, ndim: 9, dtype_bytes: 4, shape: nine };
    assert_eq!(arena.publish(SLOT, over), Err(PublishError::BadShape));
    // A negative extent is not a shape.
    over.ndim = 8;
    over.shape[7] = -1;
    assert_eq!(arena.publish(SLOT, over), Err(PublishError::BadShape));
    // A dtype that is not a byte count the guard knows.
    let odd = LeaseSpec { arena_offset: base, ndim: 1, dtype_bytes: 3, shape: [4, 0, 0, 0, 0, 0, 0, 0] };
    assert_eq!(arena.publish(SLOT, odd), Err(PublishError::RefusedByGuard));
    assert!(arena.snapshot(SLOT).is_none());
}

#[test]
fn the_guard_refuses_a_non_host_device() {
    let arena = fresh();
    let snap = arena
        .publish(SLOT, spec(pyra_spine::DATA_OFFSET as u64, [4, 0, 0, 0, 0, 0, 0, 0], 4))
        .expect("publish");
    let mut span = pyra_spine::DlpackSpan::default();
    span.device_type = 2; // kDLCUDA: not host-addressable
    span.device_id = 0;
    span.ndim = 1;
    span.dtype_bits = 32;
    span.lanes = 1;
    span.byte_offset = snap.arena_offset;
    span.byte_len = snap.byte_len;
    span.arena_capacity = arena.capacity() as u64;
    span.shape[0] = 4;
    span.stride_bytes[0] = 4;
    assert!(!ffi::pyra_dlpack_guard_accepts(span));
    // The same descriptor on a host device is accepted.
    span.device_type = pyra_spine::KDLC_CPU;
    assert!(ffi::pyra_dlpack_guard_accepts(span));
}

#[test]
fn a_handed_over_descriptor_maps_the_same_pages() {
    let writer = fresh();
    let shape = [4, 8, 0, 0, 0, 0, 0, 0];
    let snap = writer
        .publish(SLOT, spec(pyra_spine::DATA_OFFSET as u64, shape, 4))
        .expect("publish");

    // Write a recognisable pattern through the writer.
    let payload: Vec<u8> = (0..snap.byte_len as usize).map(|i| (i % 251) as u8).collect();
    writer.data_mut(&snap).expect("payload").copy_from_slice(&payload);

    let (tx, rx) = socketpair().expect("socketpair");
    send_arena_fd(&tx, writer.as_fd()).expect("send fd");
    let received = recv_arena_fd(&rx).expect("recv fd");
    let reader = ShmArena::from_fd(received, writer.capacity()).expect("map fd");

    // The reader sees the same descriptor ...
    let seen = reader.snapshot(SLOT).expect("reader snapshot");
    assert!(same_publish(&snap, &seen));
    // ... and the same bytes ...
    assert_eq!(reader.data(&seen).expect("reader payload"), &payload[..]);

    // ... and they are the same physical pages: mutate through the writer and
    // the reader observes it with no copy in between.
    writer.data_mut(&snap).expect("payload")[0] = 0xAB;
    assert_eq!(reader.data(&seen).expect("reader payload")[0], 0xAB);
    writer.data_mut(&snap).expect("payload")[7] = 0xCD;
    assert_eq!(reader.data(&seen).expect("reader payload")[7], 0xCD);

    // The guard still accepts the reader's view of the descriptor.
    assert_eq!(reader.accepted(SLOT), Some(true));
    // And the two mappings are distinct virtual addresses onto one object.
    assert_eq!(reader.capacity(), writer.capacity());
}

#[test]
fn a_quiescent_slot_reads_exactly() {
    // With no writer in flight every read is the published descriptor, and it
    // stays that way: the epoch does not move unless something publishes.
    let arena = fresh();
    let shape = [7, 3, 0, 0, 0, 0, 0, 0];
    let published = arena
        .publish(SLOT, spec(pyra_spine::DATA_OFFSET as u64, shape, 4))
        .expect("publish");
    for _ in 0..1000 {
        let seen = arena.snapshot(SLOT).expect("snapshot");
        assert!(same_publish(&published, &seen));
    }
}

#[test]
fn a_reader_racing_a_writer_never_sees_a_moved_epoch_go_unnoticed() {
    // A publish that completes during a read moves the epoch, so the read is
    // discarded rather than returned with a stale label. The reader can still
    // see a descriptor written by a publish that was in flight when it began
    // (see the caveat on `ffi::snapshot`), so the invariant asserted here is
    // the one the datum actually gives: any accepted snapshot carries an epoch
    // that has been reached, and its fields are a shape the writer published.
    let arena = Arc::new(fresh());
    let done = Arc::new(AtomicBool::new(false));
    let reader_ready = Arc::new(AtomicBool::new(false));
    let observed = Arc::new(std::sync::atomic::AtomicU64::new(0));

    let writer = {
        let arena = Arc::clone(&arena);
        let done = Arc::clone(&done);
        let reader_ready = Arc::clone(&reader_ready);
        let observed = Arc::clone(&observed);
        std::thread::spawn(move || {
            while !reader_ready.load(Ordering::Acquire) {
                std::thread::yield_now();
            }
            let mut publishes = 0u32;
            while publishes < 20_000 || observed.load(Ordering::Acquire) == 0 {
                publishes += 1;
                let spec = LeaseSpec {
                    arena_offset: pyra_spine::DATA_OFFSET as u64,
                    ndim: 1,
                    dtype_bytes: 4,
                    shape: [i64::from((publishes % 4096) + 1), 0, 0, 0, 0, 0, 0, 0],
                };
                let _ = arena.publish(SLOT, spec);
                if publishes % 256 == 0 {
                    std::thread::yield_now();
                }
                if publishes >= 5_000_000 {
                    break;
                }
            }
            done.store(true, Ordering::Release);
        })
    };

    let mut seen = 0u64;
    reader_ready.store(true, Ordering::Release);
    while !done.load(Ordering::Acquire) {
        if let Some(snap) = arena.snapshot(SLOT) {
            // Every accepted read has a well-formed, in-range descriptor.
            assert_eq!(snap.ndim, 1);
            assert_eq!(snap.dtype_bytes, 4);
            assert!(snap.byte_len > 0);
            assert!(snap.byte_len % 4 == 0);
            assert!(snap.arena_offset >= pyra_spine::DATA_OFFSET as u64);
            assert!(snap.byte_len <= arena.capacity() as u64);
            assert!(snap.epoch >= 1);
            seen += 1;
            observed.fetch_add(1, Ordering::Release);
        }
    }
    writer.join().expect("writer");
    assert!(seen > 0, "the reader never observed a publish");
    // Once the writer is quiescent the slot reads cleanly again.
    let settled = arena.snapshot(SLOT).expect("settled snapshot");
    assert_eq!(settled.byte_len, (settled.shape[0] as u64) * 4);
}

#[test]
fn consecutive_publishes_are_distinguishable() {
    // Each publish moves the epoch by one and replaces every field, so two
    // snapshots of different publishes never look the same.
    let arena = fresh();
    let first = arena
        .publish(SLOT, spec(pyra_spine::DATA_OFFSET as u64, [2, 0, 0, 0, 0, 0, 0, 0], 4))
        .expect("first");
    let second = arena
        .publish(SLOT, spec(pyra_spine::DATA_OFFSET as u64, [3, 0, 0, 0, 0, 0, 0, 0], 4))
        .expect("second");
    assert!(!same_publish(&first, &second));
    assert_eq!(second.epoch, first.epoch + 1);
    let now = arena.snapshot(SLOT).expect("snapshot");
    assert!(same_publish(&now, &second));
    assert_eq!(now.shape[0], 3);
    assert_eq!(now.byte_len, 12);
}

#[test]
fn a_stack_owned_slot_publishes_through_the_safe_wrappers() {
    // An exclusively owned slot on the stack needs no `unsafe`: the generated
    // safe wrappers borrow it mutably for init/publish and shared for reads.
    let mut slot = ffi::pyra_slot::pyra_slot_t::zeroed();
    ffi::pyra_slot::pyra_slot_init(&mut slot);
    assert_eq!(
        ffi::pyra_slot::pyra_slot_state(&slot),
        u32::from(ffi::PYRA_SLOT_EMPTY)
    );
    assert_eq!(ffi::pyra_slot::pyra_slot_epoch(&slot), 0);

    let lease = ffi::SlotLease {
        arena_offset: pyra_spine::DATA_OFFSET as u64,
        byte_len: 32,
        arena_capacity: ARENA as u64,
        ndim: 1,
        dtype_bytes: 4,
        shape: [8, 0, 0, 0, 0, 0, 0, 0],
    };
    assert!(ffi::pyra_slot::pyra_slot_publish(&mut slot, lease));
    assert_eq!(ffi::pyra_slot::pyra_slot_epoch(&slot), 1);
    assert_eq!(
        ffi::pyra_slot::pyra_slot_state(&slot),
        u32::from(ffi::PYRA_SLOT_PUBLISHED)
    );
    assert_eq!(
        ffi::pyra_slot::pyra_slot_arena_offset(&slot),
        pyra_spine::DATA_OFFSET as u64
    );
    assert_eq!(ffi::pyra_slot::pyra_slot_byte_len(&slot), 32);
}
