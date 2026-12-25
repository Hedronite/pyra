/* pyra_ring.h: DATUM. Bounded epoch-fencing ring for 32-byte UDS doorbells.
 *
 * Two cacheline groups: the producer/supervisor metadata (_epoch, _head,
 * _tail, _len) occupies cacheline 0; the 16 fixed-width 16-byte ring_entry
 * descriptors occupy cachelines 1..4 (256 bytes).
 *
 * Entry struct is intentionally named `ring_entry` (not `pyra_ring_entry_t`)
 * matching `slot_lease` in `abi/pyra_slot.h` so Carat's CBMC harness attaches
 * `pyra_ring_invariant` solely to `pyra_ring_t *`.
 *
 * The dialect header is not copied in here: carat resolves "carat.h" through
 * its own include directory. */
#ifndef PYRA_RING_H
#define PYRA_RING_H

#include "carat.h"

#define PYRA_RING_CAP 16u

CARAT_EVIDENCE_FLOOR("law=proven,invariant=proven,total=proven");

typedef struct {
  uint64_t epoch;
  uint32_t slot_idx;
  uint32_t cursor;
} ring_entry;

static_assert(sizeof(ring_entry) == 16, "ring_entry is 16 bytes");

typedef struct {
  alignas(64) uint64_t _epoch;
  uint32_t _head;
  uint32_t _tail;
  uint32_t _len;
  uint32_t _pad0;
  uint8_t _pad[40];
  alignas(64) ring_entry _entries[PYRA_RING_CAP];
} pyra_ring_t;

static_assert(sizeof(pyra_ring_t) == 320, "pyra_ring_t is 64B header + 256B entries");

void pyra_ring_init(pyra_ring_t *r) CARAT_TOTAL
    CARAT_COST("alloc=0,copy=0,dispatch=0,sync=0,atomic=1")
        CARAT_CONCURRENCY("atomic") CARAT_STACK_BOUNDED;

/* Advances _epoch by 1 (wrapping mod 2^64) with release ordering and returns
 * the new epoch. OP_SUBMIT_BATCH pushes and pops synchronously under the
 * daemon mutex, so fencing preserves all committed cursors. */
uint64_t pyra_ring_fence(pyra_ring_t *r) CARAT_TOTAL
    CARAT_COST("alloc=0,copy=0,dispatch=0,sync=0,atomic=2")
        CARAT_CONCURRENCY("atomic") CARAT_STACK_BOUNDED;

/* Enqueues `entry` iff ring epoch and entry.epoch equal `expected_epoch` and
 * space remains; otherwise returns false without modifying observables. */
bool pyra_ring_push(pyra_ring_t *r, uint64_t expected_epoch, ring_entry entry) CARAT_TOTAL
    CARAT_COST("alloc=0,copy=0,dispatch=0,sync=0,atomic=1")
        CARAT_CONCURRENCY("atomic") CARAT_STACK_BOUNDED;

/* Dequeues oldest entry iff ring epoch equals `expected_epoch` and non-empty;
 * otherwise returns false without modifying observables. */
bool pyra_ring_pop(pyra_ring_t *r, uint64_t expected_epoch, ring_entry *out) CARAT_TOTAL
    CARAT_COST("alloc=0,copy=0,dispatch=0,sync=0,atomic=1")
        CARAT_CONCURRENCY("atomic") CARAT_STACK_BOUNDED;

uint64_t pyra_ring_epoch(const pyra_ring_t *r) CARAT_OBSERVER CARAT_TOTAL
    CARAT_COST("alloc=0,copy=0,dispatch=0,sync=0,atomic=1") CARAT_CONCURRENCY("atomic");

uint32_t pyra_ring_len(const pyra_ring_t *r) CARAT_OBSERVER CARAT_TOTAL
    CARAT_COST("alloc=0,copy=0,dispatch=0,sync=0,atomic=0");

uint32_t pyra_ring_head(const pyra_ring_t *r) CARAT_OBSERVER CARAT_TOTAL
    CARAT_COST("alloc=0,copy=0,dispatch=0,sync=0,atomic=0");

uint32_t pyra_ring_tail(const pyra_ring_t *r) CARAT_OBSERVER CARAT_TOTAL
    CARAT_COST("alloc=0,copy=0,dispatch=0,sync=0,atomic=0");

/* ---- Invariant and laws. ---- */

static inline bool pyra_ring_invariant(const pyra_ring_t *r) CARAT_INVARIANT {
  return r->_len <= PYRA_RING_CAP && r->_head < PYRA_RING_CAP && r->_tail < PYRA_RING_CAP &&
         ((r->_head + r->_len) % PYRA_RING_CAP) == r->_tail;
}

static inline bool law_pyra_ring_fence_advances_epoch(pyra_ring_t *r) CARAT_LAW("proposed") {
  uint64_t before = pyra_ring_epoch(r);
  uint64_t after = pyra_ring_fence(r);
  return after == carat_wrap_add_u64(before, 1u) && pyra_ring_epoch(r) == after;
}

static inline bool law_pyra_ring_fence_rejects_stale(pyra_ring_t *r, ring_entry entry)
    CARAT_LAW("proposed") {
  uint64_t old_ep = pyra_ring_epoch(r);
  (void)pyra_ring_fence(r);
  uint64_t ep = pyra_ring_epoch(r);
  uint32_t len = pyra_ring_len(r);
  uint32_t head = pyra_ring_head(r);
  uint32_t tail = pyra_ring_tail(r);
  bool ok = pyra_ring_push(r, old_ep, entry);
  return !ok && pyra_ring_epoch(r) == ep && pyra_ring_len(r) == len &&
         pyra_ring_head(r) == head && pyra_ring_tail(r) == tail;
}

static inline bool law_pyra_ring_fifo(pyra_ring_t *r, ring_entry entry) CARAT_LAW("proposed") {
  pyra_ring_init(r);
  uint64_t ep = pyra_ring_epoch(r);
  entry.epoch = ep;
  if (!pyra_ring_push(r, ep, entry)) return false;
  ring_entry out = {0};
  if (!pyra_ring_pop(r, ep, &out)) return false;
  return out.epoch == entry.epoch && out.slot_idx == entry.slot_idx && out.cursor == entry.cursor &&
         pyra_ring_len(r) == 0u;
}

static inline bool law_pyra_ring_rejected_push_preserves(pyra_ring_t *r, uint64_t expected_epoch,
                                                         ring_entry entry)
    CARAT_LAW("proposed") {
  uint64_t ep0 = pyra_ring_epoch(r);
  uint32_t l0 = pyra_ring_len(r);
  uint32_t h0 = pyra_ring_head(r);
  uint32_t t0 = pyra_ring_tail(r);
  if (pyra_ring_push(r, expected_epoch, entry)) return true;
  return pyra_ring_epoch(r) == ep0 && pyra_ring_len(r) == l0 &&
         pyra_ring_head(r) == h0 && pyra_ring_tail(r) == t0;
}

#endif
