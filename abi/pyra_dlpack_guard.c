/* pyra_dlpack_guard.c: HABIT. */
#include "pyra_dlpack_guard.h"

static bool dtype_bits_ok(int32_t bits) {
  return bits == 8 || bits == 16 || bits == 32 || bits == 64;
}

/* A host tensor over one arena is bounded by a 32-bit span; anything wider is
 * refused rather than wrapping. That also keeps the arithmetic provable. */
bool pyra_dlpack_guard_accepts(dlpack_span d) {
  if (d.device_type != (int32_t)PYRA_DLPACK_KDLC_CPU &&
      d.device_type != (int32_t)PYRA_DLPACK_KDLC_CUDA_HOST)
    return false;
  if (d.ndim < 1 || d.ndim > (int32_t)PYRA_DLPACK_MAX_NDIM) return false;
  if (!dtype_bits_ok(d.dtype_bits)) return false;
  if (d.lanes != 1) return false;
  if (d.byte_len > (uint64_t)UINT32_MAX) return false;
  for (uint32_t i = 0; i < PYRA_DLPACK_MAX_NDIM; i++) {
    if (d.shape[i] < 0 || d.shape[i] > (int64_t)UINT32_MAX) return false;
  }
  for (uint32_t i = 0; i < PYRA_DLPACK_MAX_NDIM; i++) {
    if (d.stride_bytes[i] < 0 || d.stride_bytes[i] > (int64_t)UINT32_MAX) return false;
  }
  uint32_t ndim = (uint32_t)d.ndim;
  /* Walk from the fastest axis outward: the last stride is one element, and
   * each slower axis is the next one times its extent. */
  uint32_t expect = (uint32_t)d.dtype_bits / 8u;
  for (uint32_t k = 0; k < PYRA_DLPACK_MAX_NDIM; k++) {
    if (k >= ndim) continue;
    uint32_t i = ndim - 1u - k;
    if ((uint32_t)d.stride_bytes[i] != expect) return false;
    uint32_t next = 0;
    if (__builtin_mul_overflow(expect, (uint32_t)d.shape[i], &next)) return false;
    expect = next;
  }
  if (d.byte_len != (uint64_t)expect) return false;
  if (d.byte_offset > d.arena_capacity) return false;
  if (d.byte_len > d.arena_capacity - d.byte_offset) return false;
  return true;
}
