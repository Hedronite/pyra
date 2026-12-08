//! Slot snapshots and the double-epoch reader.
//!
//! The reader in [`crate::ffi::snapshot`] is the only place that trusts the
//! plain fields, and it only does so when the epoch did not move across the
//! read. This module holds the value type it produces and the consistency
//! check the tests lean on.

use crate::ffi::PYRA_SLOT_MAX_NDIM;

/// One consistent read of a published slot.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct SlotSnapshot {
    pub epoch: u64,
    pub arena_offset: u64,
    pub byte_len: u64,
    pub ndim: u32,
    pub dtype_bytes: u32,
    pub shape: [i64; PYRA_SLOT_MAX_NDIM],
}

impl SlotSnapshot {
    /// The byte strides a contiguous view of this shape has, or `None` when
    /// the shape is not one the slab can describe.
    pub fn contiguous_strides(&self) -> Option<[i64; PYRA_SLOT_MAX_NDIM]> {
        let mut strides = [0i64; PYRA_SLOT_MAX_NDIM];
        let ndim = self.ndim as usize;
        if ndim == 0 || ndim > PYRA_SLOT_MAX_NDIM || self.dtype_bytes == 0 {
            return None;
        }
        let mut stride: i64 = i64::from(self.dtype_bytes);
        for i in (0..ndim).rev() {
            let extent = self.shape[i];
            if extent < 0 {
                return None;
            }
            strides[i] = stride;
            stride = stride.checked_mul(extent)?;
        }
        Some(strides)
    }

    /// The first `ndim` extents, for a caller building a descriptor.
    pub fn extents(&self) -> &[i64] {
        let n = (self.ndim as usize).min(PYRA_SLOT_MAX_NDIM);
        &self.shape[..n]
    }
}

/// True when two snapshots describe the same publish.
pub fn same_publish(a: &SlotSnapshot, b: &SlotSnapshot) -> bool {
    a.epoch == b.epoch
        && a.arena_offset == b.arena_offset
        && a.byte_len == b.byte_len
        && a.ndim == b.ndim
        && a.dtype_bytes == b.dtype_bytes
        && a.shape == b.shape
}
