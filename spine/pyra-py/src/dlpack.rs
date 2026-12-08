//! The DLPack capsule.
//!
//! A capsule is a `PyObject` holding one pointer. Ours holds a
//! `DLManagedTensor` that points straight into the arena mapping, and the
//! tensor owns an `Arc<ShmArena>` through its `manager_ctx`, so the mapping
//! outlives every Python handle that produced the capsule. Nothing is copied
//! and nothing leaks: the consumer either calls the deleter, or, when the
//! capsule is discarded unused, the capsule destructor does.

use std::ffi::{c_void, CStr};
use std::sync::Arc;

use pyo3::ffi;
use pyo3::prelude::*;
use pyo3::types::PyAnyMethods;
use pyra_spine::ShmArena;

pub const MAX_NDIM: usize = 8;
pub const DLPACK_VERSION: (u32, u32) = (0, 8);
const CAPSULE_NAME: &CStr = c"dltensor";

/// `DLDevice`: only kDLCPU (1) is produced.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct DlDevice {
    pub device_type: i32,
    pub device_id: i32,
}

/// `DLDataType`.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct DlDataType {
    pub code: u8,
    pub bits: u8,
    pub lanes: u16,
}

/// `DLTensor`.
#[repr(C)]
pub struct DlTensor {
    pub data: *mut c_void,
    pub device: DlDevice,
    pub ndim: i32,
    pub dtype: DlDataType,
    pub shape: *mut i64,
    pub strides: *mut i64,
    pub byte_offset: u64,
}

/// `DLManagedTensor`.
#[repr(C)]
pub struct DlManagedTensor {
    pub dl_tensor: DlTensor,
    pub manager_ctx: *mut c_void,
    pub deleter: Option<unsafe extern "C" fn(*mut DlManagedTensor)>,
}

/// What the tensor keeps alive: the mapping, and the arrays the descriptor
/// points at. Both live as long as the `DLManagedTensor` does.
struct ManagerCtx {
    // Held for its Drop: the mapping must outlive the tensor.
    _arena: Arc<ShmArena>,
    shape: Box<[i64; MAX_NDIM]>,
    strides: Box<[i64; MAX_NDIM]>,
}

unsafe extern "C" fn deleter(tensor: *mut DlManagedTensor) {
    if tensor.is_null() {
        return;
    }
    // SAFETY: the pointer came from `Box::into_raw` in `capsule` below, and the
    // deleter runs at most once per tensor.
    unsafe {
        let owned = Box::from_raw(tensor);
        if !owned.manager_ctx.is_null() {
            drop(Box::from_raw(owned.manager_ctx as *mut ManagerCtx));
        }
    }
}

/// Runs when the capsule itself is destroyed.
///
/// A consumer that took the tensor renames the capsule to `used_dltensor` and
/// owns the deleter from then on, so the destructor must do nothing in that
/// case. An unused capsule still names `dltensor`, and the destructor is the
/// only thing that will ever free the tensor.
unsafe extern "C" fn capsule_destructor(capsule: *mut ffi::PyObject) {
    if capsule.is_null() {
        return;
    }
    // SAFETY: `capsule` is a live capsule.
    unsafe {
        let name = ffi::PyCapsule_GetName(capsule);
        if name.is_null() {
            return;
        }
        if CStr::from_ptr(name) != CAPSULE_NAME {
            return;
        }
        let ptr = ffi::PyCapsule_GetPointer(capsule, CAPSULE_NAME.as_ptr());
        if !ptr.is_null() {
            deleter(ptr.cast::<DlManagedTensor>());
        }
    }
}

/// Build the capsule for one published span.
pub fn capsule(
    py: Python<'_>,
    arena: Arc<ShmArena>,
    data: *mut c_void,
    dtype: DlDataType,
    shape: &[i64],
    strides: &[i64],
) -> PyResult<Py<PyAny>> {
    let ndim = shape.len();
    if ndim == 0 || ndim > MAX_NDIM {
        return Err(pyo3::exceptions::PyValueError::new_err(format!(
            "dlpack export needs 1..={MAX_NDIM} dims, got {ndim}"
        )));
    }
    let mut ctx = Box::new(ManagerCtx {
        _arena: arena,
        shape: Box::new([0; MAX_NDIM]),
        strides: Box::new([0; MAX_NDIM]),
    });
    ctx.shape[..ndim].copy_from_slice(shape);
    ctx.strides[..ndim].copy_from_slice(strides);
    let manager_ctx = Box::into_raw(ctx);

    let tensor = DlManagedTensor {
        dl_tensor: DlTensor {
            data,
            device: DlDevice {
                device_type: pyra_spine::KDLC_CPU,
                device_id: 0,
            },
            ndim: ndim as i32,
            dtype,
            // The descriptor points at the arrays owned by `manager_ctx`; both
            // survive until `deleter` runs.
            shape: manager_ctx.cast::<ManagerCtx>().cast::<i64>(),
            strides: std::ptr::null_mut(),
            byte_offset: 0,
        },
        manager_ctx: manager_ctx.cast(),
        deleter: Some(deleter),
    };
    let mut tensor = Box::new(tensor);
    // `shape` and `strides` are offsets into the context; fix them up now that
    // the boxes have their final addresses.
    let ctx = manager_ctx;
    // SAFETY: `ctx` is a valid ManagerCtx.
    unsafe {
        tensor.dl_tensor.shape = (*ctx).shape.as_mut_ptr();
        tensor.dl_tensor.strides = (*ctx).strides.as_mut_ptr();
    }
    let tensor = Box::into_raw(tensor);

    // SAFETY: the pointer is a valid DLManagedTensor that nobody else owns yet.
    let capsule = unsafe {
        ffi::PyCapsule_New(
            tensor.cast(),
            CAPSULE_NAME.as_ptr(),
            Some(capsule_destructor),
        )
    };
    if capsule.is_null() {
        // SAFETY: the capsule was not created, so we still own the tensor.
        unsafe {
            deleter(tensor);
            ffi::PyErr_Clear();
        }
        return Err(pyo3::exceptions::PyRuntimeError::new_err(
            "could not allocate the DLPack capsule",
        ));
    }
    // SAFETY: `capsule` is a fresh owned reference.
    let bound = unsafe { Bound::<PyAny>::from_owned_ptr(py, capsule) };
    Ok(bound.unbind())
}

