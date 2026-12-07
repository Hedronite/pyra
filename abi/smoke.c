/* smoke.c: HABIT. Grown from smoke.h; free to change. */
#include "smoke.h"

uint32_t smoke_slot_get(const smoke_slot *s) { return s->_value; }

void smoke_slot_set(smoke_slot *s, uint32_t v) { s->_value = v; }

bool smoke_slot_swap(smoke_slot *a, smoke_slot *b) {
  uint32_t t = a->_value;
  a->_value = b->_value;
  b->_value = t;
  return true;
}
