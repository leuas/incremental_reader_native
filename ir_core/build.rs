fn main() {
    println!("cargo:rerun-if-changed=csrc/rwkv_big.c");
    println!("cargo:rerun-if-changed=csrc/rwkv_big.h");

    let mut build = cc::Build::new();
    build
        .file("csrc/rwkv_big.c")
        .include("csrc")
        .flag_if_supported("-std=c99")
        .opt_level(3);

    let target_os = std::env::var("CARGO_CFG_TARGET_OS").unwrap_or_default();
    let target_arch = std::env::var("CARGO_CFG_TARGET_ARCH").unwrap_or_default();

    if target_os == "macos" {
        build.define("USE_ACCELERATE", None);
        build.define("ACCELERATE_NEW_LAPACK", None);
        if target_arch == "aarch64" {
            build.flag_if_supported("-mcpu=apple-m1");
        }
        println!("cargo:rustc-link-lib=framework=Accelerate");
    } else {
        println!("cargo:rustc-link-lib=m");
        println!("cargo:rustc-link-lib=pthread");
    }

    build.compile("rwkv_big");
}
