//! Generated bindings to the Carat-proven C ABI.
//!
//! The bindings are emitted by `carat emit-rust` into each datum bundle and
//! staged into `$OUT_DIR` by `build.rs`. The datum hashes are pinned at compile
//! time, so a header or lockfile drift fails the build before linking.

use crate::slot::SlotSnapshot;

pub mod pyra_slot {
    include!(concat!(env!("OUT_DIR"), "/pyra_slot.rs"));
}
pub mod pyra_dlpack_guard {
    include!(concat!(env!("OUT_DIR"), "/pyra_dlpack_guard.rs"));
}
pub mod pyra_ring {
    include!(concat!(env!("OUT_DIR"), "/pyra_ring.rs"));
}

const _: () = pyra_slot::assert_datum_hash("fc1f637f54a14ba2");
const _: () = pyra_dlpack_guard::assert_datum_hash("486a7a4a7f854267");
const _: () = pyra_ring::assert_datum_hash("633daca237bffae4");

pub type PyraSlot = pyra_slot::pyra_slot_t;
pub type SlotLease = pyra_slot::slot_lease;
pub type DlpackSpan = pyra_dlpack_guard::dlpack_span;
pub type PyraRing = pyra_ring::pyra_ring_t;
pub type RingEntry = pyra_ring::ring_entry;
pub use pyra_dlpack_guard::pyra_dlpack_guard_accepts;
pub const PYRA_RING_CAP: usize = pyra_ring::PYRA_RING_CAP as usize;
pub const PYRA_SLOT_MAX_NDIM: usize = pyra_slot::PYRA_SLOT_MAX_NDIM as usize;
pub const PYRA_DLPACK_MAX_NDIM: usize = pyra_dlpack_guard::PYRA_DLPACK_MAX_NDIM as usize;
pub const PYRA_SLOT_EMPTY: u8 = pyra_slot::PYRA_SLOT_EMPTY as u8;
pub const PYRA_SLOT_PUBLISHED: u8 = pyra_slot::PYRA_SLOT_PUBLISHED as u8;
pub const KDLC_CPU: i32 = pyra_dlpack_guard::PYRA_DLPACK_KDLC_CPU as i32;
pub const KDLC_CUDA_HOST: i32 = pyra_dlpack_guard::PYRA_DLPACK_KDLC_CUDA_HOST as i32;

/// Read a slot with the epoch checked either side of the descriptor read.
///
/// # Safety
///
/// `slot` must point at a live `pyra_slot_t` (non-null and aligned) that stays
/// mapped for the duration of the call. The pointer may alias concurrent
/// shared-memory writers: every access goes through the generated raw ABI.
///
/// # What this guarantees
///
/// The publication protocol in abi/pyra_slot.c is: write the plain descriptor
/// fields, then release-store `_epoch`. So a reader that takes the epoch with
/// an acquire load, reads the fields, and takes the epoch again sees a
/// descriptor that belongs to exactly one publish **as long as no publish was
/// still in flight when it started**. A publish that completes during the read
/// moves the epoch and is detected, and the read returns `None`.
///
/// # What it cannot guarantee
///
/// The plain field writes are unconstrained relative to each other, so a
/// publish that is mid-write when the read begins can leave the epoch unchanged
/// and let a reader observe a mix of the old and new descriptors. Excluding
/// that needs a writer-visible "in progress" marker in the datum itself (an
/// odd/even epoch, or a third `_state`), which is an abi/pyra_slot change.
/// Callers that must never see a mixed descriptor have to treat a publish as a
/// quiescence point: publish, then signal, then read. M2's ring doorbell is
/// that signal.
pub unsafe fn snapshot(slot: *const PyraSlot) -> Option<SlotSnapshot> {
    // SAFETY: the caller guarantees `slot` points at a live `pyra_slot_t`.
    unsafe {
        let before = pyra_slot::raw::pyra_slot_epoch(slot);
        if pyra_slot::raw::pyra_slot_state(slot) != u32::from(PYRA_SLOT_PUBLISHED) {
            return None;
        }
        let fields = read_fields(slot);
        let epoch = pyra_slot::raw::pyra_slot_epoch(slot);
        if before != epoch {
            return None;
        }
        Some(SlotSnapshot {
            epoch,
            arena_offset: fields.arena_offset,
            byte_len: fields.byte_len,
            ndim: fields.ndim,
            dtype_bytes: fields.dtype_bytes,
            shape: fields.shape,
        })
    }
}

/// The plain descriptor fields.
#[derive(Clone, Copy)]
struct Fields {
    arena_offset: u64,
    byte_len: u64,
    ndim: u32,
    dtype_bytes: u32,
    shape: [i64; PYRA_SLOT_MAX_NDIM],
}

/// One pass over the plain descriptor fields.
///
/// # Safety
/// `slot` must point at a live `pyra_slot_t`.
unsafe fn read_fields(slot: *const PyraSlot) -> Fields {
    // SAFETY: the caller guarantees `slot` points at a live `pyra_slot_t`.
    unsafe {
        Fields {
            arena_offset: pyra_slot::raw::pyra_slot_arena_offset(slot),
            byte_len: pyra_slot::raw::pyra_slot_byte_len(slot),
            ndim: u32::from((*slot).ndim),
            dtype_bytes: u32::from((*slot).dtype_bytes),
            shape: (*slot).shape,
        }
    }
}
