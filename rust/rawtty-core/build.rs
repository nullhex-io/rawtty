use std::env;
use std::path::PathBuf;

fn main() {
    println!("cargo:rerun-if-env-changed=LIBGHOSTTY_VT_LIB_DIR");

    let target = env::var("TARGET").unwrap_or_default();
    let manifest_dir = PathBuf::from(env::var("CARGO_MANIFEST_DIR").unwrap());
    let repo_root = manifest_dir
        .parent()
        .and_then(|p| p.parent())
        .expect("rawtty repo root");

    let lib_dir = if let Ok(custom) = env::var("LIBGHOSTTY_VT_LIB_DIR") {
        PathBuf::from(custom)
    } else {
        let out_base = repo_root.join("third_party/libghostty-vt/out");
        match target.as_str() {
            "x86_64-unknown-linux-gnu" => out_base.join("linux-x86_64/lib"),
            "aarch64-linux-android" => out_base.join("android-arm64/lib"),
            "aarch64-apple-ios" => out_base.join("ios/ghostty-vt.xcframework/ios-arm64"),
            "aarch64-apple-ios-sim" => {
                out_base.join("ios/ghostty-vt.xcframework/ios-arm64-simulator")
            }
            "x86_64-apple-darwin" | "aarch64-apple-darwin" => {
                out_base.join("ios/ghostty-vt.xcframework/macos-arm64_x86_64")
            }
            other => panic!(
                "Unsupported TARGET={other}; set LIBGHOSTTY_VT_LIB_DIR to a directory containing libghostty-vt.a"
            ),
        }
    };

    let (lib_name, archive) = if lib_dir.join("libghostty-vt.a").exists() {
        ("ghostty-vt", lib_dir.join("libghostty-vt.a"))
    } else if lib_dir.join("libghostty-vt-fat.a").exists() {
        ("ghostty-vt-fat", lib_dir.join("libghostty-vt-fat.a"))
    } else {
        panic!(
            "Missing libghostty-vt.a / libghostty-vt-fat.a in {} — run scripts/build-libghostty-vt.sh for target {} first.",
            lib_dir.display(),
            target
        );
    };

    println!("cargo:rustc-link-search=native={}", lib_dir.display());
    if target.contains("apple") {
        // Do not bundle libghostty-vt-fat.a objects (including Zig's compiler_rt.o) into librawtty_core.a;
        // Xcode links libghostty-vt-fat.a directly after librawtty_core.a on the Runner target.
        println!("cargo:rustc-link-lib=static:-bundle={lib_name}");
    } else {
        println!("cargo:rustc-link-lib=static={lib_name}");
    }
    println!("cargo:rerun-if-changed={}", archive.display());

    // Highway / simdutf in SIMD-enabled Linux/macOS static builds may reference C++ runtime symbols.
    // On Android we build libghostty-vt with -Dsimd=false to stay pure C/Zig with zero libc++ coupling.
    if target.contains("linux-gnu") {
        println!("cargo:rustc-link-lib=dylib=stdc++");
    } else if target.contains("apple") {
        println!("cargo:rustc-link-lib=dylib=c++");
    }
}
