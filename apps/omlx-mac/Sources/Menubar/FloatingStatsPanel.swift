// FloatingStatsPanel — a persistent, always-on-top stats window that keeps the
// throughput, memory-headroom and host readings on screen without a menu open
// and without a browser tab.
//
// WHY THIS EXISTS. Every existing surface is transient or external: the LIV/AVG/ALL
// items are menu-bar glyphs you have to click to read in detail, the Serving Stats and
// System panels only exist while a menu is tracking, and the web dashboard is a browser
// tab — which on this machine is a measured problem, not a style preference (watching a
// streaming counter in a tab is a repaint loop that contends with the model for the same
// AGX queue; see the estate's O-12 record). A single NSPanel driven by the data the
// menubar ALREADY fetches costs one extra composited window and no extra HTTP.
//
// IT ADDS NO POLLING. MenubarController assembles a FloatingStatsSnapshot from
// MenubarMetricsStore + MenubarStatsPoller + SystemStatsSampler on ticks that already
// happen, and pushes it in. Value-driven, like SystemStatsPanels: the hosted root view is
// replaced wholesale when the snapshot changes, so the panel does not depend on
// Observation and never owns a URLSession of its own.
//
// SWIFT 6. Everything here is @MainActor; the snapshot is a Sendable value type and is
// the only thing that crosses a boundary. No notifications are posted from anywhere but
// the main actor.

import AppKit
import SwiftUI

// MARK: - What the panel shows

/// One throughput series as rendered: the metric kind, its current reading and
/// the rolling history behind its graphs.
struct FloatingMetricRow: Equatable, Sendable {
    let kind: MenubarMetricsStore.Kind
    let rates: MetricRates?
    let series: MenubarMetricsStore.Series
}

/// Everything the panel renders. Flattened rather than embedding
/// `SystemStatsSnapshot` wholesale so the whole thing stays `Equatable` — the
/// controller uses that equality to skip repaints, because assigning an
/// identical SwiftUI tree to a hosting view still costs a composite.
struct FloatingStatsSnapshot: Equatable, Sendable {
    var rows: [FloatingMetricRow] = []
    var serverRunning = false

    // Live activity, straight from /admin/api/activity via the poller.
    var liveActivityTitle: String?
    var liveActivityDetail: String?

    // Server-side, from /api/status (already fetched on every tick).
    var serverVersion: String?
    var serverUptimeSeconds: Double?
    var modelsLoaded: Int?
    var activeRequests: Int?
    var waitingRequests: Int?
    /// The row this panel mainly exists for: the arm's own resident footprint and
    /// the memory-guard ceiling it is measured against, in bytes. On a box where
    /// the ceiling is the failure mode, "how close am I" is the only number that
    /// predicts a guard flap before it shows up as slow decode.
    var modelMemoryUsedBytes: UInt64?
    var modelMemoryCeilingBytes: UInt64?

    // Host metrics, from the menubar's own Mach/IOKit sampler (public API only).
    var gpuUsage: Double?
    var gpuMemoryInUseBytes: UInt64?
    var memoryTotalBytes: UInt64 = 0
    var memoryUsedBytes: UInt64 = 0
    var memoryWiredBytes: UInt64 = 0
    var loadAverages: [Double] = []
    var thermalState: ProcessInfo.ThermalState = .nominal
}

// MARK: - Controller

/// Owns the panel and repaints it from pushed snapshots. Created lazily by
/// MenubarController; `isVisible` is what the sampling-timer and poller-intensity
/// decisions key off, so a hidden panel costs literally nothing.
@MainActor
final class FloatingStatsPanelController: NSObject, NSWindowDelegate {

    /// Posted when the panel is closed by its own close button, so the owner can
    /// un-tick the menu item and the Appearance toggle. `hide()` for the owner's
    /// own state changes does NOT post it — that would bounce back as a toggle.
    static let didCloseNotification = Notification.Name("OMLXFloatingStatsPanelDidClose")

    private static let autosaveName = "OMLXFloatingStatsPanel"
    private static let panelWidth: CGFloat = 300

    private(set) var isVisible = false

    private var panel: NSPanel?
    private var host: NSHostingView<AnyView>?
    private var snapshot = FloatingStatsSnapshot()

    // MARK: Visibility

    func toggle() {
        if isVisible {
            hide()
        } else {
            show()
        }
    }

    func show() {
        let window = panel ?? makePanel()
        panel = window
        repaint(force: true)
        window.orderFrontRegardless()
        isVisible = true
    }

    func hide() {
        panel?.orderOut(nil)
        isVisible = false
    }

    // MARK: Data

    /// Called on every stats and system tick. Cheap when nothing changed.
    func apply(_ next: FloatingStatsSnapshot) {
        guard next != snapshot else { return }
        snapshot = next
        if isVisible {
            repaint(force: false)
        }
    }

    private func repaint(force: Bool) {
        guard let host, let panel else { return }
        host.rootView = AnyView(FloatingStatsPanelView(snapshot: snapshot).omlxThemed())
        let fitting = host.fittingSize
        guard fitting.width > 0, fitting.height > 0 else { return }
        if host.frame.size != fitting {
            host.frame.size = fitting
            var frame = panel.frame
            let topY = frame.maxY
            frame.size = NSSize(width: fitting.width, height: fitting.height)
            frame.origin.y = topY - frame.height   // keep the top edge put while it grows
            panel.setFrame(frame, display: true)
        }
    }

    private func makePanel() -> NSPanel {
        let window = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: Self.panelWidth, height: 420),
            styleMask: [.titled, .closable, .utilityWindow, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = String(
            localized: "floating_panel.title",
            defaultValue: "oMLX Stats",
            comment: "Title of the pinned floating stats panel"
        )
        window.titleVisibility = .visible
        window.isFloatingPanel = true
        window.level = .floating
        // The panel must survive the app being an accessory (no Dock icon, no
        // active app) and must never pull focus: .nonactivatingPanel above keeps
        // typing in the frontmost app, and these collection bits keep it on screen
        // across Spaces and over full-screen apps.
        window.hidesOnDeactivate = false
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        window.isMovableByWindowBackground = true
        window.hasShadow = true
        window.backgroundColor = .windowBackgroundColor
        window.delegate = self
        window.setFrameAutosaveName(Self.autosaveName)

        let hosting = NSHostingView(rootView: AnyView(FloatingStatsPanelView(snapshot: snapshot).omlxThemed()))
        hosting.frame.size = NSSize(width: Self.panelWidth, height: 420)
        window.contentView = hosting
        self.host = hosting

        if !Self.hasSavedFrame {
            // First run: top-right, below the menu bar, out of the way of a
            // centrally-placed editor.
            if let screen = NSScreen.main {
                let visible = screen.visibleFrame
                let size = hosting.fittingSize.width > 0
                    ? hosting.fittingSize
                    : NSSize(width: Self.panelWidth, height: 420)
                window.setFrameTopLeftPoint(NSPoint(
                    x: visible.maxX - size.width - 18,
                    y: visible.maxY - 34
                ))
            }
        }
        return window
    }

    private static var hasSavedFrame: Bool {
        UserDefaults.standard.object(forKey: "NSWindow Frame \(Self.autosaveName)") != nil
    }

    // MARK: NSWindowDelegate

    /// The close button hides the panel and tells the owner, which un-ticks the
    /// menu item and the Appearance toggle. Returning false keeps AppKit from
    /// releasing a window we intend to reuse (and `isReleasedWhenClosed` is off
    /// for the same reason).
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        panel?.orderOut(nil)
        isVisible = false
        NotificationCenter.default.post(name: Self.didCloseNotification, object: self)
        return false
    }
}

// MARK: - View

struct FloatingStatsPanelView: View {
    let snapshot: FloatingStatsSnapshot

    @Environment(\.omlxTheme) private var theme

    private static let panelWidth: CGFloat = 300
    private var blue: Color { theme.blueDot }
    private var green: Color { theme.greenDot }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
            if let title = snapshot.liveActivityTitle {
                liveActivity(title: title)
            }
            ForEach(Array(snapshot.rows.enumerated()), id: \.element.kind) { index, row in
                if index > 0 {
                    Rectangle()
                        .fill(theme.rowSep)
                        .frame(height: 1)
                        .padding(.vertical, 2)
                }
                metricSection(row)
            }
            memorySection
            hostSection
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(width: Self.panelWidth)
    }

    // MARK: Sections

    private var header: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(snapshot.serverRunning ? green : theme.textTertiary)
                .frame(width: 7, height: 7)
            Text("oMLX")
                .font(.omlxText(DesignTokens.FontSize.callout, weight: .bold))
                .foregroundStyle(theme.text)
            if let version = snapshot.serverVersion, !version.isEmpty {
                Text(version)
                    .font(.omlxMono(10))
                    .foregroundStyle(theme.textTertiary)
            }
            Spacer()
            if snapshot.serverRunning {
                Text(requestSummary)
                    .font(.omlxMono(10))
                    .foregroundStyle(theme.textSecondary)
            } else {
                Text(String(
                    localized: "floating_panel.server_off",
                    defaultValue: "server off",
                    comment: "Floating panel header when the server is not running"
                ))
                .font(.omlxMono(10))
                .foregroundStyle(theme.textTertiary)
            }
        }
    }

    private var requestSummary: String {
        let active = snapshot.activeRequests ?? 0
        let waiting = snapshot.waitingRequests ?? 0
        var parts = [String(
            format: String(
                localized: "floating_panel.active_count",
                defaultValue: "%d active",
                comment: "Floating panel header count of active requests"
            ), active
        )]
        if waiting > 0 {
            parts.append(String(
                format: String(
                    localized: "floating_panel.waiting_count",
                    defaultValue: "%d waiting",
                    comment: "Floating panel header count of queued requests"
                ), waiting
            ))
        }
        if let loaded = snapshot.modelsLoaded {
            parts.append("\(loaded) loaded")
        }
        return parts.joined(separator: " · ")
    }

    private func liveActivity(title: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.omlxMono(DesignTokens.FontSize.callout, weight: .semibold))
                .foregroundStyle(theme.text)
            if let detail = snapshot.liveActivityDetail, !detail.isEmpty {
                Text(detail)
                    .font(.omlxText(10.5))
                    .foregroundStyle(theme.textSecondary)
                    .lineLimit(2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func metricSection(_ row: FloatingMetricRow) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(row.kind.displayName.uppercased())
                .font(.omlxText(DesignTokens.FontSize.caption, weight: .bold))
                .kerning(1)
                .foregroundStyle(theme.accent)
            valueRow(label: "PP", value: MetricPopoverView.popoverTps(row.rates?.promptTps), tint: blue)
            MetricSparkline(values: row.series.promptTps, color: blue, height: 20)
            valueRow(label: "TG", value: MetricPopoverView.popoverTps(row.rates?.generationTps), tint: green)
            MetricSparkline(values: row.series.generationTps, color: green, height: 20)
        }
    }

    private var memorySection: some View {
        VStack(alignment: .leading, spacing: 4) {
            sectionTitle(String(
                localized: "floating_panel.memory",
                defaultValue: "Memory",
                comment: "Floating panel section header for memory headroom"
            ))
            if let used = snapshot.modelMemoryUsedBytes {
                barRow(
                    label: String(
                        localized: "floating_panel.model_memory",
                        defaultValue: "Model resident",
                        comment: "Row for the server's resident model footprint vs the guard ceiling"
                    ),
                    value: memoryValueText(used: used, ceiling: snapshot.modelMemoryCeilingBytes),
                    fraction: memoryFraction(used: used, ceiling: snapshot.modelMemoryCeilingBytes),
                    color: memoryColor(used: used, ceiling: snapshot.modelMemoryCeilingBytes)
                )
            }
            if snapshot.memoryTotalBytes > 0 {
                barRow(
                    label: "RAM",
                    value: "\(SystemMetricsPoller.formatBytesAsGiB(snapshot.memoryUsedBytes)) / \(StatsFormat.wholeGiB(snapshot.memoryTotalBytes)) GB",
                    fraction: Double(snapshot.memoryUsedBytes) / Double(snapshot.memoryTotalBytes),
                    color: Color(nsColor: .systemPurple)
                )
                barRow(
                    label: String(
                        localized: "floating_panel.wired",
                        defaultValue: "Wired",
                        comment: "Row for wired (mostly GPU-backed) memory"
                    ),
                    value: "\(SystemMetricsPoller.formatBytesAsGiB(snapshot.memoryWiredBytes)) GB",
                    fraction: Double(snapshot.memoryWiredBytes) / Double(snapshot.memoryTotalBytes),
                    color: Color(nsColor: .systemBlue)
                )
            }
            if let gpuBytes = snapshot.gpuMemoryInUseBytes {
                statRow(
                    label: "GPU memory",
                    value: SystemStatsSampler.formatBytes(gpuBytes)
                )
            }
        }
    }

    private var hostSection: some View {
        VStack(alignment: .leading, spacing: 3) {
            sectionTitle(String(
                localized: "floating_panel.host",
                defaultValue: "Host",
                comment: "Floating panel section header for host metrics"
            ))
            if let gpu = snapshot.gpuUsage {
                barRow(
                    label: "GPU",
                    value: StatsFormat.percent(gpu),
                    fraction: gpu,
                    color: Color(nsColor: .systemGreen)
                )
            }
            statRow(
                label: String(
                    localized: "floating_panel.thermal",
                    defaultValue: "Thermal",
                    comment: "Floating panel row label for thermal state"
                ),
                value: SystemMetricsPoller.label(
                    for: SystemMetricsPoller.severity(for: snapshot.thermalState)
                )
            )
            statRow(
                label: String(
                    localized: "floating_panel.server_uptime",
                    defaultValue: "Server up",
                    comment: "Floating panel row label for how long the server process has been up"
                ),
                value: snapshot.serverUptimeSeconds.map { SystemStatsSampler.formatUptime($0) } ?? "–"
            )
            if !snapshot.loadAverages.isEmpty {
                statRow(
                    label: String(
                        localized: "floating_panel.load",
                        defaultValue: "Load",
                        comment: "Floating panel row label for load averages"
                    ),
                    value: SystemStatsSampler.formatLoadAverages(snapshot.loadAverages)
                )
            }
        }
    }

    // MARK: Rows

    private func sectionTitle(_ title: String) -> some View {
        Text(title.uppercased())
            .font(.omlxText(DesignTokens.FontSize.caption, weight: .bold))
            .kerning(1)
            .foregroundStyle(theme.accent)
            .padding(.top, 2)
    }

    private func valueRow(label: String, value: String, tint: Color) -> some View {
        HStack(spacing: 6) {
            Circle().fill(tint).frame(width: 6, height: 6)
            Text(label)
                .font(.omlxText(DesignTokens.FontSize.callout, weight: .medium))
                .foregroundStyle(theme.textSecondary)
            Spacer()
            Text(value)
                .font(.omlxMono(DesignTokens.FontSize.callout, weight: .medium))
                .foregroundStyle(theme.text)
        }
    }

    private func statRow(label: String, value: String) -> some View {
        HStack {
            Text(label)
                .font(.omlxText(DesignTokens.FontSize.callout))
                .foregroundStyle(theme.textSecondary)
            Spacer()
            Text(value)
                .font(.omlxMono(DesignTokens.FontSize.callout))
                .foregroundStyle(theme.text)
        }
    }

    private func barRow(label: String, value: String, fraction: Double, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(label)
                    .font(.omlxText(DesignTokens.FontSize.callout, weight: .medium))
                    .foregroundStyle(theme.text)
                Spacer()
                Text(value)
                    .font(.omlxMono(DesignTokens.FontSize.callout))
                    .foregroundStyle(theme.text)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(theme.textTertiary.opacity(0.18))
                    Capsule()
                        .fill(color)
                        .frame(width: max(4, geo.size.width * min(1, max(0, fraction))))
                }
            }
            .frame(height: 5)
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: Memory math

    private func memoryValueText(used: UInt64, ceiling: UInt64?) -> String {
        let usedText = SystemMetricsPoller.formatBytesAsGiB(used)
        guard let ceiling else { return "\(usedText) GB" }
        return "\(usedText) / \(StatsFormat.wholeGiB(ceiling)) GB"
    }

    private func memoryFraction(used: UInt64, ceiling: UInt64?) -> Double {
        guard let ceiling, ceiling > 0 else { return 0 }
        return min(1, Double(used) / Double(ceiling))
    }

    /// Amber/red against the ceiling is the point of the row: a bar that only
    /// ever looks fine is not a headroom gauge.
    private func memoryColor(used: UInt64, ceiling: UInt64?) -> Color {
        guard let ceiling, ceiling > 0 else { return Color(nsColor: .systemBlue) }
        let fraction = Double(used) / Double(ceiling)
        if fraction >= 0.97 { return Color(nsColor: .systemRed) }
        if fraction >= 0.90 { return Color(nsColor: .systemOrange) }
        return Color(nsColor: .systemBlue)
    }
}
