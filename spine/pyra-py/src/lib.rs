//! `pyra_native`: the Python face of the shared-memory spine.
//!
//! `PyraArena` owns an `Arc<ShmArena>`; `PyraTensorView` holds the same `Arc`
//! plus one published descriptor. `__dlpack__` returns a capsule whose payload
//! points straight into the mapping, and the capsule carries the `Arc` in its
//! `manager_ctx`, so a live `torch.Tensor` keeps the mapping alive even after
//! every Python handle is dropped.

mod dlpack;

use std::os::fd::{FromRawFd, IntoRawFd, OwnedFd, RawFd};
use std::sync::Arc;

use pyo3::exceptions::PyValueError;
use pyo3::prelude::*;
use pyra_spine::{ffi as carat, fdpass, LeaseSpec, ShmArena, SlotSnapshot};

use dlpack::{DlDataType, DlDevice};

/// The dtype spelling a caller may use, with the DLPack code and width.
fn dtype_of(name: &str) -> Option<(u32, u32, u8)> {
    Some(match name {
        "float16" => (2, 16, 2),
        "float32" => (2, 32, 4),
        "float64" => (2, 64, 8),
        "int8" => (0, 8, 1),
        "uint8" => (1, 8, 1),
        "int16" => (0, 16, 2),
        "uint16" => (1, 16, 2),
        "int32" => (0, 32, 4),
        "uint32" => (1, 32, 4),
        "int64" => (0, 64, 8),
        "uint64" => (1, 64, 8),
        _ => return None,
    })
}

fn check_shape(shape: &[i64]) -> PyResult<()> {
    if shape.is_empty() || shape.len() > dlpack::MAX_NDIM {
        return Err(PyValueError::new_err(format!(
            "shape needs 1..={} dims, got {}",
            dlpack::MAX_NDIM,
            shape.len()
        )));
    }
    if let Some(bad) = shape.iter().find(|d| **d < 0) {
        return Err(PyValueError::new_err(format!(
            "shape has a negative extent: {bad}"
        )));
    }
    Ok(())
}

/// One shared-memory arena.
#[pyclass(module = "pyra_native")]
pub struct PyraArena {
    arena: Arc<ShmArena>,
}

#[pymethods]
impl PyraArena {
    /// `PyraArena(capacity)` creates a fresh arena.
    #[new]
    fn new(capacity: usize) -> PyResult<Self> {
        let arena = ShmArena::create(capacity)
            .map_err(|e| PyValueError::new_err(format!("cannot create arena: {e}")))?;
        Ok(Self {
            arena: Arc::new(arena),
        })
    }

    /// Map an arena whose descriptor was received over `SCM_RIGHTS`. The
    /// descriptor is duplicated, so the caller keeps ownership of its own.
    #[staticmethod]
    fn from_fd(fd: i32, capacity: usize) -> PyResult<Self> {
        if fd < 0 {
            return Err(PyValueError::new_err("fd must be a live descriptor"));
        }
        // SAFETY: `dup` on a caller-supplied descriptor; the duplicate is ours.
        let dup = unsafe { libc::dup(fd) };
        if dup < 0 {
            return Err(PyValueError::new_err(format!(
                "cannot duplicate fd {fd}: {}",
                std::io::Error::last_os_error()
            )));
        }
        // SAFETY: `dup` returned a fresh descriptor.
        let owned = unsafe { OwnedFd::from_raw_fd(dup) };
        let arena = ShmArena::from_fd(owned, capacity)
            .map_err(|e| PyValueError::new_err(format!("cannot map arena: {e}")))?;
        Ok(Self {
            arena: Arc::new(arena),
        })
    }

    /// Receive an arena descriptor over `sock` (AF_UNIX, SOCK_STREAM,
    /// SCM_RIGHTS) and map it. This is the other half of [`PyraArena.send_fd`].
    #[staticmethod]
    fn recv_fd(py: Python<'_>, sock: i32, capacity: usize) -> PyResult<Self> {
        let fd = py
            .detach(|| fdpass::recv_fd(sock))
            .map_err(|e| PyValueError::new_err(format!("cannot receive the arena descriptor: {e}")))?;
        let arena = ShmArena::from_fd(fd, capacity)
            .map_err(|e| PyValueError::new_err(format!("cannot map arena: {e}")))?;
        Ok(Self {
            arena: Arc::new(arena),
        })
    }

    #[getter]
    fn capacity(&self) -> usize {
        self.arena.capacity()
    }

    /// Where the payload region starts; a lease must not begin before it.
    #[getter]
    fn data_offset(&self) -> u64 {
        pyra_spine::DATA_OFFSET as u64
    }

    #[getter]
    fn fd(&self) -> i32 {
        self.arena.as_fd()
    }

    /// Publish `shape` at `offset`. Runs the DLPack guard and then
    /// `pyra_slot_publish`, and returns the new epoch.
    #[pyo3(signature = (slot, offset, shape, dtype))]
    fn publish(
        &self,
        py: Python<'_>,
        slot: usize,
        offset: u64,
        shape: Vec<i64>,
        dtype: &str,
    ) -> PyResult<u64> {
        check_shape(&shape)?;
        let (_, _, bytes) = dtype_of(dtype)
            .ok_or_else(|| PyValueError::new_err(format!("unknown dtype '{dtype}'")))?;
        let mut padded = [0i64; dlpack::MAX_NDIM];
        padded[..shape.len()].copy_from_slice(&shape);
        let spec = LeaseSpec {
            arena_offset: offset,
            ndim: shape.len() as u32,
            dtype_bytes: u32::from(bytes),
            shape: padded,
        };
        let arena = Arc::clone(&self.arena);
        // Publishing is a proof-carrying call through two datums; give the GIL
        // back while it runs.
        let snap = py
            .detach(|| arena.publish(slot, spec))
            .map_err(|e| PyValueError::new_err(format!("publish refused: {e}")))?;
        Ok(snap.epoch)
    }

    /// The epoch of the last successful publish on `slot`.
    fn epoch(&self, slot: usize) -> PyResult<u64> {
        self.snapshot(slot).map(|s| s.epoch)
    }

    /// Raise `ValueError` unless `slot` still carries `epoch`. A caller uses
    /// this to notice that its descriptor was replaced under it.
    #[pyo3(signature = (slot, epoch))]
    fn check_epoch(&self, slot: usize, epoch: u64) -> PyResult<()> {
        let now = self.epoch(slot)?;
        if now != epoch {
            return Err(PyValueError::new_err(format!(
                "slot {slot} moved on: expected epoch {epoch}, found {now}"
            )));
        }
        Ok(())
    }

    /// Copy `data` into the published payload.
    fn write_bytes(&self, py: Python<'_>, slot: usize, data: &[u8]) -> PyResult<usize> {
        let snap = self.snapshot(slot)?;
        let arena = Arc::clone(&self.arena);
        let n = py
            .detach(|| {
                let Some(dst) = arena.data_mut(&snap) else {
                    return Err(PyValueError::new_err(format!(
                        "slot {slot} payload is outside the arena"
                    )));
                };
                if data.len() > dst.len() {
                    return Err(PyValueError::new_err(format!(
                        "slot {slot} holds {} bytes, {} were offered",
                        dst.len(),
                        data.len()
                    )));
                }
                dst[..data.len()].copy_from_slice(data);
                Ok(data.len())
            })?;
        Ok(n)
    }

    /// Copy the published payload out.
    fn read_bytes(&self, py: Python<'_>, slot: usize) -> PyResult<Vec<u8>> {
        let snap = self.snapshot(slot)?;
        let arena = Arc::clone(&self.arena);
        py.detach(|| {
            arena
                .data(&snap)
                .map(|d| d.to_vec())
                .ok_or_else(|| PyValueError::new_err(format!("slot {slot} payload is outside the arena")))
        })
    }

    /// A zero-copy view of the published slot.
    #[pyo3(signature = (slot, dtype))]
    fn view(&self, slot: usize, dtype: &str) -> PyResult<PyraTensorView> {
        let snap = self.snapshot(slot)?;
        if snap.ndim == 0 || snap.ndim as usize > dlpack::MAX_NDIM {
            return Err(PyValueError::new_err(format!(
                "slot {slot} has {} dims",
                snap.ndim
            )));
        }
        let (code, bits, bytes) = dtype_of(dtype)
            .ok_or_else(|| PyValueError::new_err(format!("unknown dtype '{dtype}'")))?;
        if u32::from(bytes) != snap.dtype_bytes {
            return Err(PyValueError::new_err(format!(
                "'{dtype}' is {bytes} bytes, slot {slot} holds {}",
                snap.dtype_bytes
            )));
        }
        let ndim = snap.ndim as usize;
        let shape = snap.shape[..ndim].to_vec();
        Ok(PyraTensorView {
            arena: Arc::clone(&self.arena),
            slot,
            snapshot: snap,
            shape,
            dtype_code: code,
            dtype_bits: bits,
            dtype_name: dtype.to_string(),
        })
    }

    /// Send this arena's descriptor over `sock` (AF_UNIX, SOCK_STREAM).
    fn send_fd(&self, py: Python<'_>, sock: i32) -> PyResult<()> {
        let fd = self.arena.as_fd();
        py.detach(|| fdpass::send_fd(sock, fd))
            .map_err(|e| PyValueError::new_err(format!("cannot send the arena descriptor: {e}")))
    }

    fn __repr__(&self) -> String {
        format!(
            "PyraArena(capacity={}, fd={})",
            self.arena.capacity(),
            self.arena.as_fd()
        )
    }

    // Not part of the public surface: the helpers below need the snapshot.
}

impl PyraArena {
    fn snapshot(&self, slot: usize) -> PyResult<SlotSnapshot> {
        self.arena.snapshot(slot).ok_or_else(|| {
            PyValueError::new_err(format!("slot {slot} is empty or was republished mid-read"))
        })
    }
}

/// A zero-copy view of one published slot.
#[pyclass(module = "pyra_native")]
pub struct PyraTensorView {
    arena: Arc<ShmArena>,
    slot: usize,
    snapshot: SlotSnapshot,
    shape: Vec<i64>,
    dtype_code: u32,
    dtype_bits: u32,
    dtype_name: String,
}

#[pymethods]
impl PyraTensorView {
    /// The address a consumer reads from: the arena mapping plus the lease
    /// offset. No bytes were copied to answer this.
    fn data_ptr(&self) -> PyResult<usize> {
        let Some(bytes) = self.arena.data(&self.snapshot) else {
            return Err(PyValueError::new_err("the span is outside the arena"));
        };
        Ok(bytes.as_ptr() as usize)
    }

    #[getter]
    fn shape(&self) -> Vec<i64> {
        self.shape.clone()
    }

    #[getter]
    fn dtype(&self) -> String {
        self.dtype_name.clone()
    }

    #[getter]
    fn epoch(&self) -> u64 {
        self.snapshot.epoch
    }

    #[getter]
    fn byte_len(&self) -> u64 {
        self.snapshot.byte_len
    }

    /// The DLPack device: `(kDLCPU, 0)`.
    fn __dlpack_device__(&self) -> (i32, i32) {
        (pyra_spine::KDLC_CPU, 0)
    }

    /// Export the view as a `"dltensor"` capsule pointing into the mapping.
    #[pyo3(signature = (stream=None, max_version=None, dl_device=None, copy=None))]
    fn __dlpack__(
        &self,
        py: Python<'_>,
        stream: Option<Py<PyAny>>,
        max_version: Option<(u32, u32)>,
        dl_device: Option<(i32, i32)>,
        copy: Option<bool>,
    ) -> PyResult<Py<PyAny>> {
        let _ = stream;
        if let Some(true) = copy {
            return Err(PyValueError::new_err(
                "pyra views are zero-copy; copy=True is refused",
            ));
        }
        if let Some((device, id)) = dl_device {
            if device != pyra_spine::KDLC_CPU || id != 0 {
                return Err(PyValueError::new_err(format!(
                    "pyra views live on kDLCPU:0; ({device}, {id}) is refused"
                )));
            }
        }
        // `max_version` is the newest DLPack the consumer understands, not a
        // request for that version: refuse only when it is older than what this
        // export speaks.
        if let Some(version) = max_version {
            if version < dlpack::DLPACK_VERSION {
                return Err(PyValueError::new_err(format!(
                    "consumer speaks DLPack {}.{}, this export needs {}.{}",
                    version.0, version.1, dlpack::DLPACK_VERSION.0, dlpack::DLPACK_VERSION.1
                )));
            }
        }
        let Some(bytes) = self.arena.data(&self.snapshot) else {
            return Err(PyValueError::new_err("the span is outside the arena"));
        };
        let data = bytes.as_ptr().cast_mut().cast::<std::ffi::c_void>();
        let strides = self.element_strides()?;
        dlpack::capsule(
            py,
            Arc::clone(&self.arena),
            data,
            DlDataType {
                code: self.dtype_code as u8,
                bits: self.dtype_bits as u8,
                lanes: 1,
            },
            &self.shape,
            &strides,
        )
    }

    /// True while the slot still carries the epoch this view was taken at.
    fn is_current(&self) -> bool {
        self.arena
            .snapshot(self.slot)
            .map(|now| now.epoch == self.snapshot.epoch)
            .unwrap_or(false)
    }

    fn __repr__(&self) -> String {
        format!(
            "PyraTensorView(shape={:?}, dtype={}, byte_len={}, epoch={})",
            self.shape, self.dtype_name, self.snapshot.byte_len, self.snapshot.epoch
        )
    }
}

impl PyraTensorView {
    /// DLPack strides are in elements, not bytes.
    fn element_strides(&self) -> PyResult<Vec<i64>> {
        let mut strides = vec![0i64; self.shape.len()];
        let mut stride: i64 = 1;
        for i in (0..self.shape.len()).rev() {
            strides[i] = stride;
            stride = stride.checked_mul(self.shape[i]).ok_or_else(|| {
                PyValueError::new_err("the shape overflows an element stride")
            })?;
        }
        Ok(strides)
    }
}

/// The module's constants, so a Python caller does not have to guess.
#[pymodule]
fn pyra_native(m: &Bound<'_, PyModule>) -> PyResult<()> {
    m.add_class::<PyraArena>()?;
    m.add_class::<PyraTensorView>()?;
    m.add("DATA_OFFSET", pyra_spine::DATA_OFFSET)?;
    m.add("SLOT_COUNT", pyra_spine::SLOT_COUNT)?;
    m.add("KDLCPU", pyra_spine::KDLC_CPU)?;
    m.add("VERSION", env!("CARGO_PKG_VERSION"))?;
    Ok(())
}
