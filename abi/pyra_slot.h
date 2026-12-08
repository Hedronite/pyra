/* pyra_slot.h: DATUM. One published tensor slot in a shared arena.
 *
 * Two cache lines, on purpose. The producer owns cacheline 0 and writes the
 * descriptor there; the consumer owns cacheline 1 and reads the shape. A
 * reader takes the epoch with an acquire load, reads, then re-reads the epoch
 * to see whether a publish landed underneath it.
 *
 * The dialect header is not copied in here: carat resolves "carat.h" through
 * its own include directory. */
#ifndef PYRA_SLOT_H
#define PYRA_SLOT_H

#include "carat.h"

#define PYRA_SLOT_MAX_NDIM 8u
#define PYRA_SLOT_EMPTY 0u
#define PYRA_SLOT_PUBLISHED 1u
#define PYRA_SLOT_DEVICE_CPU 0u

CARAT_EVIDENCE_FLOOR("law=proven,invariant=proven,total=proven");

/* What a producer hands over in one publish. It lives outside the slot so the
 * slot stays exactly two cache lines. */
typedef struct {
  uint64_t arena_offset;
  uint64_t byte_len;
  uint64_t arena_capacity;
  uint32_t ndim;
  uint32_t dtype_bytes;
  int64_t shape[PYRA_SLOT_MAX_NDIM];
} slot_lease;

/* Cacheline 0: the descriptor the producer rewrites on every publish. */
typedef struct {
  alignas(64) uint64_t _epoch;
  uint64_t _arena_offset;
  uint64_t _byte_len;
  uint8_t ndim;
  uint8_t dtype_bytes;
  uint8_t _state;
  uint8_t device_id;
  uint8_t _pad[36];
  /* Cacheline 1: the shape, written before the epoch releases it. */
  alignas(64) int64_t shape[PYRA_SLOT_MAX_NDIM];
} pyra_slot_t;

static_assert(sizeof(pyra_slot_t) == 128, "pyra_slot_t is exactly two 64-byte cache lines");

void pyra_slot_init(pyra_slot_t *s) CARAT_TOTAL
    CARAT_COST("alloc=0,copy=0,dispatch=0,sync=0,atomic=1")
        CARAT_CONCURRENCY("atomic") CARAT_STACK_BOUNDED;

uint64_t pyra_slot_epoch(const pyra_slot_t *s) CARAT_OBSERVER CARAT_TOTAL
    CARAT_COST("alloc=0,copy=0,dispatch=0,sync=0,atomic=1") CARAT_CONCURRENCY("atomic");

uint64_t pyra_slot_arena_offset(const pyra_slot_t *s) CARAT_OBSERVER CARAT_TOTAL
    CARAT_COST("alloc=0,copy=0,dispatch=0,sync=0,atomic=0");

uint64_t pyra_slot_byte_len(const pyra_slot_t *s) CARAT_OBSERVER CARAT_TOTAL
    CARAT_COST("alloc=0,copy=0,dispatch=0,sync=0,atomic=0");

uint32_t pyra_slot_state(const pyra_slot_t *s) CARAT_OBSERVER CARAT_TOTAL
    CARAT_COST("alloc=0,copy=0,dispatch=0,sync=0,atomic=0");

/* Lease the slot to `d`. Returns false, leaving every observable field alone,
 * when the span does not fit the arena or the descriptor is not a shape. */
bool pyra_slot_publish(pyra_slot_t *s, slot_lease d) CARAT_TOTAL
    CARAT_COST("alloc=0,copy=0,dispatch=0,sync=0,atomic=2")
        CARAT_CONCURRENCY("atomic") CARAT_STACK_BOUNDED;

/* ---- Invariant and laws. ---- */

/* An empty slot promises nothing; a published slot is always well formed. */
static inline bool pyra_slot_invariant(const pyra_slot_t *s) CARAT_INVARIANT {
  if (s->_state == PYRA_SLOT_EMPTY) return true;
  if (s->_state != PYRA_SLOT_PUBLISHED) return false;
  if (s->ndim == 0u || s->ndim > PYRA_SLOT_MAX_NDIM) return false;
  if (s->dtype_bytes != 1u && s->dtype_bytes != 2u && s->dtype_bytes != 4u &&
      s->dtype_bytes != 8u)
    return false;
  for (uint32_t i = 0; i < PYRA_SLOT_MAX_NDIM; i++) {
    if (s->shape[i] < 0) return false;
  }
  return true;
}

/* Law: a published span lies inside the arena it was leased against. */
static inline bool law_pyra_slot_publish_bounds(pyra_slot_t *s, slot_lease d) CARAT_LAW("proposed") {
  if (!pyra_slot_publish(s, d)) return true;
  uint64_t offset = pyra_slot_arena_offset(s);
  return pyra_slot_state(s) == PYRA_SLOT_PUBLISHED && offset <= d.arena_capacity &&
         pyra_slot_byte_len(s) <= d.arena_capacity - offset;
}

/* Law: a refused publish changes nothing a reader can observe. */
static inline bool law_pyra_slot_rejected_publish_preserves(pyra_slot_t *s,
                                                            slot_lease d) CARAT_LAW("proposed") {
  uint64_t before_epoch = pyra_slot_epoch(s);
  uint64_t before_offset = pyra_slot_arena_offset(s);
  uint64_t before_len = pyra_slot_byte_len(s);
  uint32_t before_state = pyra_slot_state(s);
  if (pyra_slot_publish(s, d)) return true;
  return pyra_slot_epoch(s) == before_epoch &&
         pyra_slot_arena_offset(s) == before_offset &&
         pyra_slot_byte_len(s) == before_len && pyra_slot_state(s) == before_state;
}

/* Law: every successful publish advances the epoch by exactly one. */
static inline bool law_pyra_slot_publish_advances_epoch(pyra_slot_t *s,
                                                        slot_lease d) CARAT_LAW("proposed") {
  uint64_t before = pyra_slot_epoch(s);
  if (!pyra_slot_publish(s, d)) return true;
  return pyra_slot_epoch(s) == carat_wrap_add_u64(before, 1u);
}

/* Law: a rejected publish is rejected for a reason a caller can name. */
static inline bool law_pyra_slot_rejects_bad_descriptor(pyra_slot_t *s,
                                                        slot_lease d) CARAT_LAW("proposed") {
  if (pyra_slot_publish(s, d)) return true;
  return d.ndim == 0u || d.ndim > PYRA_SLOT_MAX_NDIM ||
         (d.dtype_bytes != 1u && d.dtype_bytes != 2u && d.dtype_bytes != 4u &&
          d.dtype_bytes != 8u) ||
         d.arena_offset > d.arena_capacity ||
         d.byte_len > d.arena_capacity - d.arena_offset ||
         d.shape[0] < 0 || d.shape[1] < 0 || d.shape[2] < 0 || d.shape[3] < 0 ||
         d.shape[4] < 0 || d.shape[5] < 0 || d.shape[6] < 0 || d.shape[7] < 0;
}

#endif
