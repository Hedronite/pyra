//! Hand-written bindings to the Carat-proven C ABI.
//!
//! M1 keeps this file small enough to audit by eye; M1.5 replaces it with
//! `carat emit-rust`. Every type here mirrors abi/pyra_slot.h and
//! abi/pyra_dlpack_guard.h field for field, and the layout tests in this crate
//! fail the build if the mirror drifts.

use crate::slot::SlotSnapshot;

pub const PYRA_SLOT_MAX_NDIM: usize = 8;
pub const PYRA_DLPACK_MAX_NDIM: usize = 8;

/// pyra_slot.h: PYRA_SLOT_EMPTY / PYRA_SLOT_PUBLISHED.
pub const PYRA_SLOT_EMPTY: u8 = 0;
pub const PYRA_SLOT_PUBLISHED: u8 = 1;

/// pyra_dlpack_guard.h: the two device types a host arena accepts.
pub const KDLC_CPU: i32 = 1;
pub const KDLC_CUDA_HOST: i32 = 3;

/// pyra_slot.h: `slot_lease`, passed by value.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct SlotLease {
    pub arena_offset: u64,
    pub byte_len: u64,
    pub arena_capacity: u64,
    pub ndim: u32,
    pub dtype_bytes: u32,
    pub shape: [i64; PYRA_SLOT_MAX_NDIM],
}

/// pyra_slot.h: `pyra_slot_t`, two cache lines with the shape in the second.
#[repr(C, align(64))]
#[derive(Clone, Copy, Debug)]
pub struct PyraSlot {
    pub epoch: u64,
    pub arena_offset: u64,
    pub byte_len: u64,
    pub ndim: u8,
    pub dtype_bytes: u8,
    pub state: u8,
    pub device_id: u8,
    pub pad: [u8; 36],
    pub shape: [i64; PYRA_SLOT_MAX_NDIM],
}

impl Default for PyraSlot {
    fn default() -> Self {
        Self {
            epoch: 0,
            arena_offset: 0,
            byte_len: 0,
            ndim: 0,
            dtype_bytes: 0,
            state: PYRA_SLOT_EMPTY,
            device_id: 0,
            pad: [0; 36],
            shape: [0; PYRA_SLOT_MAX_NDIM],
        }
    }
}

/// pyra_dlpack_guard.h: `dlpack_span`, passed by value.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct DlpackSpan {
    pub device_type: i32,
    pub device_id: i32,
    pub ndim: i32,
    pub dtype_bits: i32,
    pub lanes: i32,
    pub byte_offset: u64,
    pub byte_len: u64,
    pub arena_capacity: u64,
    pub shape: [i64; PYRA_DLPACK_MAX_NDIM],
    pub stride_bytes: [i64; PYRA_DLPACK_MAX_NDIM],
}

extern "C" {
    pub fn pyra_slot_init(s: *mut PyraSlot);
    pub fn pyra_slot_epoch(s: *const PyraSlot) -> u64;
    pub fn pyra_slot_arena_offset(s: *const PyraSlot) -> u64;
    pub fn pyra_slot_byte_len(s: *const PyraSlot) -> u64;
    pub fn pyra_slot_state(s: *const PyraSlot) -> u32;
    pub fn pyra_slot_publish(s: *mut PyraSlot, d: SlotLease) -> bool;
    pub fn pyra_dlpack_guard_accepts(d: DlpackSpan) -> bool;
}

/// Read a slot with the epoch checked either side of the descriptor read.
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
pub fn snapshot(slot: *const PyraSlot) -> Option<SlotSnapshot> {
    // SAFETY: `slot` points at a `pyra_slot_t` inside a live mapping.
    unsafe {
        let before = pyra_slot_epoch(slot);
        if pyra_slot_state(slot) != u32::from(PYRA_SLOT_PUBLISHED) {
            return None;
        }
        let fields = read_fields(slot);
        let epoch = pyra_slot_epoch(slot);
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
    Fields {
        arena_offset: pyra_slot_arena_offset(slot),
        byte_len: pyra_slot_byte_len(slot),
        ndim: u32::from((*slot).ndim),
        dtype_bytes: u32::from((*slot).dtype_bytes),
        shape: (*slot).shape,
    }
}
