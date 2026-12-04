fn main() {
    println!("cargo:rerun-if-changed=native/bridge.m");
    println!("cargo:rerun-if-changed=native/bridge.h");
    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() != Ok("macos") {
        return;
    }

    cc::Build::new()
        .file("native/bridge.m")
        .flag("-fobjc-arc")
        .flag("-fblocks")
        .flag("-Werror=implicit-function-declaration")
        .compile("retroscr_bridge");

    for framework in [
        "Foundation", "AppKit", "CoreGraphics", "CoreMedia", "CoreVideo",
        "ScreenCaptureKit", "Metal", "QuartzCore",
    ] {
        println!("cargo:rustc-link-lib=framework={framework}");
    }
}
