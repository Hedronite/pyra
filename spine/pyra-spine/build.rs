//! Link the Carat-proven static archives and stage their generated bindings.
//!
//! The datum bundles are built by Nix (`carat.lib.buildDatum`) and handed over
//! as bundle directories, each containing `lib/lib<name>.a` and
//! `share/carat/<name>.rs`. The build script never has to know where they came
//! from. When a variable is unset or empty (e.g. `buildDepsOnly` dummy build),
//! this is a clean no-op: no link directives are emitted and nothing is staged.

use std::env;
use std::fs;
use std::path::{Path, PathBuf};

const DATUMS: [(&str, &str); 3] = [
    ("PYRA_SLOT_DATUM_DIR", "pyra_slot"),
    ("PYRA_DLPACK_GUARD_DATUM_DIR", "pyra_dlpack_guard"),
    ("PYRA_RING_DATUM_DIR", "pyra_ring"),
];

fn main() {
    println!("cargo:rerun-if-changed=build.rs");
    let out_dir = PathBuf::from(env::var("OUT_DIR").expect("OUT_DIR not set"));
    for (var, name) in DATUMS {
        println!("cargo:rerun-if-env-changed={var}");
        let dir = match env::var(var) {
            Ok(dir) if !dir.is_empty() => dir,
            _ => continue,
        };
        let bundle = Path::new(&dir);
        let rs_src = bundle.join("share").join("carat").join(format!("{name}.rs"));
        let lib_dir = bundle.join("lib");
        let lib_file = lib_dir.join(format!("lib{name}.a"));
        if !rs_src.is_file() {
            panic!(
                "{var}={dir}: missing generated binding {}",
                rs_src.display()
            );
        }
        if !lib_file.is_file() {
            panic!(
                "{var}={dir}: missing static archive {}",
                lib_file.display()
            );
        }
        fs::copy(&rs_src, out_dir.join(format!("{name}.rs")))
            .unwrap_or_else(|e| panic!("failed to copy {}: {e}", rs_src.display()));
        println!("cargo:rerun-if-changed={}", rs_src.display());
        println!("cargo:rerun-if-changed={}", lib_file.display());
        println!("cargo:rustc-link-search=native={}", lib_dir.display());
        println!("cargo:rustc-link-lib=static={name}");
    }
}
