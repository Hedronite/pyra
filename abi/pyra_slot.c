/* pyra_slot.c: HABIT. */
#include "pyra_slot.h"

void pyra_slot_init(pyra_slot_t *s) {
  s->_arena_offset = 0u;
  s->_byte_len = 0u;
  s->ndim = 0u;
  s->dtype_bytes = 0u;
  s->_state = PYRA_SLOT_EMPTY;
  s->device_id = PYRA_SLOT_DEVICE_CPU;
  for (uint32_t i = 0; i < PYRA_SLOT_MAX_NDIM; i++) s->shape[i] = 0;
  __atomic_store_n(&s->_epoch, 0u, __ATOMIC_RELEASE);
}

uint64_t pyra_slot_epoch(const pyra_slot_t *s) {
  return __atomic_load_n(&s->_epoch, __ATOMIC_ACQUIRE);
}

uint64_t pyra_slot_arena_offset(const pyra_slot_t *s) { return s->_arena_offset; }

uint64_t pyra_slot_byte_len(const pyra_slot_t *s) { return s->_byte_len; }

uint32_t pyra_slot_state(const pyra_slot_t *s) { return (uint32_t)s->_state; }

bool pyra_slot_publish(pyra_slot_t *s, slot_lease d) {
  if (d.ndim == 0u || d.ndim > PYRA_SLOT_MAX_NDIM) return false;
  if (d.dtype_bytes != 1u && d.dtype_bytes != 2u && d.dtype_bytes != 4u &&
      d.dtype_bytes != 8u)
    return false;
  if (d.arena_offset > d.arena_capacity) return false;
  if (d.byte_len > d.arena_capacity - d.arena_offset) return false;
  for (uint32_t i = 0; i < PYRA_SLOT_MAX_NDIM; i++) {
    if (d.shape[i] < 0) return false;
  }
  uint64_t epoch = __atomic_load_n(&s->_epoch, __ATOMIC_RELAXED);
  s->_arena_offset = d.arena_offset;
  s->_byte_len = d.byte_len;
  s->ndim = (uint8_t)d.ndim;
  s->dtype_bytes = (uint8_t)d.dtype_bytes;
  s->device_id = PYRA_SLOT_DEVICE_CPU;
  for (uint32_t i = 0; i < PYRA_SLOT_MAX_NDIM; i++) s->shape[i] = d.shape[i];
  s->_state = PYRA_SLOT_PUBLISHED;
  __atomic_store_n(&s->_epoch, carat_wrap_add_u64(epoch, 1u), __ATOMIC_RELEASE);
  return true;
}
