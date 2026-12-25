"""Pure-Python implementations matching Pyra's Lean 4 proofs (`specs/PyraSpecs/`).

Zero external dependencies. Verified bit-for-bit against
`packages.pyra-specs/share/pyra/tables.json` (`schema: "pyra.tables/1"`).
"""

from __future__ import annotations

import json
import os

MASK64 = (1 << 64) - 1


def shard_encode(local_len: int, rank: int, local_idx: int) -> int:
    """Encode `(rank, local_idx)` into flat token index."""
    return rank * local_len + local_idx


def shard_decode(local_len: int, t: int) -> tuple[int, int]:
    """Decode flat token index into `(rank, local_idx)`."""
    return (t // local_len, t % local_len)


def collective_peer(world_size: int, round_idx: int, rank: int) -> int:
    """Deterministic deadlock-free bipartite ring peer for `(world_size, round, rank)`."""
    return (rank + round_idx + 1) % world_size


def split_mix64(x: int) -> int:
    """Pure 64-bit SplitMix64 mixing function matching `PyraSpecs.RngTree.splitMix64`."""
    z0 = (x + 0x9E3779B97F4A7C15) & MASK64
    z1 = ((z0 ^ (z0 >> 30)) * 0xBF58476D1CE4E5B9) & MASK64
    z2 = ((z1 ^ (z1 >> 27)) * 0x94D049BB133111EB) & MASK64
    return (z2 ^ (z2 >> 31)) & MASK64


def mix_combine(a: int, b: int) -> int:
    """Combine two 64-bit keys using SplitMix64."""
    return split_mix64((a & MASK64) ^ split_mix64(b & MASK64))


def rng_key(root_seed: int, step: int, mb: int, branch: int) -> int:
    """Restart-invariant deterministic PRNG key matching `PyraSpecs.RngTree.rngKey`."""
    return mix_combine(
        mix_combine(root_seed, step),
        mix_combine(mb, branch),
    )


def verify_tables(path: str | os.PathLike[str]) -> dict[str, int]:
    """Assert 100% parity against emitted Lean 4 `pyra.tables/1` JSON."""
    with open(path, encoding="utf-8") as f:
        data = json.load(f)

    if data.get("schema") != "pyra.tables/1":
        raise ValueError(f"unexpected tables schema: {data.get('schema')!r}")

    sharding = data["sharding"]
    for row in sharding:
        r = row["rank"]
        i = row["local_idx"]
        flat = shard_encode(4, r, i)
        dec_r, dec_i = shard_decode(4, flat)
        if flat != row["flat"] or dec_r != row["dec_rank"] or dec_i != row["dec_idx"]:
            raise ValueError(f"sharding parity mismatch on {row!r}: got {(flat, dec_r, dec_i)}")

    peers = data["collective_peers"]
    for row in peers:
        peer = collective_peer(4, row["round"], row["rank"])
        if peer != row["peer"]:
            raise ValueError(f"collective_peers mismatch on {row!r}: got {peer}")

    rng_rows = data["rng"]
    for row in rng_rows:
        got = str(rng_key(row["root_seed"], row["step"], row["mb"], row["branch"]))
        if got != row["key"]:
            raise ValueError(f"rng parity mismatch on {row!r}: got {got!r}")

    return {
        "sharding": len(sharding),
        "collective_peers": len(peers),
        "rng": len(rng_rows),
    }
