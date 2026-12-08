//! The shared arena: one anonymous mapping that a writer and any number of
//! readers can map at the same physical pages.
//!
//! Layout, all offsets from the base of the mapping:
//!
//! ```text
//! 0            SLOT_COUNT * 128        DATA_OFFSET            capacity
//! +------------------+------------------+----------------------+
//! | slot table       | payload bytes    | ...                  |
//! +------------------+------------------+----------------------+
//! ```
//!
//! The slot table comes first so a reader can find a descriptor without
//! knowing anything about the payload.

use std::fmt;
use std::io;
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::ptr;

use crate::ffi::{self, DlpackSpan, PyraSlot, SlotLease, KDLC_CPU, PYRA_SLOT_MAX_NDIM};
use crate::slot::SlotSnapshot;

/// Slots in the table. Enough for a page of descriptors plus a little.
pub const SLOT_COUNT: usize = 64;
/// One `pyra_slot_t`.
pub const SLOT_BYTES: usize = 128;
/// The whole slot table.
pub const SLOT_TABLE_BYTES: usize = SLOT_COUNT * SLOT_BYTES;
/// Where the payload region starts.
pub const DATA_OFFSET: usize = SLOT_TABLE_BYTES;

/// What a producer asks to publish. The byte length is derived, never claimed,
/// so a lease cannot describe a span that is longer than its shape.
#[derive(Clone, Copy, Debug)]
pub struct LeaseSpec {
    pub arena_offset: u64,
    pub ndim: u32,
    pub dtype_bytes: u32,
    pub shape: [i64; PYRA_SLOT_MAX_NDIM],
}

impl LeaseSpec {
    /// The contiguous byte length of this shape.
    pub fn byte_len(&self) -> Option<u64> {
        if self.ndim == 0 || self.ndim as usize > PYRA_SLOT_MAX_NDIM || self.dtype_bytes == 0 {
            return None;
        }
        let mut total: u64 = u64::from(self.dtype_bytes);
        for i in 0..self.ndim as usize {
            let extent = self.shape[i];
            if extent < 0 {
                return None;
            }
            total = total.checked_mul(extent as u64)?;
        }
        Some(total)
    }

    /// The byte strides a contiguous view of this shape has.
    pub fn strides(&self) -> Option<[i64; PYRA_SLOT_MAX_NDIM]> {
        let mut strides = [0i64; PYRA_SLOT_MAX_NDIM];
        if self.ndim == 0 || self.ndim as usize > PYRA_SLOT_MAX_NDIM {
            return None;
        }
        let mut stride = i64::from(self.dtype_bytes);
        for i in (0..self.ndim as usize).rev() {
            let extent = self.shape[i];
            if extent < 0 {
                return None;
            }
            strides[i] = stride;
            stride = stride.checked_mul(extent)?;
        }
        Some(strides)
    }
}

/// Why a publish did not happen.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PublishError {
    /// No such slot.
    NoSuchSlot,
    /// The shape is not one the lease type can describe.
    BadShape,
    /// `pyra_dlpack_guard_accepts` refused the descriptor.
    RefusedByGuard,
    /// `pyra_slot_publish` refused the lease.
    RefusedByCarat,
}

impl fmt::Display for PublishError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let s = match self {
            PublishError::NoSuchSlot => "no such slot",
            PublishError::BadShape => "shape is not describable",
            PublishError::RefusedByGuard => "DLPack guard refused the descriptor",
            PublishError::RefusedByCarat => "pyra_slot_publish refused the lease",
        };
        f.write_str(s)
    }
}

impl std::error::Error for PublishError {}

/// The slot table, as a typed view over the first `SLOT_TABLE_BYTES`.
#[derive(Clone, Copy)]
pub struct SlotTable<'a> {
    base: *mut PyraSlot,
    len: usize,
    _marker: std::marker::PhantomData<&'a mut [PyraSlot]>,
}

impl<'a> SlotTable<'a> {
    pub fn len(&self) -> usize {
        self.len
    }

    pub fn is_empty(&self) -> bool {
        self.len == 0
    }

    /// The slot at `index`, or `None` past the end of the table.
    pub fn get(&self, index: usize) -> Option<&'a mut PyraSlot> {
        if index >= self.len {
            return None;
        }
        // SAFETY: `index` is in range, so the pointer is inside the mapping,
        // and the mapping outlives the borrow tied to `'a`.
        Some(unsafe { &mut *self.base.add(index) })
    }

    pub fn iter(&self) -> impl Iterator<Item = &'a mut PyraSlot> + '_ {
        (0..self.len).map(move |i| unsafe { &mut *self.base.add(i) })
    }
}

/// An arena mapping.
pub struct ShmArena {
    fd: OwnedFd,
    base: *mut u8,
    capacity: usize,
}

// SAFETY: the mapping is shared by construction; every read and write of it
// goes through the Carat-proven atomics in `pyra_slot`, which are the point of
// the type. The owner only has to keep it mapped.
unsafe impl Send for ShmArena {}
unsafe impl Sync for ShmArena {}

impl fmt::Debug for ShmArena {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("ShmArena")
            .field("capacity", &self.capacity)
            .field("fd", &self.fd.as_raw_fd())
            .finish()
    }
}

impl ShmArena {
    /// Create a fresh arena of at least `DATA_OFFSET` bytes.
    pub fn create(capacity: usize) -> io::Result<Self> {
        if capacity < DATA_OFFSET {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                format!("capacity must be at least {DATA_OFFSET} bytes"),
            ));
        }
        let fd = open_backing(capacity)?;
        let base = map_fd(&fd, capacity)?;
        // The slot table must not be read as uninitialised memory, so the
        // creator zeroes it. A reader that receives the descriptor sees the
        // same pages and does not need to.
        // SAFETY: `base` covers `capacity` bytes.
        unsafe { ptr::write_bytes(base, 0, capacity) };
        Ok(Self { fd, base, capacity })
    }

    /// Map an arena whose backer was created elsewhere.
    pub fn from_fd(fd: OwnedFd, capacity: usize) -> io::Result<Self> {
        if capacity < DATA_OFFSET {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                format!("capacity must be at least {DATA_OFFSET} bytes"),
            ));
        }
        let base = map_fd(&fd, capacity)?;
        Ok(Self { fd, base, capacity })
    }

    pub fn as_fd(&self) -> RawFd {
        self.fd.as_raw_fd()
    }

    pub fn capacity(&self) -> usize {
        self.capacity
    }

    /// The payload region.
    pub fn data_capacity(&self) -> usize {
        self.capacity - DATA_OFFSET
    }

    pub fn slots(&self) -> SlotTable<'_> {
        SlotTable {
            base: self.base.cast(),
            len: SLOT_COUNT,
            _marker: std::marker::PhantomData,
        }
    }

    fn slot_ptr(&self, index: usize) -> Option<*mut PyraSlot> {
        if index >= SLOT_COUNT {
            return None;
        }
        // SAFETY: `index * SLOT_BYTES` is inside the slot table.
        Some(unsafe { self.base.cast::<u8>().add(index * SLOT_BYTES).cast::<PyraSlot>() })
    }

    /// Reset a slot to empty.
    pub fn reset_slot(&self, index: usize) -> Result<(), PublishError> {
        let slot = self.slot_ptr(index).ok_or(PublishError::NoSuchSlot)?;
        // SAFETY: `slot` is inside the mapping and 64-byte aligned.
        unsafe { ffi::pyra_slot_init(slot) };
        Ok(())
    }

    /// The payload bytes of a published slot.
    pub fn data(&self, snap: &SlotSnapshot) -> Option<&[u8]> {
        let start = usize::try_from(snap.arena_offset).ok()?;
        let len = usize::try_from(snap.byte_len).ok()?;
        let end = start.checked_add(len)?;
        if start < DATA_OFFSET || end > self.capacity {
            return None;
        }
        // SAFETY: the range is inside the mapping.
        Some(unsafe { std::slice::from_raw_parts(self.base.add(start), len) })
    }

    /// The same bytes as [`ShmArena::data`], for a producer writing into them.
    pub fn data_mut(&self, snap: &SlotSnapshot) -> Option<&mut [u8]> {
        let start = usize::try_from(snap.arena_offset).ok()?;
        let len = usize::try_from(snap.byte_len).ok()?;
        let end = start.checked_add(len)?;
        if start < DATA_OFFSET || end > self.capacity {
            return None;
        }
        // SAFETY: the range is inside the mapping, and a producer owns it.
        Some(unsafe { std::slice::from_raw_parts_mut(self.base.add(start), len) })
    }

    /// Read a slot once, with the epoch checked either side of the read.
    pub fn snapshot(&self, index: usize) -> Option<SlotSnapshot> {
        let slot = self.slot_ptr(index)?;
        ffi::snapshot(slot)
    }

    /// Publish through both datums: the DLPack guard decides the descriptor is
    /// a contiguous host span of this arena, then `pyra_slot_publish` writes it.
    pub fn publish(&self, index: usize, spec: LeaseSpec) -> Result<SlotSnapshot, PublishError> {
        let byte_len = spec.byte_len().ok_or(PublishError::BadShape)?;
        let strides = spec.strides().ok_or(PublishError::BadShape)?;
        let span = DlpackSpan {
            device_type: KDLC_CPU,
            device_id: 0,
            ndim: spec.ndim as i32,
            dtype_bits: (spec.dtype_bytes as i32).checked_mul(8).ok_or(PublishError::BadShape)?,
            lanes: 1,
            byte_offset: spec.arena_offset,
            byte_len,
            arena_capacity: self.capacity as u64,
            shape: spec.shape,
            stride_bytes: strides,
        };
        // SAFETY: a pure predicate over a value.
        if !unsafe { ffi::pyra_dlpack_guard_accepts(span) } {
            return Err(PublishError::RefusedByGuard);
        }
        let lease = SlotLease {
            arena_offset: spec.arena_offset,
            byte_len,
            arena_capacity: self.capacity as u64,
            ndim: spec.ndim,
            dtype_bytes: spec.dtype_bytes,
            shape: spec.shape,
        };
        self.publish_lease(index, lease)?;
        self.snapshot(index).ok_or(PublishError::RefusedByCarat)
    }

    /// Publish a lease as given, letting `pyra_slot_publish` do all the
    /// deciding. Kept for callers that have already run the guard.
    pub fn publish_lease(&self, index: usize, lease: SlotLease) -> Result<(), PublishError> {
        let slot = self.slot_ptr(index).ok_or(PublishError::NoSuchSlot)?;
        // SAFETY: `slot` is inside the mapping.
        if unsafe { ffi::pyra_slot_publish(slot, lease) } {
            Ok(())
        } else {
            Err(PublishError::RefusedByCarat)
        }
    }

    /// The DLPack descriptor a published slot describes, or `None` when the
    /// slot is empty or the shape has no contiguous strides.
    pub fn dlpack(&self, index: usize) -> Option<DlpackSpan> {
        let snap = self.snapshot(index)?;
        let strides = snap.contiguous_strides()?;
        Some(DlpackSpan {
            device_type: KDLC_CPU,
            device_id: 0,
            ndim: snap.ndim as i32,
            dtype_bits: (snap.dtype_bytes as i32).checked_mul(8)?,
            lanes: 1,
            byte_offset: snap.arena_offset,
            byte_len: snap.byte_len,
            arena_capacity: self.capacity as u64,
            shape: snap.shape,
            stride_bytes: strides,
        })
    }

    /// True when the guard accepts the descriptor for slot `index`.
    pub fn accepted(&self, index: usize) -> Option<bool> {
        let span = self.dlpack(index)?;
        // SAFETY: a pure predicate over a value.
        Some(unsafe { ffi::pyra_dlpack_guard_accepts(span) })
    }
}

impl Drop for ShmArena {
    fn drop(&mut self) {
        // SAFETY: `base` was returned by mmap for `capacity` bytes and is not
        // used after this point.
        unsafe {
            libc::munmap(self.base.cast(), self.capacity);
        }
    }
}

#[cfg(target_os = "linux")]
fn open_backing(capacity: usize) -> io::Result<OwnedFd> {
    let name = std::ffi::CStr::from_bytes_with_nul(b"pyra_arena\0").expect("no interior nul");
    // SAFETY: `name` is a valid C string.
    let fd = unsafe { libc::memfd_create(name.as_ptr(), libc::MFD_CLOEXEC) };
    if fd < 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: `fd` is a fresh descriptor and we own it.
    let owned = unsafe { OwnedFd::from_raw_fd(fd) };
    resize(&owned, capacity)?;
    Ok(owned)
}

#[cfg(target_os = "macos")]
fn open_backing(capacity: usize) -> io::Result<OwnedFd> {
    use std::ffi::CString;
    use std::sync::atomic::{AtomicU64, Ordering};
    static SEQ: AtomicU64 = AtomicU64::new(0);
    let seq = SEQ.fetch_add(1, Ordering::Relaxed);
    let name = CString::new(format!("/pyra-{}-{seq}", std::process::id()))?;
    // SAFETY: `name` is a valid C string.
    let fd = unsafe {
        libc::shm_open(
            name.as_ptr(),
            libc::O_CREAT | libc::O_EXCL | libc::O_RDWR,
            0o600 as libc::c_uint,
        )
    };
    if fd < 0 {
        return Err(io::Error::last_os_error());
    }
    // The name is unlinked immediately: the mapping keeps the pages alive, and
    // a crash leaves nothing behind in the POSIX SHM namespace.
    // SAFETY: `name` is a valid C string.
    unsafe { libc::shm_unlink(name.as_ptr()) };
    // SAFETY: `fd` is a fresh descriptor and we own it.
    let owned = unsafe { OwnedFd::from_raw_fd(fd) };
    resize(&owned, capacity)?;
    Ok(owned)
}

#[cfg(not(any(target_os = "linux", target_os = "macos")))]
fn open_backing(_capacity: usize) -> io::Result<OwnedFd> {
    Err(io::Error::new(
        io::ErrorKind::Unsupported,
        "no shared-memory backer for this target",
    ))
}

fn resize(fd: &OwnedFd, capacity: usize) -> io::Result<()> {
    // SAFETY: `fd` is open and `capacity` fits in off_t on every target here.
    let rc = unsafe { libc::ftruncate(fd.as_raw_fd(), capacity as libc::off_t) };
    if rc != 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

fn map_fd(fd: &OwnedFd, capacity: usize) -> io::Result<*mut u8> {
    // SAFETY: a fresh anonymous mapping of `capacity` bytes over `fd`.
    let p = unsafe {
        libc::mmap(
            ptr::null_mut(),
            capacity,
            libc::PROT_READ | libc::PROT_WRITE,
            libc::MAP_SHARED,
            fd.as_raw_fd(),
            0,
        )
    };
    if p == libc::MAP_FAILED {
        return Err(io::Error::last_os_error());
    }
    // Best effort: a small arena simply stays on normal pages.
    #[cfg(target_os = "linux")]
    // SAFETY: `p` covers `capacity` bytes.
    unsafe {
        libc::madvise(p, capacity, libc::MADV_HUGEPAGE);
    }
    Ok(p.cast())
}
