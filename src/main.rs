//! retroscr: capture the main display, apply a Metal shader, show an overlay.

#[cfg(any(target_os = "macos", test))]
mod preset;
#[cfg(target_os = "macos")]
mod renderer;

fn main() {
    if std::env::args_os().any(|arg| arg == "--version") {
        println!("retroscr {}", env!("CARGO_PKG_VERSION"));
        return;
    }
    if std::env::args_os().any(|arg| arg == "--help" || arg == "-h") {
        println!("retroscr {}\nA macOS menu bar CRT overlay.\n\nLaunch without arguments. Use the menu bar to enable, disable, select an effect, or open Settings.\nScreen recording permission is required.", env!("CARGO_PKG_VERSION"));
        return;
    }

    #[cfg(target_os = "macos")]
    {
        extern "C" { fn rs_run() -> i32; }
        // AppKit must run on the original main thread.
        let code = unsafe { rs_run() };
        if code != 0 {
            std::process::exit(code);
        }
    }

    #[cfg(not(target_os = "macos"))]
    {
        eprintln!("retroscr requires macOS 13 or later.");
        std::process::exit(1);
    }
}
