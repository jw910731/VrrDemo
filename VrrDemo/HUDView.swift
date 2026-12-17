//
//  HUDView.swift
//  VrrDemo
//
//  SwiftUI overlay to control frame pacing, inspect timing and switch display modes.
//

import SwiftUI
import Observation

/// Main-actor model backing the HUD. Pushes edits to the render thread and polls statistics.
@MainActor
@Observable
final class HUDModel {
    let pacing: FramePacingState
    var display = DisplayModeController()

    var settings: PacingSettings {
        didSet { pacing.settings = settings }
    }
    private(set) var stats = FrameStats()
    var isFullScreen = false
    var launchOptions = LaunchOptions()

    /// Installed by the view controller.
    var toggleFullScreenAction: () -> Void = {}

    @ObservationIgnored private var pollTask: Task<Void, Never>?

    init(pacing: FramePacingState) {
        self.pacing = pacing
        self.settings = pacing.settings
    }

    /// Polls render-thread statistics at 10 Hz (cheap; avoids per-frame SwiftUI updates).
    func startPolling() {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                self.stats = self.pacing.stats
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    /// Upper bound for the FPS sliders.
    var sliderMaxFPS: Double {
        max(240, Double(display.screenInfo.maxFPS))
    }
}

struct HUDView: View {
    @Bindable var model: HUDModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                header
                Divider()
                displaySection
                Divider()
                timingSection
                Divider()
                pacingSection
                Divider()
                modesetSection
                Divider()
                diagnosticsSection
                Text("H: hide · F: full screen · ↑↓←→ rate · M mode · P / V toggles. "
                     + "Adaptive-Sync on macOS requires full screen; there this panel is replaced by an in-frame status panel.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .padding(14)
        }
        .frame(width: 360)
        .frame(maxHeight: 820)
        .fixedSize(horizontal: false, vertical: true)
        .background(hudBackground, in: .rect(cornerRadius: 14))
        .monospacedDigit()
    }

    /// Blurred material by default; `-hudMaterial NO` uses an opaque colour (no backdrop sampling).
    private var hudBackground: AnyShapeStyle {
        model.launchOptions.hudMaterial
            ? AnyShapeStyle(.regularMaterial)
            : AnyShapeStyle(Color(white: 0.12))
    }

    // MARK: Sections

    private var header: some View {
        HStack {
            Text("VRR Demo")
                .font(.headline)
            Spacer()
            Button(model.isFullScreen ? "Exit Full Screen" : "Full Screen") {
                model.toggleFullScreenAction()
            }
        }
    }

    private var displaySection: some View {
        let info = model.display.screenInfo
        return VStack(alignment: .leading, spacing: 4) {
            LabeledContent("Display", value: info.name)
            LabeledContent("Mode", value: info.currentMode)
            LabeledContent("Refresh range", value: info.refreshRangeDescription)
            LabeledContent("Variable refresh") {
                Text(info.supportsVariableRefresh ? "Active" : "Not reported")
                    .foregroundStyle(info.supportsVariableRefresh ? .green : .orange)
            }
            if info.updateGranularity > 0 {
                LabeledContent("Granularity", value: String(format: "%.2f ms", info.updateGranularity * 1000))
            }
        }
        .font(.callout)
    }

    private var timingSection: some View {
        let presented = model.stats.presentedIntervalsMS.suffix(60)
        let avg = presented.isEmpty ? 0 : presented.reduce(0, +) / Double(presented.count)
        let minV = presented.min() ?? 0
        let maxV = presented.max() ?? 0
        let target = model.stats.currentTargetFPS
        let size = model.stats.drawableSize

        return VStack(alignment: .leading, spacing: 4) {
            LabeledContent("Target", value: target > 0 ? String(format: "%.1f fps (%.2f ms)", target, 1000 / target) : "unlimited")
            LabeledContent("Presented", value: avg > 0 ? String(format: "%.1f fps (%.2f ms)", 1000 / avg, avg) : "—")
            LabeledContent("Interval min / max", value: String(format: "%.2f / %.2f ms", minV, maxV))
            LabeledContent("Frames / dropped", value: "\(model.stats.framesRendered) / \(model.stats.framesDropped)")
            LabeledContent("Drawable", value: "\(Int(size.width))×\(Int(size.height))")
            FrameTimeGraph(presented: model.stats.presentedIntervalsMS,
                           cpu: model.stats.cpuIntervalsMS,
                           targetMS: target > 0 ? 1000 / target : nil)
                .frame(height: 90)
            HStack(spacing: 12) {
                Label("presented", systemImage: "circle.fill").foregroundStyle(.green)
                Label("CPU", systemImage: "circle.fill").foregroundStyle(.blue)
                Label("target", systemImage: "circle.fill").foregroundStyle(.yellow)
            }
            .font(.caption2)
            .labelStyle(.titleAndIcon)
        }
        .font(.callout)
    }

    private var pacingSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Pacing", selection: $model.settings.mode) {
                ForEach(PacingMode.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }

            switch model.settings.mode {
            case .fixed:
                fpsSlider("Refresh rate", value: $model.settings.targetFPS)
                presetButtons
            case .sweep, .alternate, .random:
                fpsSlider("Min", value: $model.settings.minFPS)
                fpsSlider("Max", value: $model.settings.maxFPS)
                if model.settings.mode != .random {
                    sliderRow("Period", value: $model.settings.period, range: 1...20, format: "%.1f s")
                }
            case .unlimited:
                Text("Rendering as fast as the drawable queue allows.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            sliderRow("Camera speed", value: $model.settings.cameraSpeed, range: 0...3, format: "%.2f rad/s")
            sliderRow("Extra CPU load", value: $model.settings.extraWorkMS, range: 0...50, format: "%.1f ms")

            Toggle("Present after minimum duration", isOn: $model.settings.presentAfterMinimumDuration)
                .help("Uses MTLDrawable.present(afterMinimumDuration:), the recommended pacing API for adaptive-sync displays.")
            Toggle("Display sync (V-Sync)", isOn: $model.settings.displaySyncEnabled)
                .help("CAMetalLayer.displaySyncEnabled. Turn off to allow tearing.")
        }
        .font(.callout)
    }

    private var presetButtons: some View {
        HStack {
            ForEach([30.0, 48, 60, 75, 90, 120, 144], id: \.self) { fps in
                Button("\(Int(fps))") { model.settings.targetFPS = fps }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
            }
        }
    }

    private var modesetSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Display Mode (modeset)")
                .font(.subheadline.bold())
            Picker("Mode", selection: $model.display.selectedModeID) {
                ForEach(model.display.modes) { option in
                    Text(option.label).tag(Optional(option.id))
                }
            }
            .labelsHidden()
            Toggle("Keep after quit", isOn: $model.display.persistAfterQuit)
            HStack {
                Button("Apply Display Mode") {
                    model.display.applySelectedMode()
                }
                .buttonStyle(.borderedProminent)
                Button("Restore") {
                    model.display.restoreOriginalMode()
                }
                .disabled(!model.display.canRestore)
            }
            if let message = model.display.statusMessage {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .font(.callout)
    }

    private var diagnosticsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Diagnostics")
                .font(.subheadline.bold())
            Picker("Submission", selection: $model.settings.submissionAPI) {
                ForEach(SubmissionAPI.allCases) { api in
                    Text(api.rawValue).tag(api)
                }
            }
            .pickerStyle(.segmented)
            .disabled(!model.launchOptions.metal4)
            .help("Metal 4: MTL4CommandQueue waitForDrawable/signalDrawable. Metal 3: MTLCommandBuffer.present(_:).")
            Toggle("Resize drawable on main thread", isOn: $model.settings.resizeOnMainThread)
                .help("Set CAMetalLayer.drawableSize during AppKit layout instead of from the render thread.")
            Toggle("Presented handler", isOn: $model.settings.presentedHandler)
                .help("MTLDrawable.addPresentedHandler on every frame. Off disables the 'Presented' timing stats.")
            Text("Launch: \(model.launchOptions.summary)")
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
            Text("Change these while windowed, then enter full screen.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .font(.callout)
    }

    // MARK: Helpers

    private func fpsSlider(_ title: String, value: Binding<Double>) -> some View {
        sliderRow(title, value: value, range: 10...model.sliderMaxFPS, format: "%.0f Hz", step: 1)
    }

    private func sliderRow(_ title: String, value: Binding<Double>, range: ClosedRange<Double>,
                           format: String, step: Double? = nil) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title)
                Spacer()
                Text(String(format: format, value.wrappedValue))
                    .foregroundStyle(.secondary)
            }
            if let step {
                Slider(value: value, in: range, step: step)
            } else {
                Slider(value: value, in: range)
            }
        }
    }
}

/// Simple frame-time plot: presented intervals, CPU intervals and the target interval.
struct FrameTimeGraph: View {
    let presented: [Double]
    let cpu: [Double]
    let targetMS: Double?

    var body: some View {
        Canvas { context, size in
            let maxMS = max(34, (presented.max() ?? 0) * 1.1, (targetMS ?? 0) * 1.3)
            func y(_ ms: Double) -> CGFloat { size.height - CGFloat(min(ms, maxMS) / maxMS) * size.height }

            // Reference lines at common refresh intervals.
            for hz in [144.0, 120, 60, 30] where 1000 / hz < maxMS {
                var line = Path()
                line.move(to: CGPoint(x: 0, y: y(1000 / hz)))
                line.addLine(to: CGPoint(x: size.width, y: y(1000 / hz)))
                context.stroke(line, with: .color(.white.opacity(0.12)), lineWidth: 1)
                context.draw(Text("\(Int(hz))").font(.system(size: 8)).foregroundStyle(.secondary),
                             at: CGPoint(x: size.width - 2, y: y(1000 / hz) - 5), anchor: .trailing)
            }

            if let targetMS {
                var line = Path()
                line.move(to: CGPoint(x: 0, y: y(targetMS)))
                line.addLine(to: CGPoint(x: size.width, y: y(targetMS)))
                context.stroke(line, with: .color(.yellow.opacity(0.7)), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
            }

            func plot(_ values: [Double], color: Color) {
                guard values.count > 1 else { return }
                let step = size.width / CGFloat(FrameStats.historyLength - 1)
                let offset = CGFloat(FrameStats.historyLength - values.count) * step
                var path = Path()
                for (i, v) in values.enumerated() {
                    let point = CGPoint(x: offset + CGFloat(i) * step, y: y(v))
                    if i == 0 { path.move(to: point) } else { path.addLine(to: point) }
                }
                context.stroke(path, with: .color(color), lineWidth: 1.2)
            }
            plot(cpu, color: .blue.opacity(0.7))
            plot(presented, color: .green)
        }
        .background(.black.opacity(0.25), in: .rect(cornerRadius: 6))
    }
}
