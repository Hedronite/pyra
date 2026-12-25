namespace PyraSpecs.RngTree

def splitMix64 (x : UInt64) : UInt64 :=
  let z0 := x + 0x9e3779b97f4a7c15
  let z1 := (z0 ^^^ (z0 >>> 30)) * 0xbf58476d1ce4e5b9
  let z2 := (z1 ^^^ (z1 >>> 27)) * 0x94d049bb133111eb
  z2 ^^^ (z2 >>> 31)

def mixCombine (a b : UInt64) : UInt64 :=
  splitMix64 (a ^^^ splitMix64 b)

def rngKey (rootSeed step mb branch : UInt64) : UInt64 :=
  mixCombine (mixCombine rootSeed step) (mixCombine mb branch)

def splitLeft (path : Nat) : Nat := path * 2 + 1
def splitRight (path : Nat) : Nat := path * 2 + 2

theorem splitLeft_ne_splitRight (p1 p2 : Nat) :
    splitLeft p1 ≠ splitRight p2 := by
  unfold splitLeft splitRight
  omega

theorem splitLeft_injective (p1 p2 : Nat) (h : splitLeft p1 = splitLeft p2) : p1 = p2 := by
  unfold splitLeft at h
  omega

theorem splitRight_injective (p1 p2 : Nat) (h : splitRight p1 = splitRight p2) : p1 = p2 := by
  unfold splitRight at h
  omega

theorem rngKey_epoch_invariant (rootSeed step mb branch : UInt64) (epoch1 epoch2 : Nat) :
    (fun (_ : Nat) => rngKey rootSeed step mb branch) epoch1 =
    (fun (_ : Nat) => rngKey rootSeed step mb branch) epoch2 := rfl

end PyraSpecs.RngTree
