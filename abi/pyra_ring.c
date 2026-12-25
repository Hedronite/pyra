/* pyra_ring.c: HABIT. */
#include "pyra_ring.h"

void pyra_ring_init(pyra_ring_t *r) {
  r->_head = 0u;
  r->_tail = 0u;
  r->_len = 0u;
  r->_pad0 = 0u;
  for (uint32_t i = 0u; i < 40u; i++) r->_pad[i] = 0u;
  for (uint32_t i = 0u; i < PYRA_RING_CAP; i++) r->_entries[i] = (ring_entry){0};
  __atomic_store_n(&r->_epoch, 1u, __ATOMIC_RELEASE);
}

uint64_t pyra_ring_fence(pyra_ring_t *r) {
  uint64_t cur = __atomic_load_n(&r->_epoch, __ATOMIC_RELAXED);
  uint64_t next = carat_wrap_add_u64(cur, 1u);
  __atomic_store_n(&r->_epoch, next, __ATOMIC_RELEASE);
  return next;
}

bool pyra_ring_push(pyra_ring_t *r, uint64_t expected_epoch, ring_entry entry) {
  uint64_t cur = __atomic_load_n(&r->_epoch, __ATOMIC_ACQUIRE);
  if (cur != expected_epoch || entry.epoch != expected_epoch || r->_len >= PYRA_RING_CAP) {
    return false;
  }
  r->_entries[r->_tail] = entry;
  r->_tail = (r->_tail + 1u) % PYRA_RING_CAP;
  r->_len += 1u;
  return true;
}

bool pyra_ring_pop(pyra_ring_t *r, uint64_t expected_epoch, ring_entry *out) {
  uint64_t cur = __atomic_load_n(&r->_epoch, __ATOMIC_ACQUIRE);
  if (cur != expected_epoch || r->_len == 0u) return false;
  *out = r->_entries[r->_head];
  r->_head = (r->_head + 1u) % PYRA_RING_CAP;
  r->_len -= 1u;
  return true;
}

uint64_t pyra_ring_epoch(const pyra_ring_t *r) {
  return __atomic_load_n(&r->_epoch, __ATOMIC_ACQUIRE);
}

uint32_t pyra_ring_len(const pyra_ring_t *r) { return r->_len; }

uint32_t pyra_ring_head(const pyra_ring_t *r) { return r->_head; }

uint32_t pyra_ring_tail(const pyra_ring_t *r) { return r->_tail; }
