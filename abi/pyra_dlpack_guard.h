/* pyra_dlpack_guard.h: DATUM. Admission for a host DLPack view over an arena.
 *
 * The guard is arithmetic only: given the descriptor a caller intends to hand
 * to a consumer, it says whether that descriptor is a contiguous host span
 * that lies inside the arena it claims. Nothing here allocates, and nothing
 * here touches memory the caller owns. */
#ifndef PYRA_DLPACK_GUARD_H
#define PYRA_DLPACK_GUARD_H

#include "carat.h"

#define PYRA_DLPACK_MAX_NDIM 8u
/* DLPack device_type: only host-addressable memory is accepted. */
#define PYRA_DLPACK_KDLC_CPU 1u
#define PYRA_DLPACK_KDLC_CUDA_HOST 3u

CARAT_EVIDENCE_FLOOR("law=proven,invariant=proven,total=proven");

/* One DLPack view as the exporter would describe it. Byte strides, not
 * element strides: the wire format carries bytes. */
typedef struct {
  int32_t device_type;
  int32_t device_id;
  int32_t ndim;
  int32_t dtype_bits;
  int32_t lanes;
  uint64_t byte_offset;
  uint64_t byte_len;
  uint64_t arena_capacity;
  int64_t shape[PYRA_DLPACK_MAX_NDIM];
  int64_t stride_bytes[PYRA_DLPACK_MAX_NDIM];
} dlpack_span;

/* True when `d` is a contiguous host span of the arena: a host device, a
 * shape of at most eight non-negative dims, one lane, byte strides that follow
 * the shape, and a byte length that fits the capacity at its offset. Every
 * multiply and subtraction is checked, so a hostile descriptor is refused
 * rather than wrapping into an in-bounds lie. */
bool pyra_dlpack_guard_accepts(dlpack_span d) CARAT_TOTAL CARAT_STACK_BOUNDED
    CARAT_COST("alloc=0,copy=0,dispatch=0,sync=0") CARAT_CONCURRENCY("sequential");

/* ---- Laws. ---- */

/* Law: an accepted view fits the arena it names. */
static inline bool law_pyra_dlpack_guard_fits(dlpack_span d) CARAT_LAW("proposed") {
  if (!pyra_dlpack_guard_accepts(d)) return true;
  return d.byte_offset <= d.arena_capacity && d.byte_len <= d.arena_capacity - d.byte_offset;
}

/* Law: an accepted view is host memory with one lane per element. */
static inline bool law_pyra_dlpack_guard_is_host(dlpack_span d) CARAT_LAW("proposed") {
  if (!pyra_dlpack_guard_accepts(d)) return true;
  return (d.device_type == (int32_t)PYRA_DLPACK_KDLC_CPU ||
          d.device_type == (int32_t)PYRA_DLPACK_KDLC_CUDA_HOST) &&
         d.lanes == 1;
}

/* Law: an accepted view is a shape the guard can describe at all. */
static inline bool law_pyra_dlpack_guard_shape_wellformed(dlpack_span d) CARAT_LAW("proposed") {
  if (!pyra_dlpack_guard_accepts(d)) return true;
  return d.ndim >= 1 && d.ndim <= (int32_t)PYRA_DLPACK_MAX_NDIM &&
         (d.dtype_bits == 8 || d.dtype_bits == 16 || d.dtype_bits == 32 ||
          d.dtype_bits == 64) &&
         d.shape[0] >= 0 && d.shape[PYRA_DLPACK_MAX_NDIM - 1u] >= 0;
}

/* Law: a device that is not host-addressable is refused, always. */
static inline bool law_pyra_dlpack_guard_refuses_foreign(dlpack_span d) CARAT_LAW("proposed") {
  if (d.device_type == (int32_t)PYRA_DLPACK_KDLC_CPU ||
      d.device_type == (int32_t)PYRA_DLPACK_KDLC_CUDA_HOST)
    return true;
  return !pyra_dlpack_guard_accepts(d);
}

/* Law: a byte length wider than the guard models is refused. */
static inline bool law_pyra_dlpack_guard_refuses_wide_spans(dlpack_span d) CARAT_LAW("proposed") {
  if (d.byte_len <= (uint64_t)UINT32_MAX) return true;
  return !pyra_dlpack_guard_accepts(d);
}

/* Law: a span with more than one lane per element is refused. */
static inline bool law_pyra_dlpack_guard_refuses_lanes(dlpack_span d) CARAT_LAW("proposed") {
  if (d.lanes == 1) return true;
  return !pyra_dlpack_guard_accepts(d);
}

#endif
