//
//  DisplayModeController.swift
//  VrrDemo
//
//  macOS equivalent of a Linux DRM/KMS "modeset": enumerates the CGDisplayModes
//  (resolution + refresh rate) of the display the window is on and switches to
//  one via Quartz Display Services display configuration transactions.
//

import AppKit
import CoreGraphics
import Observation

/// One selectable display mode.
struct DisplayModeOption: Identifiable, Hashable {
    let id: Int32            // IODisplayModeID, unique per display
    let mode: CGDisplayMode
    let label: String

    init(mode: CGDisplayMode) {
        self.id = mode.ioDisplayModeID
        self.mode = mode
        self.label = DisplayModeOption.describe(mode)
    }

    static func describe(_ mode: CGDisplayMode) -> String {
        let refresh = mode.refreshRate > 0 ? String(format: "%.2f Hz", mode.refreshRate) : "default Hz"
        let hiDPI = mode.pixelWidth > mode.width ? " HiDPI" : ""
        return "\(mode.width)×\(mode.height) @ \(refresh)\(hiDPI)  [\(mode.pixelWidth)×\(mode.pixelHeight)]"
    }

    static func == (lhs: DisplayModeOption, rhs: DisplayModeOption) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

/// Information about the screen hosting the window, including its variable refresh range.
struct ScreenInfo {
    var name: String = "—"
    var displayID: CGDirectDisplayID = 0
    var maxFPS: Int = 0
    var minRefreshInterval: TimeInterval = 0
    var maxRefreshInterval: TimeInterval = 0
    var updateGranularity: TimeInterval = 0
    var currentMode: String = "—"

    /// The screen reports a refresh range, i.e. ProMotion or Adaptive-Sync is active.
    var supportsVariableRefresh: Bool {
        minRefreshInterval > 0 && maxRefreshInterval > minRefreshInterval + 0.0001
    }

    var refreshRangeDescription: String {
        guard minRefreshInterval > 0 else { return "unknown" }
        let hi = 1 / minRefreshInterval
        let lo = maxRefreshInterval > 0 ? 1 / maxRefreshInterval : hi
        return supportsVariableRefresh
            ? String(format: "%.0f – %.0f Hz", lo, hi)
            : String(format: "fixed %.0f Hz", hi)
    }
}

@MainActor
@Observable
final class DisplayModeController {
    private(set) var screenInfo = ScreenInfo()
    private(set) var modes: [DisplayModeOption] = []
    var selectedModeID: Int32?
    /// Keep the new mode after the app quits (`.permanently`) instead of reverting (`.forSession`).
    var persistAfterQuit = false
    private(set) var statusMessage: String?

    /// Mode active before our first modeset, per display, so it can be restored.
    private var originalModes: [CGDirectDisplayID: CGDisplayMode] = [:]

    var canRestore: Bool { originalModes[screenInfo.displayID] != nil }

    /// Re-reads the display info and available modes for `screen`.
    func refresh(for screen: NSScreen?) {
        guard let screen,
              let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            return
        }
        let displayID = CGDirectDisplayID(number.uint32Value)

        var info = ScreenInfo()
        info.name = screen.localizedName
        info.displayID = displayID
        info.maxFPS = screen.maximumFramesPerSecond
        info.minRefreshInterval = screen.minimumRefreshInterval
        info.maxRefreshInterval = screen.maximumRefreshInterval
        info.updateGranularity = screen.displayUpdateGranularity

        let current = CGDisplayCopyDisplayMode(displayID)
        info.currentMode = current.map(DisplayModeOption.describe) ?? "—"
        screenInfo = info

        // Include duplicate low-resolution (non-HiDPI) modes so every timing is visible to QA.
        let options = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        let all = (CGDisplayCopyAllDisplayModes(displayID, options) as? [CGDisplayMode]) ?? []
        modes = all
            .filter { $0.isUsableForDesktopGUI() }
            .map(DisplayModeOption.init)
            .sorted { a, b in
                if a.mode.width != b.mode.width { return a.mode.width > b.mode.width }
                if a.mode.height != b.mode.height { return a.mode.height > b.mode.height }
                if a.mode.refreshRate != b.mode.refreshRate { return a.mode.refreshRate > b.mode.refreshRate }
                return a.mode.pixelWidth > b.mode.pixelWidth
            }

        if let current, selectedModeID == nil || !modes.contains(where: { $0.id == selectedModeID }) {
            selectedModeID = current.ioDisplayModeID
        }
    }

    /// Performs the modeset to the selected mode.
    func applySelectedMode() {
        let displayID = screenInfo.displayID
        guard let option = modes.first(where: { $0.id == selectedModeID }) else {
            statusMessage = "No mode selected."
            return
        }
        if originalModes[displayID] == nil {
            originalModes[displayID] = CGDisplayCopyDisplayMode(displayID)
        }
        setMode(option.mode, on: displayID, option: persistAfterQuit ? .permanently : .forSession)
    }

    /// Restores the mode that was active before the first modeset.
    func restoreOriginalMode() {
        let displayID = screenInfo.displayID
        guard let original = originalModes[displayID] else { return }
        if setMode(original, on: displayID, option: .forSession) {
            originalModes[displayID] = nil
            selectedModeID = original.ioDisplayModeID
        }
    }

    @discardableResult
    private func setMode(_ mode: CGDisplayMode, on displayID: CGDirectDisplayID,
                         option: CGConfigureOption) -> Bool {
        var config: CGDisplayConfigRef?
        var error = CGBeginDisplayConfiguration(&config)
        guard error == .success, let config else {
            statusMessage = "CGBeginDisplayConfiguration failed (\(error.rawValue))."
            return false
        }

        error = CGConfigureDisplayWithDisplayMode(config, displayID, mode, nil)
        guard error == .success else {
            CGCancelDisplayConfiguration(config)
            statusMessage = "CGConfigureDisplayWithDisplayMode failed (\(error.rawValue))."
            return false
        }

        error = CGCompleteDisplayConfiguration(config, option)
        guard error == .success else {
            statusMessage = "CGCompleteDisplayConfiguration failed (\(error.rawValue))."
            return false
        }

        statusMessage = "Switched to \(DisplayModeOption.describe(mode))."
        return true
    }
}
