//
//  LaunchOptions.swift
//  VrrDemo
//
//  Start-up configuration. Values come from UserDefaults, so they can be passed on the
//  command line and only apply to that launch, e.g.:
//
//    open VrrDemo.app --args -fullscreen YES -mode sweep
//
//  Every option defaults to the normal behaviour of the demo.
//
//  General
//    -fullscreen YES|NO            Enter full screen 1 s after launch.
//    -mode fixed|sweep|alternate|random|unlimited, -fps <n>
//                                  Initial pacing mode and fixed rate.
//    -presentAfterMinimumDuration YES|NO
//    -hud YES|NO                   Show the windowed SwiftUI HUD at launch (H toggles it).
//
//  Diagnostics (used to bisect the full-screen display-driver hang; see README.md)
//    -metal4 YES|NO                NO = pure Metal 3; never touches Metal 4 APIs or the layer's residency set.
//    -presentedHandler YES|NO      Register addPresentedHandler on every drawable.
//    -pixelFormat srgb|unorm       bgra8Unorm_srgb (no colour space) or bgra8Unorm + sRGB colour space.
//    -driver thread|displaylink    CPU-paced render thread, or an NSView display link on the main thread.
//    -displayQueries YES|NO        Query display modes / refresh range on launch and screen changes.
//    -hudView YES|NO               Create the SwiftUI HUD view at all.
//    -hudMaterial YES|NO           HUD blur background or opaque colour.
//    -hudStatic YES|NO             Never refresh the HUD after it appears.
//    -probeLayer YES|NO, -probeHz <n>, -probeContent YES|NO
//                                  Small layer above the Metal layer changing colour (or text) n times/s.
//    -swiftUIHUDInFullScreen YES|NO
//                                  Keep the SwiftUI HUD in full screen. YES reproduces the display hang.
//

import Foundation

nonisolated struct LaunchOptions: Sendable {
    /// Layer output format.
    enum PixelFormat: String, Sendable {
        /// `bgra8Unorm_srgb`, no layer colour space (the original configuration).
        case srgb
        /// `bgra8Unorm` with an explicit sRGB layer colour space; the shader gamma-encodes.
        case unorm
    }

    /// Create Metal 4 objects and attach `CAMetalLayer.residencySet` to a Metal 4 queue.
    /// When false the app is pure Metal 3 and never touches Metal 4 APIs.
    var metal4: Bool = true
    /// Register `addPresentedHandler` on every drawable (initial value; also toggleable in the HUD).
    var presentedHandler: Bool = true
    var pixelFormat: PixelFormat = .srgb
    /// Enter full screen automatically shortly after launch.
    var fullscreen: Bool = false
    /// Show the HUD at launch.
    var hud: Bool = true
    /// Initial pacing mode / rate.
    var mode: PacingMode = .fixed
    var fps: Double = 60
    /// Initial value of `present(afterMinimumDuration:)` usage.
    var presentAfterMinimumDuration: Bool = true

    /// What drives frames.
    enum Driver: String, Sendable {
        /// Dedicated render thread, CPU-paced with mach_wait_until (arbitrary frame intervals).
        case thread
        /// NSView display link on the main run loop, like MTKView / the Xcode template.
        case displaylink
    }
    var driver: Driver = .thread
    /// Query display modes / refresh range (CGDisplayCopyAllDisplayModes, NSScreen) at launch and
    /// on every screen or full-screen change. When false the app never queries the display.
    var displayQueries: Bool = true
    /// Create the SwiftUI HUD view at all (`-hud NO` only hides it; this removes it from the hierarchy).
    var hudView: Bool = true
    /// HUD background: blurred material (YES) or a plain opaque colour (NO).
    var hudMaterial: Bool = true
    /// Never refresh the HUD after it appears (no stats polling, so no periodic layer updates).
    var hudStatic: Bool = false
    /// Add a minimal non-SwiftUI probe: a small plain layer over the Metal layer.
    var probeLayer: Bool = false
    /// How often the probe layer changes colour per second; 0 = never (static layer).
    var probeHz: Double = 10
    /// Probe redraws a text counter (new layer contents/bitmap each tick) instead of changing colour.
    var probeContent: Bool = false
    /// Keep the SwiftUI HUD in the window while in full screen (reproduces the display hang).
    /// Default NO: the HUD is removed in full screen and status is drawn by Metal instead.
    var swiftUIHUDInFullScreen: Bool = false

    static let current: LaunchOptions = {
        let defaults = UserDefaults.standard
        var options = LaunchOptions()
        if defaults.object(forKey: "metal4") != nil { options.metal4 = defaults.bool(forKey: "metal4") }
        if defaults.object(forKey: "presentedHandler") != nil {
            options.presentedHandler = defaults.bool(forKey: "presentedHandler")
        }
        if let value = defaults.string(forKey: "pixelFormat"), let format = PixelFormat(rawValue: value.lowercased()) {
            options.pixelFormat = format
        }
        if defaults.object(forKey: "fullscreen") != nil { options.fullscreen = defaults.bool(forKey: "fullscreen") }
        if defaults.object(forKey: "hud") != nil { options.hud = defaults.bool(forKey: "hud") }
        if let value = defaults.string(forKey: "mode"),
           let mode = PacingMode.allCases.first(where: { $0.rawValue.lowercased() == value.lowercased() }) {
            options.mode = mode
        }
        if defaults.object(forKey: "fps") != nil { options.fps = defaults.double(forKey: "fps") }
        if defaults.object(forKey: "presentAfterMinimumDuration") != nil {
            options.presentAfterMinimumDuration = defaults.bool(forKey: "presentAfterMinimumDuration")
        }
        if let value = defaults.string(forKey: "driver"), let driver = Driver(rawValue: value.lowercased()) {
            options.driver = driver
        }
        if defaults.object(forKey: "displayQueries") != nil {
            options.displayQueries = defaults.bool(forKey: "displayQueries")
        }
        if defaults.object(forKey: "hudView") != nil { options.hudView = defaults.bool(forKey: "hudView") }
        if defaults.object(forKey: "hudMaterial") != nil { options.hudMaterial = defaults.bool(forKey: "hudMaterial") }
        if defaults.object(forKey: "hudStatic") != nil { options.hudStatic = defaults.bool(forKey: "hudStatic") }
        if defaults.object(forKey: "probeLayer") != nil { options.probeLayer = defaults.bool(forKey: "probeLayer") }
        if defaults.object(forKey: "probeHz") != nil { options.probeHz = max(0, defaults.double(forKey: "probeHz")) }
        if defaults.object(forKey: "probeContent") != nil { options.probeContent = defaults.bool(forKey: "probeContent") }
        if defaults.object(forKey: "swiftUIHUDInFullScreen") != nil {
            options.swiftUIHUDInFullScreen = defaults.bool(forKey: "swiftUIHUDInFullScreen")
        }
        return options
    }()

    /// One-line summary for the HUD and logs.
    var summary: String {
        func yn(_ value: Bool) -> String { value ? "YES" : "NO" }
        return "metal4=\(yn(metal4)) presentedHandler=\(yn(presentedHandler)) pixelFormat=\(pixelFormat.rawValue) "
            + "driver=\(driver.rawValue) displayQueries=\(yn(displayQueries)) hudView=\(yn(hudView)) "
            + "hudMaterial=\(yn(hudMaterial)) hudStatic=\(yn(hudStatic)) "
            + "probeLayer=\(yn(probeLayer)) probeHz=\(probeHz.formatted()) probeContent=\(yn(probeContent)) "
            + "swiftUIHUDInFullScreen=\(yn(swiftUIHUDInFullScreen))"
    }
}
