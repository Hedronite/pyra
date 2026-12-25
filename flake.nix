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
            venv = pythonSet.mkVirtualEnv "${projectName}-env" (
              workspace.deps.default // { pyra-native = [ ]; }
            );
            package = pythonSet.${projectName};
          };
        }
        // datumPackages.${system}
        // {
          inherit (rustPackages.${system}) pyra-spine pyra-py pyra-native;
        }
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
        in
        {
          pyra-runs = pyraRuns;
          # Former check attribute. Same derivation as pyra-runs.
          python-gate-runs = pyraRuns;
          # Carat datums: datum diff, CBMC proof, static check, then a verified
          # archive. Pure sandbox, zero network, zero Bun.
          inherit (datumPackages.${system}) carat-smoke carat-pyra-slot carat-pyra-dlpack-guard carat-pyra-ring;
          inherit (rustPackages.${system}) pyra-spine-test pyra-dlpack-torch;
        }
      );
    };
}
