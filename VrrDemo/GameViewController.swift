//
//  GameViewController.swift
//  VrrDemo
//
//  Created by 吳文元 on 2026/12/17.
//

import Cocoa
import SwiftUI
import QuartzCore

/// Layer-hosting view backed by a CAMetalLayer. Reports drawable size changes to the renderer.
final class MetalLayerView: NSView {
    var onDrawableSizeChange: ((CGSize) -> Void)?

    var metalLayer: CAMetalLayer {
        // `makeBackingLayer` guarantees the type.
        layer as! CAMetalLayer
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
    }

    override func makeBackingLayer() -> CALayer {
        CAMetalLayer()
    }

    override func layout() {
        super.layout()
        updateDrawableSize()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDrawableSize()
    }

    private func updateDrawableSize() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1
        metalLayer.contentsScale = scale
        let size = CGSize(width: (bounds.width * scale).rounded(), height: (bounds.height * scale).rounded())
        onDrawableSizeChange?(size)
    }
}

// Our macOS specific view controller
class GameViewController: NSViewController {

    private var renderer: Renderer?
    private let pacing = FramePacingState()
    private lazy var hudModel = HUDModel(pacing: pacing)
    private var metalView: MetalLayerView!
    private var hudHostingView: NSHostingView<HUDView>!
    private var observers: [NSObjectProtocol] = []
    private var keyMonitor: Any?
    private var displayLink: CADisplayLink?
    private var probeView: NSView?
    private var probeTask: Task<Void, Never>?
    private var statusTask: Task<Void, Never>?
    private var metalStatusVisible = true

    override func loadView() {
        // Replace the storyboard's MTKView: we drive a CAMetalLayer from our own render thread
        // so frames can be presented at arbitrary intervals (required to exercise VRR).
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 1280, height: 800))
        let metalView = MetalLayerView(frame: container.bounds)
        metalView.autoresizingMask = [.width, .height]
        container.addSubview(metalView)
        self.metalView = metalView
        self.view = container
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        guard let device = MTLCreateSystemDefaultDevice() else {
            print("Metal is not supported on this device")
            return
        }
        guard device.supportsFamily(.metal4) else {
            print("Metal 4 is not supported")
            return
        }

        // Apply start-up options (see LaunchOptions.swift) before the first frame.
        let options = LaunchOptions.current
        print("VrrDemo launch options: \(options.summary)")
        pacing.updateSettings { settings in
            settings.presentedHandler = options.presentedHandler
            settings.mode = options.mode
            settings.targetFPS = options.fps
            settings.presentAfterMinimumDuration = options.presentAfterMinimumDuration
            if !options.metal4 { settings.submissionAPI = .metal3 }
        }
        hudModel.settings = pacing.settings
        hudModel.launchOptions = options

        do {
            let renderer = try Renderer(device: device, layer: metalView.metalLayer, pacing: pacing, options: options)
            let pacing = self.pacing
            metalView.onDrawableSizeChange = { [weak renderer, weak metalView] size in
                guard size.width > 0, size.height > 0 else { return }
                if pacing.settings.resizeOnMainThread {
                    // Resize in step with AppKit layout; the renderer adapts to the drawable it gets.
                    metalView?.metalLayer.drawableSize = size
                } else {
                    renderer?.setDrawableSize(size)
                }
            }
            self.renderer = renderer
        } catch {
            print("Renderer cannot be initialized: \(error)")
            return
        }

        // HUD overlay pinned to the top-left corner.
        hudModel.toggleFullScreenAction = { [weak self] in
            self?.view.window?.toggleFullScreen(nil)
        }
        guard options.hudView else { return }
        let hosting = NSHostingView(rootView: HUDView(model: hudModel))
        hosting.translatesAutoresizingMaskIntoConstraints = false
        hosting.isHidden = !options.hud
        hudHostingView = hosting
        attachHUD()
    }

    /// Adds the SwiftUI HUD to the view hierarchy, pinned to the top-left corner.
    private func attachHUD() {
        guard let hosting = hudHostingView, hosting.superview == nil else { return }
        view.addSubview(hosting)
        NSLayoutConstraint.activate([
            hosting.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 12),
            hosting.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            hosting.bottomAnchor.constraint(lessThanOrEqualTo: view.bottomAnchor, constant: -12),
        ])
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        guard let window = view.window else { return }

        window.collectionBehavior.insert(.fullScreenPrimary)
        window.backgroundColor = .black
        window.title = "VRR Demo"
        // Never let macOS reopen this window (possibly in full screen) after a crash or reboot.
        window.isRestorable = false

        let options = LaunchOptions.current
        installObservers(for: window)
        installKeyMonitor()

        if options.displayQueries {
            hudModel.display.refresh(for: window.screen)
        }
        hudModel.isFullScreen = window.styleMask.contains(.fullScreen)
        if options.hudView && !options.hudStatic {
            hudModel.startPolling()
        }
        if options.probeLayer {
            installProbeLayer(hz: options.probeHz)
        }

        switch options.driver {
        case .thread:
            renderer?.start(ownThread: true)
        case .displaylink:
            renderer?.start(ownThread: false)
            if displayLink == nil {
                // Same model as MTKView / the Xcode template: render on the main run loop per vsync.
                let link = view.displayLink(target: self, selector: #selector(displayLinkFired(_:)))
                link.add(to: .main, forMode: .common)
                displayLink = link
            }
        }

        if options.fullscreen, !window.styleMask.contains(.fullScreen) {
            // Give the first few windowed frames a chance to present before switching.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak window] in
                window?.toggleFullScreen(nil)
            }
        }
    }

    /// Minimal repro probe: a small plain layer-backed view above the Metal layer whose
    /// background colour changes `hz` times per second (never when `hz` is 0). No SwiftUI.
    private func installProbeLayer(hz: Double) {
        guard probeView == nil else { return }
        let probe = NSView(frame: NSRect(x: 24, y: view.bounds.height - 88, width: 64, height: 64))
        probe.autoresizingMask = [.maxXMargin, .minYMargin]
        probe.wantsLayer = true
        probe.layer?.backgroundColor = NSColor.systemRed.cgColor
        view.addSubview(probe)
        probeView = probe

        // With -probeContent the probe redraws text (new layer contents each tick), like the HUD does.
        var textLayer: CATextLayer?
        if LaunchOptions.current.probeContent {
            let layer = CATextLayer()
            layer.frame = probe.bounds
            layer.contentsScale = view.window?.backingScaleFactor ?? 2
            layer.fontSize = 22
            layer.alignmentMode = .center
            layer.foregroundColor = NSColor.white.cgColor
            layer.string = "0"
            probe.layer?.addSublayer(layer)
            textLayer = layer
        }

        guard hz > 0 else { return }
        probeTask = Task { [weak probe] in
            var counter = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1 / hz))
                guard let probe else { return }
                counter += 1
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                if let textLayer {
                    textLayer.string = "\(counter % 1000)"
                } else {
                    probe.layer?.backgroundColor = (counter.isMultiple(of: 2) ? NSColor.systemRed : NSColor.systemGreen).cgColor
                }
                CATransaction.commit()
            }
        }
    }

    // MARK: - Full screen status

    /// In full screen the SwiftUI HUD is taken out of the window and status is drawn by Metal
    /// into the frame instead, so no updating layer sits above the direct-to-display Metal layer.
    private var usesMetalStatusInFullScreen: Bool {
        !LaunchOptions.current.swiftUIHUDInFullScreen
    }

    private func willEnterFullScreen() {
        guard usesMetalStatusInFullScreen else { return }
        hudHostingView?.removeFromSuperview()
        metalStatusVisible = true
        startStatusOverlay()
    }

    private func didExitFullScreen() {
        guard usesMetalStatusInFullScreen else { return }
        stopStatusOverlay()
        attachHUD()
    }

    private func startStatusOverlay() {
        guard statusTask == nil else { return }
        statusTask = Task { [weak self] in
            while !Task.isCancelled {
                self?.updateStatusOverlay()
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    private func stopStatusOverlay() {
        statusTask?.cancel()
        statusTask = nil
        renderer?.setOverlay(pixels: nil)
    }

    private func updateStatusOverlay() {
        guard metalStatusVisible else {
            renderer?.setOverlay(pixels: nil)
            return
        }
        let settings = pacing.settings
        let stats = pacing.stats

        let presented = stats.presentedIntervalsMS.suffix(60)
        let average = presented.isEmpty ? 0 : presented.reduce(0, +) / Double(presented.count)
        let target = stats.currentTargetFPS

        let targetText: String
        switch settings.mode {
        case .fixed:
            targetText = String(format: "%.0f Hz", settings.targetFPS)
        case .sweep, .alternate, .random:
            targetText = String(format: "%.0f–%.0f Hz (now %.1f)", min(settings.minFPS, settings.maxFPS),
                                max(settings.minFPS, settings.maxFPS), target)
        case .unlimited:
            targetText = "unlimited"
        }
        let presentedText: String
        if !settings.presentedHandler {
            presentedText = "presented: n/a (presented handler off)"
        } else if average > 0 {
            presentedText = String(format: "presented %.1f fps  %.2f ms  min %.2f  max %.2f",
                                   1000 / average, average, presented.min() ?? 0, presented.max() ?? 0)
        } else {
            presentedText = "presented: waiting…"
        }

        let lines: [StatusOverlay.Line] = [
            .init(text: "VRR Demo — \(settings.mode.rawValue) \(targetText)", bold: true),
            .init(text: presentedText, color: NSColor(calibratedRed: 0.55, green: 0.95, blue: 0.55, alpha: 1)),
            .init(text: "minDuration \(settings.presentAfterMinimumDuration ? "on" : "off")  "
                  + "vsync \(settings.displaySyncEnabled ? "on" : "off")  "
                  + "API \(settings.submissionAPI.rawValue)  dropped \(stats.framesDropped)"),
            .init(text: "↑↓ rate (⇧ ×10)  ←→ min  M mode  P minDuration  V vsync  H hide  F exit",
                  color: NSColor(white: 0.7, alpha: 1)),
            .init(text: "SwiftUI HUD hidden in full screen (display driver hang workaround)",
                  color: NSColor(white: 0.5, alpha: 1)),
        ]
        renderer?.setOverlay(pixels: StatusOverlay.render(lines))
    }

    // MARK: - Keyboard controls

    /// Adjusts pacing from the keyboard; returns true when the key was handled.
    private func handleControlKey(_ event: NSEvent, shift: Bool) -> Bool {
        let step: Double = shift ? 10 : 1
        let maxFPS = hudModel.sliderMaxFPS
        func clamp(_ value: Double) -> Double { min(max(value, 10), maxFPS) }

        var settings = hudModel.settings
        switch event.keyCode {
        case 126, 125:  // up / down: fixed rate, or the upper bound of the varying modes
            let delta = event.keyCode == 126 ? step : -step
            if settings.mode == .fixed {
                settings.targetFPS = clamp(settings.targetFPS + delta)
            } else {
                settings.maxFPS = clamp(settings.maxFPS + delta)
            }
        case 124, 123:  // right / left: lower bound of the varying modes
            settings.minFPS = clamp(settings.minFPS + (event.keyCode == 124 ? step : -step))
        default:
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "m":
                let modes = PacingMode.allCases
                let index = modes.firstIndex(of: settings.mode) ?? 0
                settings.mode = modes[(index + 1) % modes.count]
            case "p":
                settings.presentAfterMinimumDuration.toggle()
            case "v":
                settings.displaySyncEnabled.toggle()
            default:
                return false
            }
        }
        hudModel.settings = settings
        updateStatusOverlayIfActive()
        return true
    }

    private func updateStatusOverlayIfActive() {
        if statusTask != nil { updateStatusOverlay() }
    }

    @objc private func displayLinkFired(_ link: CADisplayLink) {
        autoreleasepool {
            renderer?.renderTick(paced: false)
        }
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        displayLink?.invalidate()
        displayLink = nil
        probeTask?.cancel()
        probeTask = nil
        stopStatusOverlay()
        renderer?.stop()
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
    }

    private func installObservers(for window: NSWindow) {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default

        // Refresh display info after a modeset, a screen change, or entering/leaving full screen.
        let refresh: @Sendable (Notification) -> Void = { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let window = self.view.window else { return }
                if LaunchOptions.current.displayQueries {
                    self.hudModel.display.refresh(for: window.screen)
                }
                self.hudModel.isFullScreen = window.styleMask.contains(.fullScreen)
            }
        }
        if LaunchOptions.current.displayQueries {
            observers.append(center.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                                object: nil, queue: .main, using: refresh))
        }
        for name in [NSWindow.didChangeScreenNotification,
                     NSWindow.didEnterFullScreenNotification,
                     NSWindow.didExitFullScreenNotification] {
            observers.append(center.addObserver(forName: name, object: window, queue: .main, using: refresh))
        }

        // Swap the SwiftUI HUD for the in-frame Metal status before the full-screen transition
        // (i.e. before the layer goes direct-to-display), and back after leaving full screen.
        observers.append(center.addObserver(forName: NSWindow.willEnterFullScreenNotification,
                                            object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.willEnterFullScreen() }
        })
        observers.append(center.addObserver(forName: NSWindow.didExitFullScreenNotification,
                                            object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.didExitFullScreen() }
        })
    }

    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                .subtracting([.capsLock, .numericPad, .function])
            guard flags.isEmpty || flags == .shift else { return event }

            switch event.charactersIgnoringModifiers?.lowercased() {
            case "h":
                if self.statusTask != nil {
                    // Full screen: toggle the in-frame status overlay.
                    self.metalStatusVisible.toggle()
                    self.updateStatusOverlay()
                } else {
                    self.hudHostingView?.isHidden.toggle()
                }
                return nil
            case "f":
                self.view.window?.toggleFullScreen(nil)
                return nil
            default:
                return self.handleControlKey(event, shift: flags == .shift) ? nil : event
            }
        }
    }
}
