namespace PyraSpecs.Sharding

def shardEncode (localLen rank localIdx : Nat) : Nat :=
  rank * localLen + localIdx

def shardDecode (localLen t : Nat) : Nat × Nat :=
  (t / localLen, t % localLen)

theorem shardDecode_encode (localLen rank localIdx : Nat) (hl : localIdx < localLen) :
    shardDecode localLen (shardEncode localLen rank localIdx) = (rank, localIdx) := by
  unfold shardDecode shardEncode
  have hpos : 0 < localLen := Nat.lt_of_le_of_lt (Nat.zero_le _) hl
  have hdiv : (rank * localLen + localIdx) / localLen = rank := by
    rw [Nat.mul_comm, Nat.mul_add_div hpos, Nat.div_eq_of_lt hl, Nat.add_zero]
  have hmod : (rank * localLen + localIdx) % localLen = localIdx := by
    rw [Nat.mul_comm, Nat.mul_add_mod, Nat.mod_eq_of_lt hl]
  rw [hdiv, hmod]

theorem shardEncode_decode (localLen t : Nat) :
    shardEncode localLen (shardDecode localLen t).1 (shardDecode localLen t).2 = t := by
  unfold shardEncode shardDecode
  rw [Nat.mul_comm]
  exact Nat.div_add_mod t localLen

theorem shardDecode_bounds (worldSize localLen t : Nat)
    (ht : t < worldSize * localLen) (hpos : 0 < localLen) :
    (shardDecode localLen t).1 < worldSize ∧ (shardDecode localLen t).2 < localLen := by
  unfold shardDecode
  constructor
  · exact Nat.div_lt_of_lt_mul (by rwa [Nat.mul_comm])
  · exact Nat.mod_lt t hpos

def collectivePeer (worldSize round rank : Nat) : Nat :=
  (rank + round + 1) % worldSize

theorem collectivePeer_lt (worldSize round rank : Nat) (hw : 0 < worldSize) :
    collectivePeer worldSize round rank < worldSize :=
  Nat.mod_lt _ hw

theorem collectivePeer_ne_self (worldSize round rank : Nat)
    (hr : rank < worldSize) (hround : round + 1 < worldSize) :
    collectivePeer worldSize round rank ≠ rank := by
  unfold collectivePeer
  intro heq
  have hsum_lt : rank + (round + 1) < worldSize + worldSize := Nat.add_lt_add hr hround
  by_cases hlt : rank + (round + 1) < worldSize
  · have hmod : (rank + round + 1) % worldSize = rank + round + 1 :=
      Nat.mod_eq_of_lt (by omega)
    omega
  · have hge : worldSize ≤ rank + round + 1 := by omega
    have hsub : rank + round + 1 - worldSize < worldSize := by omega
    have hmod : (rank + round + 1) % worldSize = rank + round + 1 - worldSize := by
      rw [Nat.mod_eq_sub_mod hge, Nat.mod_eq_of_lt hsub]
    omega

theorem collectivePeer_injective (worldSize round r1 r2 : Nat)
    (h1 : r1 < worldSize) (h2 : r2 < worldSize) (hround : round + 1 < worldSize)
    (heq : collectivePeer worldSize round r1 = collectivePeer worldSize round r2) :
    r1 = r2 := by
  unfold collectivePeer at heq
  by_cases c1 : r1 + round + 1 < worldSize <;> by_cases c2 : r2 + round + 1 < worldSize
  · rw [Nat.mod_eq_of_lt c1, Nat.mod_eq_of_lt c2] at heq; omega
  · rw [Nat.mod_eq_of_lt c1, Nat.mod_eq_sub_mod (by omega), Nat.mod_eq_of_lt (by omega)] at heq; omega
  · rw [Nat.mod_eq_sub_mod (by omega), Nat.mod_eq_of_lt (by omega), Nat.mod_eq_of_lt c2] at heq; omega
  · rw [Nat.mod_eq_sub_mod (by omega), Nat.mod_eq_of_lt (by omega),
        Nat.mod_eq_sub_mod (by omega), Nat.mod_eq_of_lt (by omega)] at heq; omega

end PyraSpecs.Sharding
