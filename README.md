![Pyra: a gold faceted pyramid with a flame, beside the word Pyra](docs/brand/pyra-social-preview.jpg)

# Pyra

**Formerly [python-gate](https://github.com/Hedronite/python-gate).** The repository moved to [Hedronite/pyra](https://github.com/Hedronite/pyra); GitHub still redirects the old URL.

Pyra is a closed-world hybrid runtime for Python, aimed at ML work. Nix is the gate. uv owns the expression. `nix run` is the product.

**This is a GitHub template.** Use it as *Use this template*, or:

```bash
nix flake new -t github:Hedronite/pyra ./my-app
```

What this tree builds today is **Level 3**: pure Python, one virtualenv, a wrapped application (`templates.default`). The **v1.0 / Level 4** closed-world 6-plane ML runtime direction (Nix + Carat C23 + Lean 4 + Rust spine + Gleam OTP + Python co-processor, plus Apple Silicon Metal and Linux CUDA modes) is described below. It is not yet implemented in this tree.

`mkVirtualEnv` / `withPackages` builds a world; `mkApplication` / `wrapProgram` locks the door; nix-ld is the FHS lie (Level 2).

A Python shop that is not on NixOS still `uv sync`s from `uv.lock`. A Nix user or CI `nix develop`s and `nix run .#`s the same closure. Two proofs: `uv.lock` (packages) and `flake.lock` (builders). **A lockfile is not a closure.**

This repository is the working example *and* the cloneable template.

## The ladder

| Level | What you have | Where it stands |
| --- | --- | --- |
| 0 | Host Python, `pip install` | No lock, no world, no product |
| 1 | `uv.lock` / `poetry.lock` | Packages are pinned. Builders are still the host. Not a closure |
| 2 | nix-ld / steam-run / `LD_LIBRARY_PATH` | A wheel can run. This is the FHS lie: not bit-identical |
| **3** | **uv2nix `mkVirtualEnv` + `mkApplication`. This template, today** | Pure Python. The closure is the product |
| 4 | The same closed-world Nix gate, extended into a 6-plane ML runtime | Direction only. Carat (C23) ABI + Lean 4 proofs + Rust spine/PyO3 + Gleam OTP supervision + Python compute co-processor + optional Metal/CUDA. Not yet in this tree |

Level 2 can run a wheel. It is not a closed world. It is not bit-identical.

## Direction (v1.0 / Level 4)

Pyra's Level 4 evolution retires the earlier Bend 2 sketch and expands the Nix closed-world gate into a **6-plane ML runtime** for asynchronous RLVR, synthetic kernel generation, and reproducible training/inference — while **preserving Level 3 (`templates.default` and `uv sync --locked`)** for pure-Python projects.

Nothing in this section is implemented in this repository yet. Read it as the reconciled target architecture before Milestone M0 begins.

### Six planes, strict boundaries

- **Plane 0 — Nix (Gate):** Unifies `flake.lock`, `uv.lock`, `Cargo.lock`, `lake-manifest.json`, `manifest.toml`, and `datum.lock` into per-plane cached derivations. Preserves `templates.default` (Level 3) alongside three compute closures: CPU (`default`), Apple Silicon local GPU (`aarch64-darwin.metal`), and Linux NVIDIA (`x86_64-linux.cuda`, sealed `DT_RUNPATH` + `addDriverRunpath`).
- **Plane 1 — Carat C23 (Leaf / Physical ABI):** Consumes `carat` as a pinned flake input to verify zero-allocation shared-memory slot/ring descriptors and DLPack guards (`abi/pyra_*.{h,c}`) via Carat's Clang 23 extractor, Rust judge, CBMC 6.11 prover, and law mutation — plus a daemonized systems RLVR grading oracle.
- **Plane 2 — Lean 4 (Unbounded Laws & Verifier):** Build-time proofs over arbitrary world size $N$ (sharding bijections, deadlock-free collective schedules, crash-invariant `RngTree`, built via `lenianiva/lean4-nix` + `lean4checker`) emitting static build-time tables, plus an isolated runtime formal RLVR verifier pool.
- **Plane 3 — Rust (Star-Topology Spine):** `pyra-spine` owns persistent host POSIX shared memory across worker crashes (Linux `memfd_create` with THP fallback; Darwin `shm_open` + `SCM_RIGHTS`); `pyra-py` exposes zero-copy host DLPack (`kDLCPU` / `kDLCUDAHost`) via PyO3/maturin; `pyra-verifier` isolates untrusted Lean/Carat grading in separate OS processes.
- **Plane 4 — Gleam / BEAM OTP (PID 1 Control Plane):** Built via `arnarg/nix-gleam` + `beamPackages.erlang` with **zero native NIFs**. Supervises `pyra-spine`, `pyra-verifier`, and per-GPU Python workers over framed 32-byte Unix domain socket doorbells, enforcing preemptive rollout timeouts and epoch fencing.
- **Plane 5 — Python (`uv2nix` Compute Co-Processor):** Demoted from process orchestrator to GPU compute worker (`@pyra.*` SDK, PyTorch/JAX/MLX/Triton over zero-copy host DLPack).

### Co-evolution milestones (with Carat)

Pyra and Carat co-evolve vertically so `nix flake check` and `nix run` stay green at every step:

- **M0 (Nix-ify & Wire):** Nix-package Carat (LLVM 23, CBMC 6.11, `lib.buildDatum`) on Darwin + `x86_64-linux`, pull Carat into Pyra's flake, and verify a smoke Carat datum while keeping Level 3 and `uv sync --locked` green.
- **M1 & M1.5 (Verified Spine, DLPack Pulse, & `carat-ffi`):** Land `abi/pyra_slot` + `abi/pyra_dlpack_guard`, cross-platform `pyra-spine` SHM, `pyra-py` (`crane` + `maturin` + `uv2nix`), zero-copy host `torch.Tensor` DLPack handoff, and generated safe Rust `carat-ffi` bindings.
- **M2 (Gleam PID 1 & Crash Immunity):** Add `control/` OTP supervisor with zero NIFs and framed 32B doorbells; verify `SIGKILL` chaos recovery replays unpublished batches bit-identically.
- **M3 (Lean 4 Gate & `pyra-verifier`):** Wire `specs/` build-time proofs (`lenianiva/lean4-nix`) and the isolated runtime Lean verifier pool (following a Lean version-alignment spike for `leo3`).
- **M4a & M4b (Metal/CUDA Closures & RLVR):** Ship `aarch64-darwin.metal`, `x86_64-linux.cuda` (`DT_RUNPATH` verified in CI), `@pyra.*` SDK, two-speed Carat RLVR grading, and live multi-GPU Linux RLVR validation.

The peace treaty, closed-world discipline, and Level 3 pure-Python path stay. Level 2 (`nix-ld` / `LD_LIBRARY_PATH`) stays a named escape hatch.

If you are cloning the template today, you are cloning **Level 3**.

## Init

```bash
# GitHub template, or:
nix flake new -t github:Hedronite/pyra ./my-app
cd ./my-app

# Rename the project when you clone it:
# - pyproject.toml [project] name and [project.scripts]
# - src/<module>/
# - tool.uv.build-backend.module-name
# - projectName in flake.nix
# This repo keeps a python-gate script and a python_gate module as aliases
# for the old name. Drop both in your project.
uv lock
```

Without Nix (inner loop):

```bash
uv sync
uv run pyra
```

`uv run python-gate` runs the same entry point. That alias exists so the old script name keeps working.

With Nix (same world, locked door):

```bash
nix develop          # store venv + peace treaty
nix run .#           # the product; network-free
```

`nix run .#python-gate` is the same product under the old app name.

## Add a dependency

uv writes the expression. Nix consumes it. Do not hand-translate `uv.lock` into `python3Packages`.

```bash
uv add httpx         # or any pure-Python wheel uv2nix can eat
git add uv.lock pyproject.toml
nix run .#           # rebuilds the world from the new lock
git add flake.lock   # only if flake inputs moved
git commit
```

Commit **both** lockfiles. `uv.lock` pins packages. `flake.lock` pins builders. Either one alone is a story, not a closure.

## Peace treaty (dev shell)

The Nix shell and uv share one interpreter. They do not share authority over the environment.

| Variable | Value | Why |
| --- | --- | --- |
| `UV_NO_SYNC` | `1` | uv must not provision a second venv |
| `UV_PYTHON` | the Nix interpreter | one Python set |
| `UV_PYTHON_DOWNLOADS` | `never` | Nix owns the interpreter |
| `PYTHONPATH` | unset in `shellHook` | kill nixpkgs `PYTHONPATH` leakage |

On NixOS, if you must run an **unpatched** FHS binary, set `NIX_LD` and `NIX_LD_LIBRARY_PATH` (nix-ld). **Never set `LD_LIBRARY_PATH` as the default.** That is a Level 2 leak into a Level 3 world.

## Closed-world rules

These keep the Level 3 world one world. They are the rules of what this template builds today.

- One venv: the store env. A `.venv` beside it is a second world. Inside `nix develop`, that is what a bare `uv run` grows.
- uv + uv2nix. poetry2nix is unmaintained.
- Level 2 (nix-ld / `LD_LIBRARY_PATH`) is not bit-identical.
- `uv.lock` and `flake.lock` are generated. They are not hand-edited.
- Dependencies enter through uv. They are not a hand-written `python3Packages` translation.
- On NixOS, `LD_LIBRARY_PATH` is not the default. An unpatched FHS binary uses `NIX_LD` and `NIX_LD_LIBRARY_PATH`.

## Agent grading

A change is done when all of these pass:

1. **Flake eval.** `nix flake show` lists `packages.<system>.default`, `apps.<system>.default`, `devShells.<system>.default`, and `templates.default`. Systems: `x86_64-linux`, `aarch64-linux`, `aarch64-darwin` (nixos-unstable dropped Intel Macs). `apps.python-gate` is the old app name, still present.
2. **Import inside the declared env.** `nix develop --command python -c "import pyra, python_gate, rich"` succeeds. `python_gate` is the alias of `pyra`.
3. **`uv sync --locked`.** The non-Nix inner loop still reproduces from `uv.lock`. `uv run pyra` and `uv run python-gate` both run.
4. **Same closure.** `nix run .#` and `nix develop` use the same Python set (same interpreter, same uv2nix overlay). The product is the wrapped application, not a hope.

CI on `ubuntu-latest` runs `nix build` / `nix run` (Determinate Nix) and `uv sync --locked` (setup-uv). Green means both proofs held, not that one was skipped.

Future Carat datum and Lean 4 proof checks join this grading list as milestones M0–M3 land; they are not part of Level 3 grading today.

## Names

| | Current | Alias kept |
| --- | --- | --- |
| Distribution | `pyra` | |
| Import | `import pyra` | `import python_gate` |
| Console script | `pyra` | `python-gate` |
| `nix run` | `nix run .#` (`apps.default` runs `bin/pyra`) | `nix run .#python-gate` |
| Flake check | `pyra-runs` | `python-gate-runs` (same derivation) |
| Template | `templates.default` | URL is `github:Hedronite/pyra`. The output name is `default` |

`packages.default`, `devShells.default`, and `templates.default` kept their attribute names.

## Example app

`src/pyra` is a console script plus `rich`. `src/python_gate` re-exports it. `nix run .#` prints versions and `square(12)` — a pure function, no HTTP. That is the point: the closure is enough.

## Further reading

Short doctrine, and the Level 4 notes: [`docs/theses.md`](docs/theses.md).

Upstream builders (2026 map — do not use last year's):

- [uv](https://docs.astral.sh/uv/)
- [uv2nix](https://pyproject-nix.github.io/uv2nix/)
- [pyproject.nix](https://pyproject-nix.github.io/pyproject.nix/)
- [pyproject-build-systems](https://github.com/pyproject-nix/build-system-pkgs)

## License

MIT. Copyright Hedronite 2026.
