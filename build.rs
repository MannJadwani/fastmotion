use std::{env, path::PathBuf, process::Command};

fn main() {
    if env::var("CARGO_CFG_TARGET_OS").unwrap() != "macos" {
        return;
    }
    let ffmpeg = env::var("FFMPEG_PREFIX").unwrap_or_else(|_| "/opt/homebrew/opt/ffmpeg".into());
    let out = PathBuf::from(env::var_os("OUT_DIR").unwrap());
    println!("cargo:rerun-if-env-changed=FFMPEG_PREFIX");
    println!("cargo:rerun-if-changed=Sources/CMovie/movie.c");
    println!("cargo:rerun-if-changed=Sources/CMovie/include/movie.h");
    let obj = out.join("movie.o");
    assert!(
        Command::new("clang")
            .args([
                "-O3",
                "-mmacosx-version-min=15.0",
                "-fPIC",
                "-ISources/CMovie/include",
                "-I"
            ])
            .arg(format!("{ffmpeg}/include"))
            .args(["-c", "Sources/CMovie/movie.c", "-o"])
            .arg(&obj)
            .status()
            .unwrap()
            .success(),
        "Cannot compile CMovie. Check FFMPEG_PREFIX."
    );
    assert!(Command::new("ar")
        .arg("rcs")
        .arg(out.join("libmovie.a"))
        .arg(obj)
        .status()
        .unwrap()
        .success());
    println!("cargo:rustc-link-search=native={}", out.display());
    println!("cargo:rustc-link-search=native={ffmpeg}/lib");
    println!("cargo:rustc-link-lib=static=movie");
    for lib in [
        "avcodec",
        "avformat",
        "avutil",
        "swscale",
        "framework=CoreVideo",
    ] {
        println!("cargo:rustc-link-lib={lib}");
    }
}
