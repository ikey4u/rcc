use std::{env, path::PathBuf, process::Command};

fn cmake(args: &[&str]) {
    let status = Command::new("cmake")
        .args(args)
        .status()
        .expect("start cmake");
    assert!(status.success(), "cmake failed for {args:?}");
}

fn main() {
    for path in ["probe.c", "cmake_probe.c", "dll_probe.c", "CMakeLists.txt"] {
        println!("cargo:rerun-if-changed={path}");
    }
    println!("cargo:rerun-if-env-changed=CMAKE_TOOLCHAIN_FILE");
    let out = PathBuf::from(env::var_os("OUT_DIR").expect("Cargo OUT_DIR"));
    let build = out.join("cmake");
    let build = build.to_str().expect("UTF-8 CMake build path");
    let toolchain =
        env::var("CMAKE_TOOLCHAIN_FILE").expect("RCC CMake toolchain");
    cmake(&[
        "-S",
        ".",
        "-B",
        build,
        "-G",
        "Ninja",
        &format!("-DCMAKE_TOOLCHAIN_FILE={toolchain}"),
    ]);
    cmake(&["--build", build]);
    cmake(&[
        "--install",
        build,
        "--prefix",
        out.to_str().expect("UTF-8 install path"),
    ]);
    let target = env::var("TARGET").unwrap();
    let sysroot = env::var("RCC_TARGET_SYSROOT").unwrap();
    let manifest_dir =
        PathBuf::from(env::var_os("CARGO_MANIFEST_DIR").unwrap());
    env::set_var(
        format!("PKG_CONFIG_PATH_{target}"),
        manifest_dir.join("pkgconfig"),
    );
    let metadata = pkg_config::Config::new()
        .exactly_version("1.0")
        .probe("rcc-probe")
        .unwrap();
    let mut cc = cc::Build::new();
    for (name, value) in metadata.defines {
        cc.define(&name, value.as_deref());
    }
    cc.file("probe.c").compile("probe");
    println!("cargo:rerun-if-changed=probe.h");
    println!("cargo:rerun-if-changed=pkgconfig/rcc-probe.pc");
    bindgen::Builder::default()
        .header("probe.h")
        .clang_arg(format!("--target={target}"))
        .clang_arg(format!("--sysroot={sysroot}"))
        .allowlist_function("rcc_probe")
        .generate()
        .expect("target bindings")
        .write_to_file(out.join("bindings.rs"))
        .unwrap();
    if target.contains("apple-darwin") {
        println!("cargo:rustc-link-lib=framework=CoreFoundation");
    }
    if target.contains("windows") {
        println!("cargo:rustc-link-lib=dylib=rcc_probe_dll");
        let bin = out.join("bin/rcc_probe_dll.dll");
        let dest = PathBuf::from(
            env::var_os("RCC_PROBE_RUNTIME_DIR")
                .expect("runtime staging directory"),
        );
        std::fs::copy(bin, dest.join("rcc_probe_dll.dll")).unwrap();
    }
    println!(
        "cargo:rustc-link-search=native={}",
        out.join("lib").display()
    );
    println!("cargo:rustc-link-lib=static=cmake_probe");
}
