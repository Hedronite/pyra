# Twelve theses

These are the working doctrine of Pyra, formerly python-gate. They describe the Level 3 world this repository builds today. The reconciled v1.0 / Level 4 direction is below the theses. It is not yet implemented in this tree.

1. **The Python environment is part of the program.** An interpreter, a set of wheels, and a script are one artifact. Shipping the script alone is a wish.

2. **A lockfile is not a closure.** `uv.lock` pins packages. `flake.lock` pins builders. The closure is the store paths those two proofs evaluate to.

3. **uv owns the expression.** Add, remove, and pin through `pyproject.toml` / `uv.lock`. Do not hand-translate the lock into `python3Packages`. Do not edit lockfiles by hand.

4. **Nix is the gate.** Nothing enters the world except through evaluation. If it does not evaluate, it is not a dependency.

5. **`mkVirtualEnv` / `withPackages` builds a world.** Individual packages are not a product. The aggregated environment is.

6. **`mkApplication` / `wrapProgram` locks the door.** The virtualenv is an implementation detail. The product is a wrapped binary.

7. **Wrapping is FFI.** The ABI of the program is the store path, not `LD_LIBRARY_PATH`, not the host `libstdc++`, not a hope that the wheel matches the machine.

8. **Eval is the critic.** Tests that run against a second venv are reviewing a different play. `nix flake show`, import inside the declared env, `nix run`.

9. **The product is `nix run`.** A green `uv sync` is a proof of packages. The product is the closed world a stranger can run without becoming you.

10. **nix-ld is the FHS lie.** It is Level 2: useful for unpatched binaries, unsafe as a default, and never bit-identical. On NixOS use `NIX_LD` / `NIX_LD_LIBRARY_PATH`. Never set `LD_LIBRARY_PATH` as the default.

11. **One Python set.** `devShells.default` and `packages.default` share the same interpreter and the same uv2nix overlay. Editables on the shell are a lens, not a second world. The peace treaty (`UV_NO_SYNC`, `UV_PYTHON`, `UV_PYTHON_DOWNLOADS=never`, unset `PYTHONPATH`) is how they stay one.

12. **What this template builds today is Level 3.** Pure Python. No native extension in the closure. Level 4 — a 6-plane closed-world ML runtime (Carat C23 ABI, Lean 4 proofs, Rust spine/PyO3, Gleam OTP PID 1, Python `uv2nix` co-processor, optional Metal/CUDA) — is the target direction. Level 2 is still not bit-identical.

## Where Level 4 goes (v1.0 Direction)

The same Nix gate, inverted for fault isolation and split-horizon verification. Earlier sketches considered Bend 2 alongside a Python control plane; v1.0 retires Bend 2 and separates six strict planes:

- **Carat (C23)** for bit-exact, zero-allocation shared-memory descriptors, epoch fencing, and DLPack guards, checked by Carat's Clang 23 extractor, Rust judge, CBMC 6.11 prover, and law mutation.
- **Lean 4** (`lenianiva/lean4-nix` + `lean4checker`) for unbounded-$N$ sharding bijections, collective schedule deadlock proofs, and crash-invariant `RngTree` laws at build time (emitting static tables, never linking `libleanshared` into the memory spine), plus an isolated runtime RLVR verifier pool.
- **Rust** (`crane` + `PyO3`/`maturin`) as the star-topology FFI hub owning persistent cross-platform host SHM (`memfd` on Linux, `shm_open` + `SCM_RIGHTS` on Darwin) and zero-copy host DLPack handoff.
- **Gleam (BEAM/OTP)** (`arnarg/nix-gleam`) as PID 1 process supervisor with zero native NIFs, communicating over framed 32-byte Unix domain socket doorbells.
- **Python (`uv2nix`)** as the sealed GPU compute co-processor (`@pyra.*` SDK, PyTorch/JAX/MLX/Triton), with explicit CPU (`default`), Apple Silicon (`aarch64-darwin.metal`), and Linux NVIDIA (`x86_64-linux.cuda`, sealed `DT_RUNPATH`) closure modes.

The pure-Python Level 3 template (`templates.default`), the peace treaty, and `uv sync --locked` stay preserved as Pyra evolves across milestones M0–M4. Dense contiguous linear algebra stays in PyTorch, JAX, or MLX; synchronous fault-tolerant NCCL communicator recovery is explicitly deferred past v1.0.
