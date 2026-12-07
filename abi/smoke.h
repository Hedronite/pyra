/* smoke.h: DATUM. The pyra M0 Carat smoke module (single-segment stem).
 *
 * Every line here is the signed surface: `carat datum` hashes the canonical
 * AST (comments and layout excluded) for acceptance. The implementation
 * (smoke.c) grows from this file and may change freely; this file may not.
 */
#ifndef SMOKE_H
#define SMOKE_H

#include "carat.h"

CARAT_EVIDENCE_FLOOR("law=proven,total=proven");

/* A slot holds one unsigned value. The field is opaque by convention: only
 * smoke.c reads or writes it (rule CARAT-PRIV-001). The layout is in the
 * datum so a slot lives on the stack with no allocation. */
typedef struct {
  uint32_t _value;
} smoke_slot;

uint32_t smoke_slot_get(const smoke_slot *s) CARAT_OBSERVER CARAT_TOTAL;

void smoke_slot_set(smoke_slot *s, uint32_t v) CARAT_TOTAL
    CARAT_COST("alloc=0,copy=0,dispatch=0,sync=0") CARAT_CONCURRENCY("sequential");

bool smoke_slot_swap(smoke_slot *a, smoke_slot *b) CARAT_TOTAL
    CARAT_COST("alloc=0,copy=0,dispatch=0,sync=0")
        CARAT_CONCURRENCY("sequential") CARAT_STACK_BOUNDED;

/* ---- Law: pure predicate over the public surface. ---- */

static inline bool law_smoke_slot_set_reads_back(smoke_slot s, uint32_t v) CARAT_LAW("proposed") {
  smoke_slot t = s;
  smoke_slot_set(&t, v);
  return smoke_slot_get(&t) == v;
}

#endif
