fn main() {
    println!("cargo:rerun-if-changed=../../native/privacy.h");
    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("macos") {
        let source = "../../native/macos/system_cursor.m";
        let clipboard = "../../native/macos/clipboard.m";
        println!("cargo:rerun-if-changed={source}");
        println!("cargo:rerun-if-changed={clipboard}");
        cc::Build::new()
            .file(source)
            .file(clipboard)
            .flag("-fobjc-arc")
            .compile("nexdesk_cursor");
        println!("cargo:rustc-link-lib=framework=AppKit");
        println!("cargo:rustc-link-lib=framework=ImageIO");
        println!("cargo:rustc-link-lib=framework=ApplicationServices");
        let source = "../../native/macos/system_info.m";
        println!("cargo:rerun-if-changed={source}");
        cc::Build::new()
            .file(source)
            .flag("-fobjc-arc")
            .compile("nexdesk_metal_info");
        println!("cargo:rustc-link-lib=framework=Metal");
        println!("cargo:rustc-link-lib=framework=CoreGraphics");
        let source = "../../native/macos/remote_devices.m";
        let power = "../../native/macos/power.m";
        let privacy = "../../native/macos/privacy.m";
        let virtual_display = "../../native/macos/virtual_display.m";
        println!("cargo:rerun-if-changed={virtual_display}");
        println!("cargo:rerun-if-changed={privacy}");
        println!("cargo:rustc-link-lib=framework=Carbon");
        println!("cargo:rerun-if-changed={source}");
        println!("cargo:rerun-if-changed={power}");
        cc::Build::new()
            .file(source)
            .file(power)
            .file(privacy)
            .flag("-fobjc-arc")
            .compile("nexdesk_av_devices");
        cc::Build::new()
            .file(virtual_display)
            .flag("-fobjc-arc")
            .flag("-fobjc-arc-exceptions")
            .compile("nexdesk_virtual_display");
        println!("cargo:rustc-link-lib=framework=CoreAudio");
        println!("cargo:rustc-link-lib=framework=AVFoundation");
        println!("cargo:rustc-link-lib=framework=IOKit");
    } else if std::env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("windows") {
        let source = "../../native/windows/system_info.cpp";
        println!("cargo:rerun-if-changed={source}");
        println!("cargo:rerun-if-changed=../../native/windows/dxgi_adapters.h");
        let devices = "../../native/windows/remote_devices.cpp";
        let privacy = "../../native/windows/privacy.cpp";
        let virtual_display = "../../native/windows/virtual_display.cpp";
        println!("cargo:rerun-if-changed={virtual_display}");
        println!("cargo:rerun-if-changed={privacy}");
        for lib in ["user32", "gdi32", "dwmapi", "uuid", "setupapi", "cfgmgr32"] {
            println!("cargo:rustc-link-lib={lib}");
        }
        let clipboard = "../../native/windows/clipboard.cpp";
        println!("cargo:rerun-if-changed={devices}");
        println!("cargo:rerun-if-changed={clipboard}");
        cc::Build::new()
            .cpp(true)
            .std("c++17")
            .file(source)
            .file(devices)
            .file(privacy)
            .file(virtual_display)
            .file(clipboard)
            .compile("nexdesk_dxgi_info");
        println!("cargo:rustc-link-lib=dxgi");
        for library in ["mf", "mfplat", "mfuuid", "ole32", "windowscodecs"] {
            println!("cargo:rustc-link-lib={library}");
        }
    }
}
