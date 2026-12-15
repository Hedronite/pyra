//! Pyra's shared-memory spine.
//!
//! One arena is a single shared mapping laid out as a table of Carat-proven
//! `pyra_slot_t` descriptors followed by payload bytes. A writer publishes a
//! tensor descriptor through `pyra_slot_publish` after the DLPack guard has
//! accepted it; a reader takes a snapshot with the epoch checked either side of
//! the read. The backing descriptor travels between processes over `AF_UNIX`
//! `SOCK_STREAM` `SCM_RIGHTS`, so both sides map the same physical pages and
//! nothing is copied.
//!
//! ```no_run
//! use pyra_spine::{ShmArena, LeaseSpec};
//!
//! let arena = ShmArena::create(1 << 20).unwrap();
//! let spec = LeaseSpec {
//!     arena_offset: pyra_spine::DATA_OFFSET as u64,
//!     ndim: 2,
//!     dtype_bytes: 4,
//!     shape: [4, 8, 0, 0, 0, 0, 0, 0],
//! };
//! let snap = arena.publish(0, spec).unwrap();
//! assert_eq!(snap.byte_len, 128);
//! ```

pub mod arena;
pub mod fdpass;
pub mod ffi;
pub mod slot;

pub use arena::{
    LeaseSpec, PublishError, ShmArena, DATA_OFFSET, SLOT_BYTES, SLOT_COUNT,
    SLOT_TABLE_BYTES,
};
pub use fdpass::{recv_arena_fd, recv_fd, send_arena_fd, send_fd, socketpair};
pub use ffi::{DlpackSpan, PyraSlot, SlotLease, KDLC_CPU, KDLC_CUDA_HOST};
pub use slot::{same_publish, SlotSnapshot};

/// The layout the Rust mirror promises the Carat header.
pub const SLOT_SIZE: usize = core::mem::size_of::<PyraSlot>();
/// Alignment the header asks for.
pub const SLOT_ALIGN: usize = core::mem::align_of::<PyraSlot>();
/// Where the shape starts inside a slot.
pub const SLOT_SHAPE_OFFSET: usize = core::mem::offset_of!(PyraSlot, shape);

#[cfg(test)]
mod tests {
    use super::*;
    use std::mem::{align_of, offset_of, size_of};

    #[test]
    fn the_slot_mirror_matches_the_carat_header() {
        assert_eq!(size_of::<PyraSlot>(), SLOT_SIZE);
        assert_eq!(align_of::<PyraSlot>(), SLOT_ALIGN);
        assert_eq!(offset_of!(PyraSlot, shape), SLOT_SHAPE_OFFSET);
        assert_eq!(size_of::<SlotLease>(), 8 + 8 + 8 + 4 + 4 + 8 * 8);
        assert_eq!(size_of::<DlpackSpan>(), 5 * 4 + 4 + 8 * 3 + 8 * 8 * 2);
    }
}
