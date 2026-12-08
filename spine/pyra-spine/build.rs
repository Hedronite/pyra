//! Link the Carat-proven static archives.
//!
//! The archives are built by Nix (`carat.lib.buildDatum`) and handed over as
//! directories, so the build script never has to know where they came from.
//! Outside Nix the two library names are still emitted, which lets a local
//! `cargo test` pick them up from the default search path.

use std::env;

const DATUMS: [(&str, &str); 2] = [
    ("PYRA_SLOT_LIB_DIR", "pyra_slot"),
    ("PYRA_DLPACK_GUARD_LIB_DIR", "pyra_dlpack_guard"),
];

fn main() {
    for (var, lib) in DATUMS {
        println!("cargo:rerun-if-env-changed={var}");
        if let Ok(dir) = env::var(var) {
            if !dir.is_empty() {
                println!("cargo:rustc-link-search=native={dir}");
            }
        }
        println!("cargo:rustc-link-lib=static={lib}");
    }
    println!("cargo:rerun-if-changed=build.rs");
}
