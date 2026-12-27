{
  description = "Pyra (formerly python-gate): closed-world Python. Nix is the gate, uv owns the expression";

  inputs = {
    # Pinned to the exact nixpkgs revision locked by Hedronite/carat (M0):
    # carries llvmPackages_23 23.1.5 and cbmc 6.11.0.
    nixpkgs.url = "github:NixOS/nixpkgs/c555305170f8bdcc9d420912c04cdf3d6d61d08c";
    # Carat M1.5 flake (C dialect judge). Exact commit, never a branch or path.
    carat = {
      url = "github:Hedronite/carat/26d33601a161fbc1a2fa540b358b197f550f5250";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # Rust packaging for the shared-memory spine.
    crane.url = "github:ipetkov/crane";

    pyproject-nix = {
      url = "github:pyproject-nix/pyproject.nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    uv2nix = {
      url = "github:pyproject-nix/uv2nix";
      inputs.pyproject-nix.follows = "pyproject-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    pyproject-build-systems = {
      url = "github:pyproject-nix/build-system-pkgs";
      inputs.pyproject-nix.follows = "pyproject-nix";
      inputs.uv2nix.follows = "uv2nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      carat,
      crane,
      pyproject-nix,
      uv2nix,
      pyproject-build-systems,
      ...
    }:
    let
      inherit (nixpkgs) lib;
      # The Carat datums this tree proves. Each one is a pure Nix build: datum
      # diff, CBMC proof, static check, then a verified static archive under
      # $out/lib. Exported as packages so the Rust spine can link them.
      datumPackages = forAllSystems (system: {
        carat-smoke = carat.lib.${system}.buildDatum {
          name = "smoke";
          src = ./abi;
          header = "smoke.h";
          impl = "smoke.c";
          lockfile = ./abi/datum.lock;
        };
        carat-pyra-slot = carat.lib.${system}.buildDatum {
          name = "pyra_slot";
          src = ./abi;
          header = "pyra_slot.h";
          impl = "pyra_slot.c";
          lockfile = ./abi/datum.lock;
        };
        carat-pyra-dlpack-guard = carat.lib.${system}.buildDatum {
          name = "pyra_dlpack_guard";
          src = ./abi;
          header = "pyra_dlpack_guard.h";
          impl = "pyra_dlpack_guard.c";
          lockfile = ./abi/datum.lock;
        };
        carat-pyra-ring = carat.lib.${system}.buildDatum {
          name = "pyra_ring";
          src = ./abi;
          header = "pyra_ring.h";
          impl = "pyra_ring.c";
          lockfile = ./abi/datum.lock;
        };
      });
      # The Rust spine links the two Carat archives by name, so the build
      # script is handed their datum bundle directories (containing `lib/` and
      # `share/carat/<name>.rs`) rather than individual paths.
      rustPackages = forAllSystems (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
          craneLib = crane.mkLib pkgs;
          datums = datumPackages.${system};
          commonArgs = {
            src = craneLib.cleanCargoSource ./.;
            cargoLock = ./Cargo.lock;
            pname = "pyra-spine";
            version = "0.1.0";
            strictDeps = true;
            nativeBuildInputs = [ pkgs.pkg-config ];
          };
          # Datum bundle directories are passed only to derivations that compile
          # or link the spine, never to `buildDepsOnly`, so datum edits do not
          # invalidate the Cargo dependency cache.
          datumEnv = {
            PYRA_SLOT_DATUM_DIR = "${datums.carat-pyra-slot}";
            PYRA_DLPACK_GUARD_DATUM_DIR = "${datums.carat-pyra-dlpack-guard}";
            PYRA_RING_DATUM_DIR = "${datums.carat-pyra-ring}";
          };
          # `buildDepsOnly` runs `cargo test --no-run`, which links the whole
          # workspace and hits pyra-py's unresolved extension symbols. Prebuild
          # the dependencies only, and let the real test run below do the work.
          cargoArtifacts = craneLib.buildDepsOnly (commonArgs // { doCheck = false; });
          pyraNativeWheel = craneLib.mkCargoDerivation (
            commonArgs
            // datumEnv
            // {
              inherit cargoArtifacts;
              pname = "pyra-native-wheel";
              nativeBuildInputs = commonArgs.nativeBuildInputs ++ [
                pkgs.maturin
                pkgs.python3
              ];
              buildPhaseCargoCommand = "maturin build --release --offline --locked --manifest-path spine/pyra-py/Cargo.toml --out dist";
              installPhaseCommand = ''
                mkdir -p $out
                cp dist/*.whl $out/
              '';
              doNotPostBuildInstallCargoBinaries = true;
              doNotLinkInheritedArtifacts = true;
              # maturin drives cargo; there is no separate cargo phase to check.
              doCheck = false;
            }
          );
          # The wheel, unpacked into the layout a Python environment expects.
          # This is the package a python set points at, so the module is found
          # the same way any other installed distribution would be.
          pyraNative = pkgs.stdenv.mkDerivation {
            pname = "pyra-native";
            version = "0.1.0";
            dontUnpack = true;
            nativeBuildInputs = [ pkgs.unzip ];
            installPhase = ''
              mkdir -p $out/${pkgs.python3.sitePackages}
              unzip -q ${pyraNativeWheel}/pyra_native-*.whl -d $out/${pkgs.python3.sitePackages}
            '';
          };
        in
        {
          # Scoped to the Rust crate: pyra-py is a cdylib whose extension
          # symbols are resolved by the Python interpreter at import time, so it
          # is packaged by maturin instead (see pyra-py below).
          pyra-spine = craneLib.buildPackage (
            commonArgs
            // datumEnv
            // {
              inherit cargoArtifacts;
              cargoExtraArgs = "-p pyra-spine --bin pyra-spine";
              # The package is an artifact, not a gate: its tests run in
              # checks.pyra-spine-test, which is scoped and does run them.
              # Without this, buildPackage would `cargo test` the whole
              # workspace and fail to link pyra-py.
              doCheck = false;
            }
          );
          # The bridge is exercised from Python (checks.pyra-dlpack-torch); a
          # cargo test binary cannot link an extension module, so the Rust test
          # run is scoped to the spine crate itself.
          pyra-spine-test = craneLib.cargoTest (
            commonArgs
            // datumEnv
            // {
              inherit cargoArtifacts;
              cargoTestExtraArgs = "-p pyra-spine";
              # Explicit, because `commonArgs` is shared: the test run is a
              # check, and a check that quietly skips is worse than no check.
              doCheck = true;
              # A check does not produce artifacts for anyone to reuse.
              doInstallCargoArtifacts = false;
            }
          );
          inherit pyraNativeWheel pyraNative;
          pyra-py = pyraNativeWheel;
          pyra-native = pyraNative;
          pyra-dlpack-torch = pkgs.stdenv.mkDerivation {
            pname = "pyra-dlpack-torch";
            version = "0.1.0";
            dontUnpack = true;
            nativeBuildInputs = [
              (pkgs.python3.withPackages (ps: [
                ps.torch
                ps.pytest
                ps.numpy
              ]))
            ];
            # The wheel is not in nixpkgs, so point the interpreter at it the
            # same way an installed distribution would be found.
            PYTHONPATH = "${pyraNative}/${pkgs.python3.sitePackages}";
            buildPhase = ''
              runHook preBuild
              python -m pytest -q -p no:cacheprovider ${./tests/test_dlpack_torch.py}
              runHook postBuild
            '';
            installPhase = ''
              mkdir -p $out
              touch $out/pass
            '';
          };
        }
      );

      # nixos-unstable (26.11+) dropped x86_64-darwin. Intel Macs: stay on
      # `uv sync` (Level 1) or pin nixpkgs-26.05-darwin.
      systems = [
        "x86_64-linux"
        "aarch64-linux"
        "aarch64-darwin"
      ];
      forAllSystems = lib.genAttrs systems;

      # Rename this when you clone the template, along with [project] name,
      # [project.scripts], src/<module>/, and tool.uv.build-backend.module-name.
      # `python-gate` / `python_gate` are compatibility aliases for the old name.
      projectName = "pyra";

      workspace = uv2nix.lib.workspace.loadWorkspace { workspaceRoot = ./.; };

      overlay = workspace.mkPyprojectOverlay {
        # Wheels "just work" more often than sdists. Per-package overrides still win.
        sourcePreference = "wheel";
      };

      # Same Python set for packages.default and (editable overlay on top) devShells.default.
      pythonSets = forAllSystems (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
          python = pkgs.python3;
        in
        (pkgs.callPackage pyproject-nix.build.packages {
          inherit python;
        }).overrideScope
          (
            lib.composeManyExtensions [
              pyproject-build-systems.overlays.wheel
              overlay
              # The native bridge is built from Rust, not from uv.lock, so it
              # joins the set here. pyproject.toml and uv.lock stay untouched:
              # `uv sync --locked` still describes exactly the pure-Python tree.
              (final: prev: {
                pyra-native = rustPackages.${system}.pyra-native;
              })
            ]
          )
      );

      pyraVenvs = forAllSystems (
        system:
        pythonSets.${system}.mkVirtualEnv "${projectName}-env" (
          workspace.deps.default // { pyra-native = [ ]; }
        )
      );

      # Isolated Lean 4 4.35.0 specs, pure KernelGate, and static tables.json.
      # pkgs.lean4 stays strictly inside specsPackages (never in commonArgs,
      # devShells.default, pyra-spine, pyra-control, or Carat datums).
      specsPackages = forAllSystems (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
        in
        {
          pyra-specs = pkgs.stdenv.mkDerivation {
            pname = "pyra-specs";
            version = "0.1.0";
            src = ./specs;
            nativeBuildInputs = [
              pkgs.lean4
              pkgs.makeWrapper
            ];
            buildPhase = ''
              runHook preBuild
              export HOME=$TMPDIR/home
              mkdir -p "$HOME" build/PyraSpecs
              PREFIX=$(lean --print-prefix)
              LIBDIR=$(lean --print-libdir)
              export LEAN_SYSROOT="$PREFIX"
              export LEAN_PATH="$PWD/build:$LIBDIR"

              lean -o build/PyraSpecs/Sharding.olean -c build/Sharding.c PyraSpecs/Sharding.lean
              lean -o build/PyraSpecs/RngTree.olean -c build/RngTree.c PyraSpecs/RngTree.lean

              lean -c build/EmitTables.c PyraSpecs/EmitTables.lean
              leanc -O2 -o build/emit_tables build/Sharding.c build/RngTree.c build/EmitTables.c
              ./build/emit_tables > build/tables.json

              lean -c build/KernelGate.c PyraSpecs/KernelGate.lean
              leanc -O2 -o build/pyra-kernel-gate build/KernelGate.c -lleanshared -Wl,-rpath,"$LIBDIR"
              ./build/pyra-kernel-gate PyraSpecs.Sharding PyraSpecs.RngTree
              runHook postBuild
            '';
            installPhase = ''
              runHook preInstall
              LIBDIR=$(lean --print-libdir)
              mkdir -p "$out/lib/lean/PyraSpecs" "$out/share/pyra" "$out/bin"
              cp build/PyraSpecs/Sharding.olean "$out/lib/lean/PyraSpecs/"
              cp build/PyraSpecs/RngTree.olean "$out/lib/lean/PyraSpecs/"
              cp build/tables.json "$out/share/pyra/tables.json"
              cp build/pyra-kernel-gate "$out/bin/pyra-kernel-gate"
              wrapProgram "$out/bin/pyra-kernel-gate" \
                --set-default LEAN_SYSROOT "${pkgs.lean4}" \
                --set-default LEAN_PATH "$out/lib/lean:$LIBDIR"
              runHook postInstall
            '';
          };
        }
      );

      # Isolated persistent Lean 4 4.35.0 verifier OS daemon.
      # pkgs.lean4 stays strictly inside specsPackages / verifierPackages / verifier checks.
      verifierPackages = forAllSystems (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
          specs = specsPackages.${system}.pyra-specs;
        in
        {
          pyra-verifier = pkgs.stdenv.mkDerivation {
            pname = "pyra-verifier";
            version = "0.1.0";
            src = ./verifier;
            nativeBuildInputs = [
              pkgs.lean4
              pkgs.makeWrapper
            ];
            buildPhase = ''
              runHook preBuild
              export HOME=$TMPDIR/home
              mkdir -p "$HOME" build
              PREFIX=$(lean --print-prefix)
              LIBDIR=$(lean --print-libdir)
              export LEAN_SYSROOT="$PREFIX"
              export LEAN_PATH="${specs}/lib/lean:$LIBDIR"

              lean -c build/PyraVerifier.c PyraVerifier.lean
              leanc -O2 -o build/pyra-verifier build/PyraVerifier.c -lleanshared -Wl,-rpath,"$LIBDIR"
              runHook postBuild
            '';
            installPhase = ''
              runHook preInstall
              LIBDIR=$(lean --print-libdir)
              mkdir -p "$out/bin"
              cp build/pyra-verifier "$out/bin/pyra-verifier"
              wrapProgram "$out/bin/pyra-verifier" \
                --set-default LEAN_SYSROOT "${pkgs.lean4}" \
                --set-default LEAN_PATH "${specs}/lib/lean:$LIBDIR"
              runHook postInstall
            '';
          };
        }
      );

      # Platform-scoped Apple Silicon Metal closure (aarch64-darwin only).
      # Uses cached nixpkgs torch 2.15.0 + numpy + mlx 0.32.4 without touching uv.lock.
      metalPackages = forAllSystems (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
        in
        lib.optionalAttrs (system == "aarch64-darwin") (
          let
            metalPython = pkgs.python314.withPackages (ps: [
              ps.torch
              ps.numpy
              ps.mlx
              ps.rich
            ]);
            pyraNative = rustPackages.${system}.pyra-native;
          in
          {
            metal = pkgs.runCommand "pyra-metal" {
              nativeBuildInputs = [ pkgs.makeWrapper ];
            } ''
              mkdir -p "$out/bin"
              makeWrapper "${metalPython}/bin/python3" "$out/bin/pyra-metal-smoke" \
                --set PYTHONPATH "${pyraNative}/${pkgs.python314.sitePackages}:${self}/src" \
                --add-flags "-m pyra.ml_smoke"
            '';
          }
        )
      );

      # Platform-scoped sealed Linux CUDA runtime probe (x86_64-linux only).
      # Strictly isolated unfree cudaPkgs (cuda_cudart only, NEVER torchWithCuda).
      cudaOutPackages = forAllSystems (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
        in
        lib.optionalAttrs (system == "x86_64-linux") (
          let
            cudaPkgs = import nixpkgs {
              inherit system;
              config.allowUnfree = true;
            };
            cudart = cudaPkgs.cudaPackages.cuda_cudart;
            probeSrc = pkgs.writeText "pyra_cuda_probe.c" ''
              #include <cuda_runtime.h>
              #include <stdio.h>
              #include <string.h>
              int main(int argc, char **argv) {
                if (argc > 1 && strcmp(argv[1], "--check-abi") == 0) {
                  printf("pyra-cuda-probe abi=ok cudart_header=%d\n", CUDART_VERSION);
                  return 0;
                }
                int ver = 0;
                cudaError_t err = cudaRuntimeGetVersion(&ver);
                if (err != cudaSuccess) {
                  fprintf(stderr, "cudaRuntimeGetVersion failed: %s\n", cudaGetErrorString(err));
                  return 1;
                }
                printf("pyra-cuda-probe runtime=%d\n", ver);
                return 0;
              }
            '';
          in
          {
            cuda = pkgs.stdenv.mkDerivation {
              pname = "pyra-cuda";
              version = "0.1.0";
              dontUnpack = true;
              nativeBuildInputs = [
                pkgs.patchelf
                cudaPkgs.addDriverRunpath
              ];
              buildInputs = [ cudart ];
              buildPhase = ''
                runHook preBuild
                INC="${cudart}/include"
                if [ -d "${cudart}/lib64" ]; then
                  LIB="${cudart}/lib64"
                else
                  LIB="${cudart}/lib"
                fi
                test -f "$INC/cuda_runtime.h"
                test -d "$LIB"
                ls "$LIB"/libcudart.so* >/dev/null
                $CC -O2 -I"$INC" ${probeSrc} -L"$LIB" -Wl,-rpath,"$LIB" -lcudart -o pyra-cuda-probe
                runHook postBuild
              '';
              installPhase = ''
                runHook preInstall
                mkdir -p "$out/bin"
                cp pyra-cuda-probe "$out/bin/pyra-cuda-probe"
                addDriverRunpath "$out/bin/pyra-cuda-probe"
                runHook postInstall
              '';
            };
          }
        )
      );

      # Zero-NIF, zero-Hex-dependency Gleam PID 1 OTP 28 supervision tree.
      controlPackages = forAllSystems (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
        in
        {
          pyra-control = pkgs.stdenv.mkDerivation {
            pname = "pyra-control";
            version = "0.1.0";
            src = ./control;
            nativeBuildInputs = [
              pkgs.gleam
              pkgs.beamPackages.erlang
              pkgs.makeWrapper
            ];
            buildPhase = ''
              runHook preBuild
              export HOME=$TMPDIR/home
              mkdir -p "$HOME"
              gleam build --target erlang
              gleam export erlang-shipment
              runHook postBuild
            '';
            installPhase = ''
              runHook preInstall
              mkdir -p "$out/lib/pyra-control" "$out/bin"
              cp -r build/erlang-shipment/. "$out/lib/pyra-control/"
              cat > "$out/bin/pyra-control" <<EOF
              #!${pkgs.bash}/bin/bash
              set -euo pipefail
              PA_ARGS=()
              for ebin in "$out/lib/pyra-control"/*/ebin; do
                PA_ARGS+=(-pa "\$ebin")
              done
              exec ${pkgs.beamPackages.erlang}/bin/erl "\''${PA_ARGS[@]}" -noshell -eval 'pyra_control:main().' -extra "\$@"
              EOF
              chmod +x "$out/bin/pyra-control"
              wrapProgram "$out/bin/pyra-control"                 --prefix PATH : "${lib.makeBinPath [ pkgs.beamPackages.erlang pkgs.coreutils ]}"
              runHook postInstall
            '';
          };
        }
      );
    in
    {
      # `nix flake new -t github:Hedronite/pyra`
      # Output name is `default`.
      templates.default = {
        path = ./.;
        description = "Pyra (formerly python-gate): closed-world Python. Nix is the gate, uv owns the expression";
        welcomeText = ''
          # Pyra

          Formerly python-gate.
          Nix is the gate. uv owns the expression. `nix run` is the product.

          - Non-Nix: `uv sync` then `uv run pyra`
            (`uv run python-gate` is the same script)
          - Nix / CI: `nix develop` and `nix run .#`

          This template is Level 3 (pure Python). Level 4 is a direction,
          not a feature of this tree.
          Commit both lockfiles. A lockfile is not a closure.
          See README.md for the ladder, the peace treaty, and agent grading.
        '';
      };

      packages = forAllSystems (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
          pythonSet = pythonSets.${system};
          inherit (pkgs.callPackages pyproject-nix.build.util { }) mkApplication;
        in
        {
          # mkVirtualEnv builds the world; mkApplication locks the door.
          default = mkApplication {
            venv = pyraVenvs.${system};
            package = pythonSet.${projectName};
          };
        }
        // datumPackages.${system}
        // {
          inherit (rustPackages.${system}) pyra-spine pyra-py pyra-native;
          inherit (controlPackages.${system}) pyra-control;
          inherit (specsPackages.${system}) pyra-specs;
          inherit (verifierPackages.${system}) pyra-verifier;
        }
        // metalPackages.${system}
        // cudaOutPackages.${system}
      );

      apps = forAllSystems (system: {
        default = {
          type = "app";
          program = "${self.packages.${system}.default}/bin/${projectName}";
        };
        # Former name. Same product as `default`.
        python-gate = {
          type = "app";
          program = "${self.packages.${system}.default}/bin/python-gate";
        };
      });

      devShells = forAllSystems (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
          pythonSet = pythonSets.${system}.overrideScope (
            workspace.mkEditablePyprojectOverlay { root = "$REPO_ROOT"; }
          );
          virtualenv = pythonSet.mkVirtualEnv "${projectName}-dev-env" (
            workspace.deps.all // { pyra-native = [ ]; }
          );
        in
        {
          default = pkgs.mkShell {
            packages = [
              virtualenv
              pkgs.uv
              pkgs.git
            ];

            # Peace treaty: Nix owns the interpreter and the world.
            # uv may rewrite uv.lock; it must not invent a second venv.
            env = {
              UV_NO_SYNC = "1";
              UV_PYTHON = pythonSet.python.interpreter;
              UV_PYTHON_DOWNLOADS = "never";
            };

            shellHook = ''
              unset PYTHONPATH
              export REPO_ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
            '';
          };
        }
      );

      checks = forAllSystems (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
          app = self.packages.${system}.default;
          pyraRuns = pkgs.runCommand "pyra-runs" { } ''
            ${app}/bin/pyra > $out
            # Compat script. Same entry point as pyra.
            ${app}/bin/python-gate > /dev/null
          '';
          pyraControl = controlPackages.${system}.pyra-control;
          pyraSpine = rustPackages.${system}.pyra-spine;
          pyraPython = "${pyraVenvs.${system}}/bin/python";
          pyraM2Chaos = pkgs.runCommand "pyra-m2-chaos" {
            nativeBuildInputs = [
              pyraControl
              pyraSpine
              pkgs.python3
              pkgs.coreutils
            ];
          } ''
            set -euo pipefail
            nifs=$(find ${pyraControl} \( -name '*.so' -o -name '*.dylib' \))
            if [ -n "$nifs" ]; then
              echo "ERROR: NIF binaries found in pyra-control:" >&2
              echo "$nifs" >&2
              exit 1
            fi
            python3 - << 'PYEOF'
import hashlib, json, os, signal, socket, struct, subprocess, sys, time

CONTROL = "${pyraControl}/bin/pyra-control"
SPINE = "${pyraSpine}/bin/pyra-spine"
PYTHON = "${pyraPython}"
TMP = os.environ["TMPDIR"]

FRAME = struct.Struct("!BBHQII12s")
OP_PING, OP_PONG, OP_SUBMIT, OP_STALE = 1, 2, 4, 6

def xchg(sock_path, op, wid, epoch, slot, cursor, trace):
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
        s.settimeout(5.0)
        s.connect(sock_path)
        s.sendall(FRAME.pack(op, wid, 0, epoch, slot, cursor, trace))
        buf = bytearray()
        while len(buf) < 32:
            chunk = s.recv(32 - len(buf))
            assert chunk, "unexpected EOF"
            buf.extend(chunk)
        return FRAME.unpack(bytes(buf))

def expected_digest(n):
    d = b"\x00" * 12
    for c in range(n):
        t = hashlib.sha256(f"pyra-batch-v1:{c}".encode()).digest()[:12]
        d = hashlib.sha256(d + c.to_bytes(4, "big") + t).digest()[:12]
    return d.hex()

def wait_for_int(path, timeout=15.0):
    deadline = time.time() + timeout
    while time.time() < deadline:
        if os.path.exists(path):
            txt = open(path).read().strip()
            if txt:
                return int(txt)
        time.sleep(0.02)
    raise AssertionError(f"timed out waiting for {path}")

s1 = os.path.join(TMP, "p1.sock")
s2 = os.path.join(TMP, "p2.sock")
assert len(s1) <= 103 and len(s2) <= 103, f"socket too long: {len(s1)} {len(s2)}"

# Clean reference run (6 batches, no kill).
ref = subprocess.run(
    [CONTROL, "--socket", s1, "--total-batches", "6",
     "--spine-bin", SPINE, "--python-bin", PYTHON],
    check=True, capture_output=True, text=True, timeout=60,
)
ref_lines = [ln for ln in ref.stdout.splitlines() if ln.strip()]
assert len(ref_lines) == 1, f"expected 1 JSON line, got {ref.stdout!r}"
ref_sum = json.loads(ref_lines[0])
assert ref_sum["restarts"] == 0, ref_sum
assert ref_sum["initial_epoch"] == 1, ref_sum
assert ref_sum["final_epoch"] == 1, ref_sum
assert ref_sum["committed_batches"] == 6, ref_sum
assert not os.path.exists(s1), "p1.sock not unlinked"
ref_digest = ref_sum["digest_hex"]
assert ref_digest == expected_digest(6), (ref_digest, expected_digest(6))

# Live SIGKILL chaos run (6 batches, kill worker paused at cursor 3).
# Deterministic handshake: --fenced-file holds worker #2 respawn until
# stale epoch-1 rejection is verified, then --release-file lets it finish.
worker_pid_file = os.path.join(TMP, "worker.pid")
spine_pid_file = os.path.join(TMP, "spine.pid")
fenced_file = os.path.join(TMP, "fenced.epoch")
release_file = os.path.join(TMP, "release.go")
chaos = subprocess.Popen(
    [CONTROL, "--socket", s2, "--total-batches", "6",
     "--spine-bin", SPINE, "--python-bin", PYTHON,
     "--pause-on-cursor", "3", "--ready-file", worker_pid_file,
     "--pause-ms", "5000", "--spine-pid-file", spine_pid_file,
     "--fenced-file", fenced_file, "--release-file", release_file],
    stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
)
try:
    spine_pid = wait_for_int(spine_pid_file)
    worker_pid = wait_for_int(worker_pid_file)
    os.kill(spine_pid, 0)
    os.kill(worker_pid, signal.SIGKILL)

    fenced_epoch = wait_for_int(fenced_file)
    assert fenced_epoch >= 2, f"expected fenced epoch >= 2, got {fenced_epoch}"

    # Confirm OP_PING observes the fenced epoch before injecting stale doorbell.
    op, _, _, ep, _, _, _ = xchg(s2, OP_PING, 0, 0, 0, 0, b"\x00" * 12)
    assert op == OP_PONG and ep >= 2, (op, ep)

    # Synthetic stale epoch-1 doorbell must be rejected with OP_ERR_STALE_EPOCH (0x06).
    st_op, _, _, st_ep, _, _, _ = xchg(s2, OP_SUBMIT, 1, 1, 3, 3, b"\xaa" * 12)
    assert st_op == OP_STALE and st_ep >= 2, (st_op, st_ep)

    # Release worker #2 to replay cursors 3..5 under the fenced epoch.
    tmp_rel = release_file + ".tmp"
    with open(tmp_rel, "w") as rf:
        rf.write("go\n")
    os.replace(tmp_rel, release_file)

    out, err = chaos.communicate(timeout=45)
    assert chaos.returncode == 0, f"chaos rc={chaos.returncode} stdout={out!r} stderr={err!r}"
finally:
    if chaos.poll() is None:
        chaos.kill()
        chaos.wait(timeout=5)

chaos_lines = [ln for ln in out.splitlines() if ln.strip()]
assert len(chaos_lines) == 1, f"expected 1 JSON line, got {out!r} stderr={err!r}"
chaos_sum = json.loads(chaos_lines[0])
assert chaos_sum["spine_pid"] == spine_pid, (chaos_sum, spine_pid)
assert chaos_sum["restarts"] >= 1, chaos_sum
assert chaos_sum["final_epoch"] >= 2, chaos_sum
assert chaos_sum["committed_batches"] == 6, chaos_sum
assert chaos_sum["digest_hex"] == ref_digest, (chaos_sum["digest_hex"], ref_digest)
assert not os.path.exists(s1), "p1.sock leaked"
assert not os.path.exists(s2), "p2.sock leaked"

with open(os.environ["out"], "w") as f:
    json.dump({"ok": True, "committed_batches": 6, "digest_hex": ref_digest, "zero_nifs": True}, f, sort_keys=True)
    f.write("\n")
PYEOF
          '';
        in
        {
          pyra-runs = pyraRuns;
          # Former check attribute. Same derivation as pyra-runs.
          python-gate-runs = pyraRuns;
          # Carat datums: datum diff, CBMC proof, static check, then a verified
          # archive. Pure sandbox, zero network, zero Bun.
          inherit (datumPackages.${system}) carat-smoke carat-pyra-slot carat-pyra-dlpack-guard carat-pyra-ring;
          inherit (rustPackages.${system}) pyra-spine-test pyra-dlpack-torch;
          pyra-m2-chaos = pyraM2Chaos;
          # Platform-scoped accelerator checks (F7).
        }
        // lib.optionalAttrs (system == "aarch64-darwin") {
          pyra-metal-smoke = pkgs.runCommand "pyra-metal-smoke-check" {
            nativeBuildInputs = [
              metalPackages.${system}.metal
              pkgs.python314
            ];
          } ''
            set -euo pipefail
            OUT=$(${metalPackages.${system}.metal}/bin/pyra-metal-smoke --device auto --steps 5)
            echo "$OUT"
            ${pkgs.python314}/bin/python3 - "$OUT" "${specsPackages.${system}.pyra-specs}/share/pyra/tables.json" "${self}/src/pyra/specs.py" << 'PYEOF'
import importlib.util, json, sys
_spec = importlib.util.spec_from_file_location("pyra_specs", sys.argv[3])
_mod = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(_mod)
verify_tables = _mod.verify_tables

res = json.loads(sys.argv[1])
assert res["ok"] is True, res
assert res["loss_decreased"] is True, res
assert res["dlpack_zero_copy"] is True, res
assert res["mlx_available"] is True, res
counts = verify_tables(sys.argv[2])
assert counts == {"sharding": 16, "collective_peers": 12, "rng": 4}, counts

# Strictly deterministic summary so --rebuild is bit-for-bit reproducible.
import os
with open(os.environ["out"], "w") as f:
    json.dump({
        "ok": True,
        "dlpack_zero_copy": True,
        "loss_decreased": True,
        "mlx_available": True,
        "tables_verified": counts,
    }, f, sort_keys=True)
    f.write("\n")
PYEOF
          '';
        }
        // lib.optionalAttrs (system == "x86_64-linux") {
          pyra-cuda-runpath = pkgs.runCommand "pyra-cuda-runpath" {
            nativeBuildInputs = [
              cudaOutPackages.${system}.cuda
              pkgs.binutils
              pkgs.python3
            ];
          } ''
            set -euo pipefail
            BIN="${cudaOutPackages.${system}.cuda}/bin/pyra-cuda-probe"
            unset LD_LIBRARY_PATH
            READELF=$(readelf -d "$BIN")
            echo "$READELF"
            python3 - "$READELF" << 'PYEOF'
import os, re, sys

text = sys.argv[1]
needed = re.findall(r"\(NEEDED\).*?\[([^\]]+)\]", text)
assert any(n.startswith("libcudart.so") for n in needed), f"missing libcudart.so in NEEDED: {needed}"

runpaths = re.findall(r"\((?:RUNPATH|RPATH)\).*?\[([^\]]+)\]", text)
assert runpaths, f"missing RUNPATH/RPATH in readelf -d:\n{text}"
entries = [e for rp in runpaths for e in rp.split(":") if e]
assert entries, f"empty RUNPATH entries: {runpaths}"
for e in entries:
    if not (e.startswith("/nix/store/") or e == "/run/opengl-driver/lib"):
        raise AssertionError(f"disallowed RUNPATH entry: {e!r}")
    if e.startswith("/usr/lib") or e.startswith("/lib") or e == ".":
        raise AssertionError(f"ambient RUNPATH entry: {e!r}")
print("RUNPATH_SEALED_OK:", entries)
PYEOF
            "$BIN" --check-abi > "$out"
            cat "$out"
          '';
        }
        // {
          pyra-m3-verifier = pkgs.runCommand "pyra-m3-verifier" {
            nativeBuildInputs = [
              controlPackages.${system}.pyra-control
              rustPackages.${system}.pyra-spine
              verifierPackages.${system}.pyra-verifier
              pkgs.python3
              pkgs.coreutils
            ] ++ lib.optional pkgs.stdenv.hostPlatform.isDarwin pkgs.darwin.cctools
              ++ lib.optional pkgs.stdenv.hostPlatform.isLinux pkgs.glibc.bin;
          } ''
            set -euo pipefail
            CTRL="${controlPackages.${system}.pyra-control}"
            SPINE="${rustPackages.${system}.pyra-spine}"
            VERIFIER="${verifierPackages.${system}.pyra-verifier}"

            # (a) Zero NIF shared libraries in pyra-control.
            nifs=$(find "$CTRL" \( -name '*.so' -o -name '*.dylib' \))
            if [ -n "$nifs" ]; then
              echo "ERROR: NIF binaries found in pyra-control:" >&2
              echo "$nifs" >&2
              exit 1
            fi

            # (b) Zero libleanshared linkage in pyra-spine.
            ${if pkgs.stdenv.hostPlatform.isDarwin then ''
              deps=$(otool -L "$SPINE/bin/pyra-spine")
            '' else ''
              deps=$(ldd "$SPINE/bin/pyra-spine")
            ''}
            echo "$deps"
            if printf '%s\n' "$deps" | grep -qi 'libleanshared'; then
              echo "ERROR: libleanshared linked into pyra-spine" >&2
              exit 1
            fi

            # (c) Live SIGKILL chaos on pyra-verifier under Gleam OTP supervision.
            python3 - << 'PYEOF'
import json, os, signal, subprocess, time

CTRL = "${controlPackages.${system}.pyra-control}/bin/pyra-control"
SPINE = "${rustPackages.${system}.pyra-spine}/bin/pyra-spine"
VERIFIER = "${verifierPackages.${system}.pyra-verifier}/bin/pyra-verifier"
TMP = os.environ["TMPDIR"]

sock = os.path.join(TMP, "v.sock")
assert len(sock) <= 103, f"socket path too long: {len(sock)}"
spine_pid_file = os.path.join(TMP, "spine.pid")
verifier_pid_file = os.path.join(TMP, "verifier.pid")

def wait_for_int(path, timeout=20.0):
    deadline = time.time() + timeout
    while time.time() < deadline:
        if os.path.exists(path):
            txt = open(path).read().strip()
            if txt:
                return int(txt)
        time.sleep(0.02)
    raise AssertionError(f"timed out waiting for {path}")

proc = subprocess.Popen(
    [CTRL, "--mode", "verifier-chaos",
     "--socket", sock,
     "--spine-bin", SPINE,
     "--verifier-bin", VERIFIER,
     "--spine-pid-file", spine_pid_file,
     "--verifier-pid-file", verifier_pid_file],
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
    text=True,
)
try:
    spine_pid = wait_for_int(spine_pid_file)
    init_vpid = wait_for_int(verifier_pid_file)
    os.kill(spine_pid, 0)
    os.kill(init_vpid, 0)
    os.kill(init_vpid, signal.SIGKILL)
    out, err = proc.communicate(timeout=45)
    assert proc.returncode == 0, f"rc={proc.returncode} out={out!r} err={err!r}"
finally:
    if proc.poll() is None:
        proc.kill()
        proc.wait(timeout=5)

lines = [ln for ln in out.splitlines() if ln.strip()]
assert len(lines) == 1, f"expected 1 JSON line, got out={out!r} err={err!r}"
summary = json.loads(lines[0])
assert summary["spine_pid"] == spine_pid, (summary, spine_pid)
assert summary["initial_verifier_pid"] == init_vpid, (summary, init_vpid)
assert summary["final_verifier_pid"] != init_vpid, summary
assert summary["verifier_restarts"] >= 1, summary
assert summary["pre_kill_valid_ok"] is True, summary
assert summary["pre_kill_f2_rejected"] >= 8, summary
assert summary["post_respawn_valid_ok"] is True, summary
assert summary["post_respawn_sorry_rejected"] is True, summary
assert summary["spine_pong_ok"] is True, summary
assert not os.path.exists(sock), "v.sock leaked after exit"

# Strictly deterministic output so --rebuild is bit-for-bit reproducible.
with open(os.environ["out"], "w") as f:
    json.dump({
        "ok": True,
        "pre_kill_f2_rejected": summary["pre_kill_f2_rejected"],
        "pre_kill_valid_ok": True,
        "post_respawn_valid_ok": True,
        "post_respawn_sorry_rejected": True,
        "spine_pong_ok": True,
        "spine_survived": True,
        "verifier_restarted": True,
        "zero_libleanshared": True,
        "zero_nifs": True,
    }, f, sort_keys=True)
    f.write("\n")
PYEOF
          '';
          pyra-supervise-chaos = pkgs.runCommand "pyra-supervise-chaos" {
            nativeBuildInputs = [
              controlPackages.${system}.pyra-control
              rustPackages.${system}.pyra-spine
              pkgs.python3
              pkgs.coreutils
            ];
          } ''
            set -euo pipefail
            CTRL="${controlPackages.${system}.pyra-control}"
            SPINE="${rustPackages.${system}.pyra-spine}"

            # Zero NIF shared libraries in pyra-control.
            nifs=$(find "$CTRL" \( -name '*.so' -o -name '*.dylib' \))
            if [ -n "$nifs" ]; then
              echo "ERROR: NIF binaries found in pyra-control:" >&2
              echo "$nifs" >&2
              exit 1
            fi

            python3 - << 'PYEOF'
import importlib.util, json, os, signal, subprocess, sys, time

CTRL = "${controlPackages.${system}.pyra-control}/bin/pyra-control"
SPINE = "${rustPackages.${system}.pyra-spine}/bin/pyra-spine"
SRC = "${self}/src/pyra"
TMP = os.environ["TMPDIR"]

def load_mod(name, filename):
    spec = importlib.util.spec_from_file_location(name, os.path.join(SRC, filename))
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod

ckpt_mod = load_mod("pyra_checkpoint", "checkpoint.py")
metrics_mod = load_mod("pyra_metrics", "metrics.py")
sdk_mod = load_mod("pyra_sdk", "sdk.py")

# 1. Pure-Python ergonomics unit tests
unit_dir = os.path.join(TMP, "unit_ckpt")
cm = ckpt_mod.CheckpointManager(unit_dir, keep_last=1)
saved = cm.save(
    step=40,
    epoch=1,
    rng_key=42,
    metrics={"loss": 0.25},
    model_sha="deadbeef",
    save_adapter_fn=lambda p: open(p, "wb").write(b"fake-adapter-v1"),
)
assert saved["adapter_file"].endswith(".safetensors")
path, loaded = cm.resume(expected_model_sha="deadbeef")
assert loaded["adapter_sha256"] == saved["adapter_sha256"]
with open(path, "wb") as f:
    f.write(b"tampered-bytes")
try:
    cm.resume(expected_model_sha="deadbeef")
    raise AssertionError("expected CheckpointIntegrityError on tamper")
except ckpt_mod.CheckpointIntegrityError:
    pass

sink = metrics_mod.MetricsSink(os.path.join(unit_dir, "m.jsonl"))
sink.write({"step": 1, "loss": 0.9})
assert len(sink.read_all()) == 1
assert "<|channel>" not in metrics_mod.sanitize_markers("hi <|channel>thought<turn|> <|x|>")
assert abs(metrics_mod.typesafe_confidence([0.25, 0.25, 0.25, 0.25])) < 1e-9
assert abs(metrics_mod.typesafe_confidence([1.0, 0.0, 0.0, 0.0]) - 1.0) < 1e-9
assert metrics_mod.policy_gate(["a", "b", "c"], [0.5, 0.3, 0.2])["choice"] == "cannot_tell"
assert metrics_mod.policy_gate(["a", "b", "c"], [0.85, 0.1, 0.05])["choice"] == "a"
assert metrics_mod.check_collapse(0.0) is True
assert metrics_mod.check_collapse(1e-6) is True
assert metrics_mod.check_collapse(float("nan")) is True
assert metrics_mod.check_collapse(2.5) is False
assert metrics_mod.validate_probs([0.4, 0.6]) is True
assert metrics_mod.validate_probs([0.4, 0.7]) is False
assert metrics_mod.macro_f1(["a", "b"], ["a", "b"], ["a", "b"]) == 1.0
assert metrics_mod.brier_score(["a"], [[1.0, 0.0]], ["a", "b"]) == 0.0
assert metrics_mod.ece_15(["a"], [[1.0, 0.0]], ["a", "b"]) == 0.0
t_fit = metrics_mod.fit_temperature([[8.0, -8.0], [-8.0, 8.0]], ["a", "b"], [["a", "b"], ["a", "b"]])
assert 0.25 <= t_fit <= 5.0

# 2. Live SIGKILL chaos through Gleam OTP pyra-control --mode supervise
worker_py = os.path.join(TMP, "sup_worker.py")
ckpt_dir = os.path.join(TMP, "sup_ckpt")
ready_file = os.path.join(TMP, "sup_ready.json")
spine_pid_file = os.path.join(TMP, "sup_spine.pid")
worker_pid_file = os.path.join(TMP, "sup_worker.pid")
sock = os.path.join(TMP, "sup.sock")
assert len(sock.encode("utf-8")) <= 103, f"socket too long: {sock}"

worker_lines = [
    "import importlib.util, json, os, sys, time",
    "def load_mod(name, path):",
    "    spec = importlib.util.spec_from_file_location(name, path)",
    "    mod = importlib.util.module_from_spec(spec)",
    "    sys.modules[name] = mod",
    "    spec.loader.exec_module(mod)",
    "    return mod",
    f"ckpt_mod = load_mod('pyra_checkpoint', {os.path.join(SRC, 'checkpoint.py')!r})",
    f"sdk_mod = load_mod('pyra_sdk', {os.path.join(SRC, 'sdk.py')!r})",
    "sock = os.environ['PYRA_SPINE_SOCKET']",
    "epoch = int(os.environ['PYRA_EPOCH'])",
    "resume = os.environ['PYRA_RESUME']",
    "restarts = int(os.environ['PYRA_RESTART_COUNT'])",
    "ckpt_dir, ready_file = sys.argv[1], sys.argv[2]",
    "client = sdk_mod.PyraDoorbellClient(sock, worker_id=1)",
    "pong = client.ping()",
    "assert pong.epoch == epoch, (pong, epoch)",
    "cm = ckpt_mod.CheckpointManager(ckpt_dir, keep_last=2)",
    "if resume == '0':",
    "    assert restarts == 0 and epoch == 1",
    "    ack = client.submit_batch(epoch=epoch, cursor=0, trace_tag='sup-test')",
    "    assert ack.next_cursor == 1, ack",
    "    cm.save(step=1, epoch=epoch, cursor=0, rng_key=11, metrics={'loss': 1.0}, model_sha='m1', adapter_bytes=b'sup-ckpt-v1')",
    "    with open(ready_file + '.tmp', 'w', encoding='utf-8') as rf:",
    "        json.dump({'pid': os.getpid(), 'epoch': epoch}, rf)",
    "    os.replace(ready_file + '.tmp', ready_file)",
    "    time.sleep(15)",
    "    sys.exit(2)",
    "else:",
    "    assert resume == '1' and restarts == 1 and epoch == 2",
    "    try:",
    "        client.submit_batch(epoch=1, cursor=1, trace_tag='sup-stale')",
    "        raise AssertionError('expected StaleEpochError')",
    "    except sdk_mod.StaleEpochError as exc:",
    "        assert exc.sent_epoch == 1 and exc.active_epoch == 2",
    "    apath, meta = cm.resume(expected_model_sha='m1')",
    "    assert open(apath, 'rb').read() == b'sup-ckpt-v1'",
    "    ack = client.submit_batch(epoch=epoch, cursor=meta['cursor'] + 1, trace_tag='sup-test')",
    "    assert ack.next_cursor == 2, ack",
    "    q = client.query_committed()",
    "    assert q.committed_count == 2 and q.epoch == 2, q",
    "    sys.exit(0)",
]
with open(worker_py, "w", encoding="utf-8") as f:
    f.write("\n".join(worker_lines) + "\n")

def wait_int(path, timeout=20.0):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if os.path.exists(path):
            txt = open(path, encoding="utf-8").read().strip()
            if txt:
                return int(txt)
        time.sleep(0.02)
    raise AssertionError(f"timed out waiting for {path}")

def wait_file(path, proc, timeout=20.0):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if os.path.exists(path):
            return json.loads(open(path, encoding="utf-8").read())
        if proc.poll() is not None:
            out, err = proc.communicate(timeout=5)
            raise AssertionError(f"pyra-control exited early rc={proc.returncode} out={out!r} err={err!r}")
        time.sleep(0.02)
    raise AssertionError(f"timed out waiting for {path}")

proc = subprocess.Popen(
    [
        CTRL,
        "--mode", "supervise",
        # --timeout-ms 0 = Erlang `infinity` (long ML runs must never time out).
        # If 0 were treated as an immediate timeout this run would fail closed.
        "--timeout-ms", "0",
        "--socket", sock,
        "--spine-bin", SPINE,
        "--worker-bin", sys.executable,
        "--worker-arg", worker_py,
        "--worker-arg", ckpt_dir,
        "--worker-arg", ready_file,
        "--max-restarts", "2",
        "--spine-pid-file", spine_pid_file,
        "--pid-file", worker_pid_file,
    ],
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
    text=True,
)
try:
    spine_pid = wait_int(spine_pid_file)
    init_wpid = wait_int(worker_pid_file)
    ready = wait_file(ready_file, proc)
    assert ready["pid"] == init_wpid and ready["epoch"] == 1
    os.kill(spine_pid, 0)
    os.kill(init_wpid, signal.SIGKILL)
    out, err = proc.communicate(timeout=30)
    assert proc.returncode == 0, f"rc={proc.returncode} out={out!r} err={err!r}"
finally:
    if proc.poll() is None:
        proc.kill()
        proc.wait(timeout=5)

lines = [ln for ln in out.splitlines() if ln.strip()]
assert len(lines) == 1, f"expected 1 JSON line, got out={out!r} err={err!r}"
summary = json.loads(lines[0])
assert summary["spine_pid"] == spine_pid, (summary, spine_pid)
assert summary["initial_worker_pid"] == init_wpid, (summary, init_wpid)
assert summary["final_worker_pid"] != init_wpid, summary
assert summary["initial_epoch"] == 1, summary
assert summary["final_epoch"] == 2, summary
assert summary["restarts"] == 1, summary
assert summary["committed_batches"] == 2, summary
assert len(summary["digest_hex"]) == 24, summary
assert not os.path.exists(sock), "sup.sock leaked after exit"

# 3. --timeout-ms validation must fail closed (non-zero exit) on invalid values.
for bad_val in ("-1", "abc"):
    bad_sock = os.path.join(TMP, "bad_timeout.sock")
    bad = subprocess.run(
        [
            CTRL,
            "--mode", "supervise",
            "--socket", bad_sock,
            "--spine-bin", SPINE,
            "--worker-bin", sys.executable,
            "--timeout-ms", bad_val,
        ],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        timeout=60,
    )
    assert bad.returncode != 0, f"--timeout-ms {bad_val} must fail closed, rc={bad.returncode}"
    assert "--timeout-ms" in bad.stderr, f"missing --timeout-ms error for {bad_val}: {bad.stderr!r}"
    assert not os.path.exists(bad_sock), "invalid --timeout-ms started the spine"

with open(os.environ["out"], "w", encoding="utf-8") as f:
    json.dump({
        "committed_batches": 2,
        "digest_hex": summary["digest_hex"],
        "ergonomics_unit_tests": True,
        "final_epoch": 2,
        "initial_epoch": 1,
        "ok": True,
        "restarts": 1,
        "socket_unlinked": True,
        "spine_survived": True,
        "stale_epoch_rejected": True,
        "timeout_ms_infinity_ok": True,
        "timeout_ms_invalid_fail_closed": True,
        "worker_restarted": True,
        "zero_nifs": True,
    }, f, sort_keys=True)
    f.write("\n")
PYEOF
          '';
          pyra-m4a-rlvr =
            let
              rlvrPython = pkgs.python314.withPackages (ps: [
                ps.torch
                ps.numpy
                ps.rich
              ]);
              rlvrPyPath = "${rustPackages.${system}.pyra-native}/${pkgs.python314.sitePackages}:${self}/src";
              ctrl = controlPackages.${system}.pyra-control;
              spine = rustPackages.${system}.pyra-spine;
              verifier = verifierPackages.${system}.pyra-verifier;
              grader = carat.packages.${system}.carat-grader;
              specs = specsPackages.${system}.pyra-specs;
            in
            pkgs.runCommand "pyra-m4a-rlvr" {
              nativeBuildInputs = [
                ctrl
                spine
                verifier
                grader
                specs
                rlvrPython
                pkgs.coreutils
              ] ++ lib.optional pkgs.stdenv.hostPlatform.isDarwin pkgs.darwin.cctools
                ++ lib.optional pkgs.stdenv.hostPlatform.isLinux pkgs.glibc.bin;
            } ''
              set -euo pipefail
              export HOME="$TMPDIR/home"
              mkdir -p "$HOME"
              export PYTHONPATH="${rlvrPyPath}"

              # (a) Zero NIF shared libraries in pyra-control.
              nifs=$(find "${ctrl}" \( -name '*.so' -o -name '*.dylib' \))
              if [ -n "$nifs" ]; then
                echo "ERROR: NIF binaries found in pyra-control:" >&2
                echo "$nifs" >&2
                exit 1
              fi

              # (b) Zero libleanshared linkage in pyra-spine.
              ${if pkgs.stdenv.hostPlatform.isDarwin then ''
                deps=$(otool -L "${spine}/bin/pyra-spine")
              '' else ''
                deps=$(ldd "${spine}/bin/pyra-spine")
              ''}
              echo "$deps"
              if printf '%s\n' "$deps" | grep -qi 'libleanshared'; then
                echo "ERROR: libleanshared linked into pyra-spine" >&2
                exit 1
              fi

              # (c) Sandbox-pure 6-plane RLVR loop + live SIGKILL on carat-grader.
              "${rlvrPython}/bin/python3" "${self}/src/pyra/rlvr_harness.py" \
                --control-bin "${ctrl}/bin/pyra-control" \
                --spine-bin "${spine}/bin/pyra-spine" \
                --verifier-bin "${verifier}/bin/pyra-verifier" \
                --grader-bin "${grader}/bin/carat-grader" \
                --datum-root "${self}" \
                --python-bin "${rlvrPython}/bin/python3" \
                --tables-json "${specs}/share/pyra/tables.json" \
                --specs-py "${self}/src/pyra/specs.py" \
                --timeout-s 180 \
                --out "$out"
              cat "$out"
            '';
          pyra-specs = pkgs.runCommand "pyra-specs-check" {
            nativeBuildInputs = [
              pkgs.lean4
              specsPackages.${system}.pyra-specs
            ];
          } ''
            set -euo pipefail
            export HOME=$TMPDIR/home
            mkdir -p "$HOME" "$TMPDIR/bad"
            LIBDIR=$(lean --print-libdir)
            export LEAN_SYSROOT="${pkgs.lean4}"
            export LEAN_PATH="${specsPackages.${system}.pyra-specs}/lib/lean:$TMPDIR/bad:$LIBDIR"

            # Positive gate on shipped PyraSpecs modules.
            ${specsPackages.${system}.pyra-specs}/bin/pyra-kernel-gate PyraSpecs.Sharding PyraSpecs.RngTree

            # Negative tooth 1: sorryAx must fail closed non-zero.
            cat > "$TMPDIR/BadSorry.lean" << 'EOF'
theorem bad_sorry : 1 + 1 = 2 := by sorry
EOF
            lean -o "$TMPDIR/bad/BadSorry.olean" "$TMPDIR/BadSorry.lean"
            if ${specsPackages.${system}.pyra-specs}/bin/pyra-kernel-gate BadSorry 2>"$TMPDIR/sorry.err"; then
              echo "ERROR: sorry was not rejected by pyra-kernel-gate" >&2
              exit 1
            fi
            cat "$TMPDIR/sorry.err"
            grep -q 'sorryAx' "$TMPDIR/sorry.err"

            # Negative tooth 2: custom axiom must fail closed non-zero.
            cat > "$TMPDIR/BadAxiom.lean" << 'EOF'
axiom cheat : ∀ (P : Prop), P
theorem bad_ax : 1 + 1 = 3 := cheat _
EOF
            lean -o "$TMPDIR/bad/BadAxiom.olean" "$TMPDIR/BadAxiom.lean"
            if ${specsPackages.${system}.pyra-specs}/bin/pyra-kernel-gate BadAxiom 2>"$TMPDIR/axiom.err"; then
              echo "ERROR: custom axiom was not rejected by pyra-kernel-gate" >&2
              exit 1
            fi
            cat "$TMPDIR/axiom.err"
            grep -q 'custom axiom declaration' "$TMPDIR/axiom.err"

            # Negative tooth 3: unused custom axiom must fail closed non-zero.
            cat > "$TMPDIR/BadUnusedAxiom.lean" << 'EOF'
axiom unused_cheat : True
EOF
            lean -o "$TMPDIR/bad/BadUnusedAxiom.olean" "$TMPDIR/BadUnusedAxiom.lean"
            if ${specsPackages.${system}.pyra-specs}/bin/pyra-kernel-gate BadUnusedAxiom 2>"$TMPDIR/unused.err"; then
              echo "ERROR: unused custom axiom was not rejected by pyra-kernel-gate" >&2
              exit 1
            fi
            cat "$TMPDIR/unused.err"
            grep -q 'custom axiom declaration' "$TMPDIR/unused.err"

            cp "${specsPackages.${system}.pyra-specs}/share/pyra/tables.json" "$out"
          '';
          pyra-verifier-bench = pkgs.runCommand "pyra-verifier-bench" {
            nativeBuildInputs = [
              pkgs.lean4
              pkgs.python3
              specsPackages.${system}.pyra-specs
              verifierPackages.${system}.pyra-verifier
            ];
          } ''
            set -euo pipefail
            export HOME=$TMPDIR/home
            mkdir -p "$HOME"
            LIBDIR=$(lean --print-libdir)
            export LEAN_SYSROOT="${pkgs.lean4}"
            export LEAN_PATH="${specsPackages.${system}.pyra-specs}/lib/lean:$LIBDIR"

            cat > "$TMPDIR/ColdThm.lean" << 'EOF'
import PyraSpecs.Sharding
theorem cold_add_comm (a b : Nat) : a + b = b + a := Nat.add_comm a b
EOF

            python3 - << 'PYEOF'
import json, os, re, statistics, subprocess, time

LEAN = "lean"
VERIFIER = "${verifierPackages.${system}.pyra-verifier}/bin/pyra-verifier"
COLD_FILE = os.path.join(os.environ["TMPDIR"], "ColdThm.lean")

# 1. Cold lean baseline (median of 5).
cold_us = []
for _ in range(5):
    t0 = time.perf_counter_ns()
    subprocess.run([LEAN, COLD_FILE], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    cold_us.append((time.perf_counter_ns() - t0) / 1000.0)
cold_med_us = statistics.median(cold_us)

# 2. Persistent pyra-verifier.
proc = subprocess.Popen(
    [VERIFIER],
    stdin=subprocess.PIPE,
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
    text=True,
)
ready = proc.stdout.readline().strip()
m = re.fullmatch(r"READY pid=(\d+) lean=4\.35\.0", ready)
assert m, f"unexpected READY line: {ready!r}"
vpid = int(m.group(1))

def req(obj):
    t0 = time.perf_counter_ns()
    proc.stdin.write(json.dumps(obj) + "\n")
    proc.stdin.flush()
    line = proc.stdout.readline()
    wall_us = (time.perf_counter_ns() - t0) / 1000.0
    assert line, "unexpected EOF from pyra-verifier"
    return json.loads(line), wall_us

try:
    pong, _ = req({"op": "ping", "id": 1})
    assert pong == {"id": 1, "ok": True, "op": "pong", "pid": vpid}, pong

    src_valid = "theorem t_ok (a b : Nat) : a + b = b + a := Nat.add_comm a b"
    src_spec = (
        "theorem t_shard (n r i : Nat) (h : i < n) : "
        "PyraSpecs.Sharding.shardDecode n (PyraSpecs.Sharding.shardEncode n r i) = (r, i) := "
        "PyraSpecs.Sharding.shardDecode_encode n r i h"
    )

    # 2 warmup check_source calls.
    for w in range(2):
        r, _ = req({"op": "check_source", "id": 10 + w, "name": "t_ok", "code": src_valid})
        assert r["ok"] is True, r

    # 20 timed check_source calls.
    src_us = []
    for i in range(20):
        r, wall_us = req({"op": "check_source", "id": 100 + i, "name": "t_ok", "code": src_valid})
        assert r["ok"] is True and r["axioms"] == [], r
        src_us.append(wall_us)
    src_med_us = statistics.median(src_us)
    speedup_x = cold_med_us / src_med_us
    assert src_med_us <= 9000.0, f"median_us {src_med_us:.1f} exceeded 9000 us bar"
    assert speedup_x >= 50.0, f"speedup {speedup_x:.1f}x below 50x bar"

    # Cross-module PyraSpecs.Sharding theorem PASS.
    r_spec, _ = req({"op": "check_source", "id": 200, "name": "t_shard", "code": src_spec})
    assert r_spec["ok"] is True and r_spec["axioms"] == [], r_spec

    # 20 timed check_kernel calls + sorry / ill_typed rejections.
    kern_us = []
    for i in range(20):
        r, wall_us = req({"op": "check_kernel", "id": 300 + i, "name": f"k_{i}", "kind": "valid"})
        assert r["ok"] is True and r["axioms"] == [], r
        kern_us.append(wall_us)
    kern_med_us = statistics.median(kern_us)
    rk_sorry, _ = req({"op": "check_kernel", "id": 350, "name": "k_sorry", "kind": "sorry"})
    assert rk_sorry["ok"] is False and "sorryAx" in rk_sorry["axioms"], rk_sorry
    rk_ill, _ = req({"op": "check_kernel", "id": 351, "name": "k_ill", "kind": "ill_typed"})
    assert rk_ill["ok"] is False, rk_ill

    # All F2 security & soundness teeth must fail closed with daemon survival.
    bad_cases = [
        ("sorry", "theorem t_s : 1 + 1 = 2 := by sorry", 50000, "sorryAx"),
        ("custom_axiom", "axiom cheat : ∀ P : Prop, P", 50000, "security policy"),
        ("eval", "#eval 1 + 1", 50000, "security policy"),
        ("set_option", "set_option maxHeartbeats 0", 50000, "security policy"),
        ("import", "import Lean", 50000, "security policy"),
        ("unsafe", "unsafe def u : Nat := u", 50000, "security policy"),
        ("partial", "partial def p : Nat := p", 50000, "security policy"),
        ("implemented_by", "@[implemented_by Nat.succ] def f (n : Nat) : Nat := n", 50000, "security policy"),
        ("native_decide", "theorem t_nd : 1 + 1 = 2 := by native_decide", 50000, "security policy"),
        ("multi_cmd", "theorem t_a : True := trivial\n#eval 42", 50000, "multiple commands"),
        ("ill_typed", "theorem t_bad (a b : Nat) : a + b = b + a := Nat.zero", 50000, "Type mismatch"),
        ("heartbeat", "theorem t_hb : (List.range 2000).length = 2000 := by decide", 5, "heartbeats"),
        ("oversize", "theorem t_big : True := trivial -- " + ("a" * 66000), 50000, "65536"),
        ("example_sorry", "example : 1 + 1 = 3 := by sorry", 50000, "security policy"),
        ("by_elab", "theorem t_el : True := by_elab pure (Lean.mkConst `True.intro)", 50000, "security policy"),
        ("run_tac", "theorem t_rt : True := by run_tac do pure ()", 50000, "security policy"),
        ("unsafe_cast", "def t_uc : Nat := unsafeCast true", 50000, "security policy"),
    ]
    for idx, (label, code, hb, needle) in enumerate(bad_cases):
        r, _ = req({"op": "check_source", "id": 400 + idx, "name": f"bad_{label}", "code": code, "max_heartbeats": hb})
        assert r["ok"] is False, f"{label} unexpectedly passed: {r}"
        hay = r["error"] + " " + " ".join(r["axioms"])
        assert needle in hay, f"{label} missing expected '{needle}' in {r}"

    # Invalid identifier name rejected.
    r_name, _ = req({"op": "check_source", "id": 500, "name": "bad-name!", "code": src_valid})
    assert r_name["ok"] is False, r_name

    # Zero state leakage: re-submitting t_ok passes identically after all failures.
    r_clean, _ = req({"op": "check_source", "id": 501, "name": "t_ok", "code": src_valid})
    assert r_clean["ok"] is True and r_clean["axioms"] == [], r_clean

    # Clean ping + shutdown.
    pong2, _ = req({"op": "ping", "id": 502})
    assert pong2["ok"] is True and pong2["pid"] == vpid, pong2
    bye, _ = req({"op": "shutdown", "id": 503})
    assert bye == {"id": 503, "ok": True, "op": "bye"}, bye
    assert proc.wait(timeout=5) == 0
finally:
    if proc.poll() is None:
        proc.kill()
        proc.wait(timeout=5)

print(
    f"BENCH cold_ms={cold_med_us/1000:.2f} src_ms={src_med_us/1000:.3f} "
    f"speedup_x={speedup_x:.1f} kern_us={kern_med_us:.1f} f2_teeth={len(bad_cases)}"
)

# Write strictly deterministic summary so --rebuild is bit-for-bit reproducible.
with open(os.environ["out"], "w") as f:
    json.dump({
        "ok": True,
        "lean": "4.35.0",
        "f2_teeth_rejected": len(bad_cases),
        "kernel_samples": 20,
        "source_samples": 20,
        "zero_state_leakage": True,
        "bar_median_us_le": 9000,
        "bar_speedup_ge": 50,
    }, f, sort_keys=True)
    f.write("\n")
PYEOF
          '';
        }
      );
    };
}
