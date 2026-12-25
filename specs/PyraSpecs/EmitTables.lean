import PyraSpecs.Sharding
import PyraSpecs.RngTree

open PyraSpecs.Sharding PyraSpecs.RngTree

def main : IO Unit := do
  let mut shardRows : List String := []
  for r in [0:4] do
    for i in [0:4] do
      let flat := shardEncode 4 r i
      let (dr, di) := shardDecode 4 flat
      shardRows := shardRows ++ [s!"\{\"rank\":{r},\"local_idx\":{i},\"flat\":{flat},\"dec_rank\":{dr},\"dec_idx\":{di}}"]
  let mut peerRows : List String := []
  for rnd in [0:3] do
    for r in [0:4] do
      let peer := collectivePeer 4 rnd r
      peerRows := peerRows ++ [s!"\{\"round\":{rnd},\"rank\":{r},\"peer\":{peer}}"]
  let mut rngRows : List String := []
  for step in [0:4] do
    let k := rngKey 42 (UInt64.ofNat step) 1 0
    rngRows := rngRows ++ [s!"\{\"root_seed\":42,\"step\":{step},\"mb\":1,\"branch\":0,\"key\":\"{k}\"}"]
  IO.println s!"\{\"schema\":\"pyra.tables/1\",\"sharding\":[{",".intercalate shardRows}],\"collective_peers\":[{",".intercalate peerRows}],\"rng\":[{",".intercalate rngRows}]}"
