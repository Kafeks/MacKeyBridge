import Cocoa
import SwiftUI
import SystemConfiguration
import UniformTypeIdentifiers

// MARK: - Window model
//
// The SwiftUI window reads everything from `AppModel`. The model mirrors the engine (Link, Forwarder, ClipboardSync)
// and writes settings back to `prefs` + the engine. It only uses APIs available on macOS 12.

struct LogLine: Identifiable, Equatable {
    let id: Int
    let time: Date
    let text: String
}

final class AppModel: ObservableObject {
    // Connection
    @Published var host = prefs.host
    @Published var port = String(prefs.port)
    @Published var secret = prefs.secret
    @Published var inputError: String?
    @Published private(set) var link: LinkState = .idle
    @Published private(set) var linkWanted = false
    @Published private(set) var peerProtocol: UInt8 = 0
    @Published var autoConnect = prefs.autoConnect {
        didSet { prefs.autoConnect = autoConnect }
    }

    // Forwarding + hotkey
    @Published private(set) var forwarding = false
    @Published private(set) var ready = false
    @Published private(set) var hotkey = prefs.hotkey
    @Published var recordingHotkey = false

    // Keyboard shortcuts
    @Published var shortcutMapping = prefs.shortcutMapping {
        didSet { prefs.shortcutMapping = shortcutMapping; applyOptions() }
    }
    @Published var cmdToCtrl = prefs.cmdToCtrl {
        didSet { prefs.cmdToCtrl = cmdToCtrl; applyOptions() }
    }
    @Published var cmdShiftZToCtrlY = prefs.cmdShiftZToCtrlY {
        didSet { prefs.cmdShiftZToCtrlY = cmdShiftZToCtrlY; applyOptions() }
    }
    @Published var cmdTabToAltTab = prefs.cmdTabToAltTab {
        didSet { prefs.cmdTabToAltTab = cmdTabToAltTab; applyOptions() }
    }

    // Appearance
    @Published var theme = ThemePreset(rawValue: prefs.themePreset) ?? .midnight {
        didSet { prefs.themePreset = theme.rawValue }
    }
    @Published var appearance = AppearanceMode(rawValue: prefs.appearanceMode) ?? .system {
        didSet { prefs.appearanceMode = appearance.rawValue; gApp?.applyAppearance() }
    }
    @Published var liquidGlassEnabled = prefs.liquidGlassEnabled {
        didSet { prefs.liquidGlassEnabled = liquidGlassEnabled }
    }
    @Published var useCustomAccent = prefs.useCustomAccent {
        didSet { prefs.useCustomAccent = useCustomAccent }
    }
    @Published var customAccent = prefs.customAccent {
        didSet { prefs.customAccent = customAccent }
    }
    @Published var systemAppearanceTick = 0
    @Published var selectedTab = min(max(prefs.selectedTab, 0), MainTab.allCases.count - 1) {
        didSet { prefs.selectedTab = selectedTab }
    }

    // Network diagnostics
    @Published var diagnosticsEnabled = prefs.diagnosticsEnabled {
        didSet { prefs.diagnosticsEnabled = diagnosticsEnabled; applyOptions() }
    }
    @Published var heartbeatInterval = prefs.heartbeatInterval {
        didSet { prefs.heartbeatInterval = heartbeatInterval; applyOptions() }
    }
    @Published var highLatencyThreshold = prefs.highLatencyThreshold {
        didSet { prefs.highLatencyThreshold = highLatencyThreshold; applyOptions() }
    }
    @Published var packetLossWarning = prefs.packetLossWarning {
        didSet { prefs.packetLossWarning = packetLossWarning; applyOptions() }
    }
    @Published var diagnosticLogging = prefs.diagnosticLogging {
        didSet { prefs.diagnosticLogging = diagnosticLogging; applyOptions() }
    }
    @Published var graphHistoryDuration = prefs.graphHistoryDuration {
        didSet { prefs.graphHistoryDuration = graphHistoryDuration; applyOptions() }
    }
    @Published private(set) var netSnapshot = gNetDiag.snapshot()

    var resolvedAppearance: ThemeAppearance {
        switch appearance {
        case .light: return .light
        case .dark: return .dark
        case .system:
            return NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .dark : .light
        }
    }

    /// The colours of the selected theme, with the custom accent if there is one.
    var palette: ThemePalette {
        let p = theme.palette(for: resolvedAppearance)
        return useCustomAccent ? p.with(accent: Color(hex: customAccent)) : p
    }

    // Trackpad
    @Published var forwardMouse = prefs.forwardMouse {
        didSet { prefs.forwardMouse = forwardMouse; applyOptions() }
    }
    @Published var pointerSpeed = prefs.pointerSpeed {
        didSet { prefs.pointerSpeed = pointerSpeed; applyOptions() }
    }
    @Published var scrollSpeed = prefs.scrollSpeed {
        didSet { prefs.scrollSpeed = scrollSpeed; applyOptions() }
    }
    @Published var invertV = prefs.invertV {
        didSet { prefs.invertV = invertV; applyOptions() }
    }
    @Published var invertH = prefs.invertH {
        didSet { prefs.invertH = invertH; applyOptions() }
    }
    @Published var swipeNav = prefs.swipeNav {
        didSet { prefs.swipeNav = swipeNav; applyOptions() }
    }
    @Published var swipeThreshold = prefs.swipeThreshold {
        didSet { prefs.swipeThreshold = swipeThreshold; applyOptions() }
    }
    @Published var swipeKeys = min(max(prefs.swipeKeys, 0), 2) {
        didSet { prefs.swipeKeys = swipeKeys; applyOptions() }
    }
    @Published var swipeReverse = prefs.swipeReverse {
        didSet { prefs.swipeReverse = swipeReverse; applyOptions() }
    }

    // Clipboard
    @Published var clipboardSync = prefs.clipboardSync {
        didSet { prefs.clipboardSync = clipboardSync; applyOptions(); gApp?.refreshUI() }
    }
    @Published var clipboardImages = prefs.clipboardImages {
        didSet { prefs.clipboardImages = clipboardImages; applyOptions() }
    }
    @Published private(set) var remoteClipboard: Bool?
    @Published private(set) var lastTransfer: ClipTransfer?

    // Display streaming (viewer side)
    @Published var displayEnabled = prefs.displayEnabled {
        didSet { prefs.displayEnabled = displayEnabled; if displayEnabled { gApp?.requestDisplayStart() } else { gApp?.stopDisplay() } }
    }
    @Published var displayFullscreen = prefs.displayFullscreen {
        didSet { prefs.displayFullscreen = displayFullscreen }
    }
    @Published var displayQuality = prefs.displayQuality {
        didSet { prefs.displayQuality = displayQuality; gApp?.requestDisplayStart() }
    }
    @Published var displayFps = prefs.displayFps {
        didSet { prefs.displayFps = displayFps; gApp?.requestDisplayStart() }
    }
    @Published var displayWidth = prefs.displayWidth {
        didSet { prefs.displayWidth = displayWidth; gApp?.requestDisplayStart() }
    }
    @Published var displayHeight = prefs.displayHeight {
        didSet { prefs.displayHeight = displayHeight; gApp?.requestDisplayStart() }
    }
    @Published private(set) var displayStatus = DisplayStatus(state: .off, width: 0, height: 0, fps: 0)
    @Published private(set) var displayStats = DisplayStats()
    @Published private(set) var displayViewerStats = DisplayViewerStats()

    // Permissions
    @Published private(set) var axGranted = false
    @Published private(set) var imGranted = false

    // Activity lights
    @Published private(set) var keyActive = false
    @Published private(set) var pointerActive = false
    @Published private(set) var clipActive = false

    // Log
    @Published private(set) var log: [LogLine] = []
    private var nextLogID = 0
    private var activityTimer: Timer?

    // MARK: engine <-> model

    func reloadConnectionFields() {
        host = prefs.host
        port = String(prefs.port)
        secret = prefs.secret
    }

    func applyOptions() {
        guard gLink != nil, gFwd != nil, gClip != nil else { return }
        gFwd.mouse = MouseOptions(enabled: forwardMouse, pointerSpeed: pointerSpeed, scrollSpeed: scrollSpeed,
                                  invertV: invertV, invertH: invertH)
        gFwd.nav = NavOptions(enabled: swipeNav, threshold: swipeThreshold, output: swipeKeys, reverse: swipeReverse)
        let keys = ShortcutMappingOptions(enabled: shortcutMapping, commandToControl: cmdToCtrl,
                                          cmdShiftZToCtrlY: cmdShiftZToCtrlY, cmdTabToAltTab: cmdTabToAltTab)
        if gFwd.shortcuts != keys {
            gFwd.shortcuts = keys
            gFwd.releaseMappedKeys()
        }
        gFwd.updateMouseCapture()
        gClip.enabled = clipboardSync
        gClip.includeImages = clipboardImages
        gNetDiag.updateConfig(diagnosticsConfig)
    }

    private var diagnosticsConfig: DiagnosticsConfig {
        var c = DiagnosticsConfig()
        c.enabled = diagnosticsEnabled
        c.heartbeatInterval = heartbeatInterval
        c.highLatencyMs = highLatencyThreshold
        c.lossWarningPct = packetLossWarning
        c.loggingEnabled = diagnosticLogging
        c.graphDuration = graphHistoryDuration
        return c
    }

    private func update<T: Equatable>(_ kp: ReferenceWritableKeyPath<AppModel, T>, _ v: T) {
        if self[keyPath: kp] != v { self[keyPath: kp] = v }
    }

    /// Main thread: copy the engine state into the published properties (only what changed, to keep SwiftUI calm).
    func refresh() {
        update(\.link, gLink.currentState)
        update(\.linkWanted, gLink.isWanted)
        update(\.peerProtocol, gLink.peerProtocol)
        update(\.forwarding, gFwd.forwarding)
        update(\.ready, gFwd.ready)
        update(\.hotkey, gFwd.hotkey)
        update(\.remoteClipboard, gClip.peerSupportsClipboard ? gClip.remoteEnabled : nil)
        update(\.netSnapshot, gNetDiag.snapshot())
        update(\.axGranted, AXIsProcessTrusted())
        update(\.imGranted, CGPreflightListenEventAccess())
        if link == .connected || link == .connecting { update(\.inputError, nil) }
    }

    func startActivityTimer() {
        guard activityTimer == nil else { return }
        let t = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in self?.tickActivity() }
        RunLoop.main.add(t, forMode: .common)
        activityTimer = t
    }

    func updateDisplay(status: DisplayStatus) {
        displayStatus = status
    }
    func updateDisplay(stats: DisplayStats) {
        displayStats = stats
    }
    func updateDisplay(viewer: DisplayViewerStats) {
        displayViewerStats = viewer
    }

    private func tickActivity() {
        let now = ProcessInfo.processInfo.systemUptime
        let fwd = gFwd.forwarding
        update(\.keyActive, fwd && now - gFwd.lastKeyActivity < 0.25)
        update(\.pointerActive, fwd && now - gFwd.lastPointerActivity < 0.25)
        update(\.clipActive, now - gClip.lastActivity < 1.2)
    }

    func appendLog(_ text: String) {
        nextLogID += 1
        log.append(LogLine(id: nextLogID, time: Date(), text: text))
        if log.count > 400 { log.removeFirst(log.count - 400) }
    }

    func clearLog() { log.removeAll() }

    func clearDiagnosticLog() {
        gNetDiag.clearLog()
        netSnapshot = gNetDiag.snapshot()
    }

    func exportDiagnostics() {
        let text = gNetDiag.exportText()
        let panel = NSSavePanel()
        panel.title = "Export Network Diagnostics"
        panel.nameFieldStringValue = "MacKeyBridge-Diagnostics.txt"
        panel.allowedContentTypes = [UTType.plainText]
        panel.canCreateDirectories = true
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            try? text.write(to: url, atomically: true, encoding: .utf8)
        }
    }

    func copyLog() {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        let text = log.map { f.string(from: $0.time) + "  " + $0.text }.joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    func clipboardTransferred(_ t: ClipTransfer) {
        lastTransfer = t
    }

    // MARK: actions

    func toggleConnection() {
        if gLink.isWanted {
            gLink.disconnect()
            gFwd.stop(reason: "disconnect")
            refresh()
        } else {
            connect()
        }
    }

    func connect() {
        let h = host.trimmingCharacters(in: .whitespaces)
        let s = secret.trimmingCharacters(in: .whitespaces)
        let p = port.trimmingCharacters(in: .whitespaces)
        guard !h.isEmpty else { inputError = "Enter the IP address of the Windows PC"; return }
        guard let portNumber = UInt16(p), portNumber > 0 else { inputError = "The port must be a number from 1 to 65535"; return }
        guard !s.isEmpty else { inputError = "Enter the secret from the Windows app"; return }
        inputError = nil
        host = h
        secret = s
        port = String(portNumber)
        prefs.host = h
        prefs.port = Int(portNumber)
        prefs.secret = s
        gLink.connect(host: h, port: portNumber, secret: Data(s.utf8))
        refresh()
    }

    func toggleForwarding() { gFwd.toggle() }
    func changeHotkey() { gApp.changeHotkey() }
    func resetHotkey() { gApp.resetHotkey() }
    func openAccessibility() { gApp.openPane("Privacy_Accessibility") }
    func openInputMonitoring() { gApp.openPane("Privacy_ListenEvent") }
    func openLocalNetwork() { gApp.openPane("Privacy_LocalNetwork") }

    // MARK: derived state for the views

    var connected: Bool { link == .connected }
    var canForward: Bool { forwarding || (connected && ready) }

    var statusText: String {
        switch link {
        case .idle: return inputError ?? "Not connected"
        case .connecting: return "Connecting to \(host)…"
        case .connected: return forwarding ? "Forwarding to Windows" : "Connected to \(host)"
        case .failed(let msg): return msg
        }
    }

    var statusColor: Color {
        if forwarding { return palette.accent }
        switch link {
        case .idle: return inputError == nil ? .secondary : .red
        case .connecting: return .orange
        case .connected: return .green
        case .failed: return .red
        }
    }

    var forwardHint: String {
        let hk = hotkey.display
        if forwarding {
            return "The keyboard\(forwardMouse ? " and trackpad" : "") control Windows. Press \(hk) to take them back."
        }
        if !connected { return "Connect to the Windows PC to start forwarding." }
        if !ready { return "Grant Accessibility and Input Monitoring below - forwarding unlocks automatically." }
        return "Or press \(hk) from any app."
    }

    enum ClipStatus { case off, notConnected, outdated, waiting, remoteOff, ready }

    var clipStatus: ClipStatus {
        if !clipboardSync { return .off }
        if !connected { return .notConnected }
        if peerProtocol < 3 { return .outdated }
        guard let r = remoteClipboard else { return .waiting }
        return r ? .ready : .remoteOff
    }
}

// MARK: - Appearance

enum ThemeAppearance {
    case light, dark
}

enum AppearanceMode: Int, CaseIterable, Identifiable, Hashable {
    case system = 0, light = 1, dark = 2
    var id: Int { rawValue }
    var title: String {
        switch self {
        case .system: return "System"
        case .light: return "Light"
        case .dark: return "Dark"
        }
    }
    var symbol: String {
        switch self {
        case .system: return "circle.lefthalf.filled"
        case .light: return "sun.max"
        case .dark: return "moon"
        }
    }
}

struct ThemePalette {
    let background: Color
    let glow: Color
    let glowSecondary: Color
    let panel: Color
    let panelBorder: Color
    let inset: Color
    let text: Color
    let secondaryText: Color
    let defaultAccent: Color
    let material: NSVisualEffectView.Material
    /// How much of `background` is laid over the Liquid Glass blur, so that the theme colour stays visible.
    let veil: Double
    /// The colour the views use: the theme's own accent, or the custom one. `Color.accentColor` is not an option:
    /// macOS replaces it with the accent from System Settings unless that is set to "Multicolour".
    var accent: Color

    /// Text and symbols on a surface filled with `accent`.
    var onAccent: Color { readableText(on: accent) }

    func with(accent: Color) -> ThemePalette {
        var p = self
        p.accent = accent
        return p
    }

    /// Colour pairs below the WCAG AA contrast of 4.5:1 (covered by --selftest).
    func unreadablePairs() -> [String] {
        let panel = self.panel.flattened(on: background)
        let pairs = [("text", text, panel),
                     ("secondary text", secondaryText.flattened(on: panel), panel),
                     ("tab", secondaryText.flattened(on: background), background),
                     ("selected tab", accent, accent.opacity(0.16).flattened(on: background)),
                     ("accent", accent, panel),
                     ("button", onAccent, accent)]
        return pairs.filter { contrastRatio($0.1, $0.2) < 4.5 }
            .map { "\($0.0) " + String(format: "%.2f", contrastRatio($0.1, $0.2)) }
    }
}

/// WCAG contrast ratio of two opaque colours, 1 (equal) to 21 (black on white).
func contrastRatio(_ a: Color, _ b: Color) -> Double {
    func luminance(_ c: Color) -> Double {
        guard let n = NSColor(c).usingColorSpace(.sRGB) else { return 0 }
        func linear(_ v: CGFloat) -> Double {
            let v = Double(v)
            return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(n.redComponent) + 0.7152 * linear(n.greenComponent) + 0.0722 * linear(n.blueComponent)
    }
    let x = luminance(a), y = luminance(b)
    return (max(x, y) + 0.05) / (min(x, y) + 0.05)
}

/// White where it is readable (4:1 keeps it on the standard macOS blue), otherwise near-black.
func readableText(on fill: Color) -> Color {
    return contrastRatio(.white, fill) >= 4 ? .white : Color(hex: "#0B0E14")
}

private func makePalette(background: Color, glow: Color, glowSecondary: Color, panel: Color,
                         panelBorder: Color, inset: Color, text: Color, secondaryText: Color,
                         defaultAccent: Color, material: NSVisualEffectView.Material, veil: Double) -> ThemePalette {
    return ThemePalette(background: background, glow: glow, glowSecondary: glowSecondary,
                        panel: panel, panelBorder: panelBorder, inset: inset, text: text,
                        secondaryText: secondaryText, defaultAccent: defaultAccent,
                        material: material, veil: veil, accent: defaultAccent)
}

private func darkPalette(_ background: String, _ glow: String, _ glowSecondary: String,
                         _ accent: String, secondaryAlpha: Double = 0.64) -> ThemePalette {
    return makePalette(background: Color(hex: background), glow: Color(hex: glow),
                       glowSecondary: Color(hex: glowSecondary), panel: .white.opacity(0.07),
                       panelBorder: .white.opacity(0.11), inset: .white.opacity(0.05),
                       text: .white, secondaryText: .white.opacity(secondaryAlpha),
                       defaultAccent: Color(hex: accent), material: .hudWindow, veil: 0.80)
}

private func lightPalette(_ background: String, _ glow: String, _ glowSecondary: String,
                          _ text: String, _ secondary: String, _ accent: String) -> ThemePalette {
    return makePalette(background: Color(hex: background), glow: Color(hex: glow),
                       glowSecondary: Color(hex: glowSecondary), panel: .white.opacity(0.86),
                       panelBorder: .black.opacity(0.07), inset: .black.opacity(0.045),
                       text: Color(hex: text), secondaryText: Color(hex: secondary),
                       defaultAccent: Color(hex: accent), material: .underWindowBackground, veil: 0.60)
}

enum ThemePreset: Int, CaseIterable, Identifiable, Hashable {
    // The numbers are saved in the preferences, so a new theme gets a new number. The order here is the order on screen.
    case midnight = 0
    case obsidian = 1
    case aurora = 2
    case ocean = 3
    case emerald = 4
    case sunset = 5
    case sakura = 8
    case amber = 9
    case mocha = 10
    case nordic = 11
    case snow = 6
    case classicMacOS = 7

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .midnight: return "Midnight"
        case .obsidian: return "Obsidian"
        case .aurora: return "Aurora"
        case .ocean: return "Ocean"
        case .emerald: return "Emerald"
        case .sunset: return "Sunset"
        case .sakura: return "Sakura"
        case .amber: return "Amber"
        case .mocha: return "Mocha"
        case .nordic: return "Nordic"
        case .snow: return "Snow"
        case .classicMacOS: return "Classic macOS"
        }
    }

    var subtitle: String {
        switch self {
        case .midnight: return "Graphite · blue"
        case .obsidian: return "Charcoal · silver"
        case .aurora: return "Violet · cyan"
        case .ocean: return "Navy · turquoise"
        case .emerald: return "Forest · mint"
        case .sunset: return "Coral · amber"
        case .sakura: return "Plum · pink"
        case .amber: return "Black · gold"
        case .mocha: return "Espresso · caramel"
        case .nordic: return "Slate · frost"
        case .snow: return "White · soft gray"
        case .classicMacOS: return "Native system"
        }
    }

    var symbol: String {
        switch self {
        case .midnight: return "moon.stars.fill"
        case .obsidian: return "diamond.fill"
        case .aurora: return "sparkles"
        case .ocean: return "water.waves"
        case .emerald: return "leaf.fill"
        case .sunset: return "sunrise.fill"
        case .sakura: return "heart.fill"
        case .amber: return "flame.fill"
        case .mocha: return "cup.and.saucer.fill"
        case .nordic: return "wind.snow"
        case .snow: return "snowflake"
        case .classicMacOS: return "applelogo"
        }
    }

    func palette(for appearance: ThemeAppearance) -> ThemePalette {
        switch self {
        case .midnight:
            return appearance == .dark
                ? darkPalette("#070A12", "#173A6B", "#0E2440", "#5E9BFF")
                : lightPalette("#EEF2F8", "#CFDDF3", "#E7EEF9", "#111827", "#5A6474", "#1252D1")
        case .obsidian:
            return appearance == .dark
                ? darkPalette("#111214", "#454A53", "#262A31", "#B8C0CC")
                : lightPalette("#F2F2F4", "#DCDDE1", "#EAEAEE", "#1D1D1F", "#6E6E73", "#585F6A")
        case .aurora:
            return appearance == .dark
                ? darkPalette("#090714", "#5B2E8F", "#12617E", "#A78BFA", secondaryAlpha: 0.68)
                : lightPalette("#F4F1FB", "#DFD2F7", "#D3EDFA", "#241B3A", "#6C6280", "#6E25EB")
        case .ocean:
            return appearance == .dark
                ? darkPalette("#04121F", "#0C5F80", "#0A3A50", "#34C6D9")
                : lightPalette("#EEF8FA", "#C8EBF1", "#DDF3F7", "#0B2A38", "#4E7382", "#0A697B")
        case .emerald:
            return appearance == .dark
                ? darkPalette("#05140F", "#0F6347", "#0A3A2B", "#34D399")
                : lightPalette("#EFF8F3", "#CDEEDD", "#E1F4EA", "#0C2A1E", "#527565", "#056D3F")
        case .sunset:
            return appearance == .dark
                ? darkPalette("#170C14", "#7E3553", "#8A4A18", "#FB7185", secondaryAlpha: 0.68)
                : lightPalette("#FDF3EE", "#FADACB", "#EDDAFA", "#3B1D2B", "#8A6474", "#B6173A")
        case .sakura:
            return appearance == .dark
                ? darkPalette("#170915", "#8A2B6B", "#4A2A7A", "#F472B6", secondaryAlpha: 0.68)
                : lightPalette("#FDF1F7", "#F9CFE4", "#E6DAFA", "#3A1430", "#80566F", "#AD216D")
        case .amber:
            return appearance == .dark
                ? darkPalette("#120D05", "#7A4F0C", "#4A2208", "#F5B83D", secondaryAlpha: 0.66)
                : lightPalette("#FBF6EA", "#F6DFA8", "#F8E3CF", "#2E2208", "#70603A", "#855609")
        case .mocha:
            return appearance == .dark
                ? darkPalette("#1C1512", "#5F4434", "#3A2B33", "#DDB08A", secondaryAlpha: 0.68)
                : lightPalette("#F6F0EA", "#E6D2C0", "#EADFD9", "#2F211A", "#705D51", "#84502D")
        case .nordic:
            return appearance == .dark
                ? darkPalette("#242933", "#4C6A8A", "#46606A", "#88C0D0", secondaryAlpha: 0.72)
                : lightPalette("#ECEFF4", "#CBD9E8", "#D5E6E6", "#2E3440", "#586377", "#375F84")
        case .snow:
            return appearance == .dark
                ? darkPalette("#1C1E22", "#38414F", "#2B323C", "#64B5FF", secondaryAlpha: 0.70)
                : lightPalette("#F7F8FA", "#E6EDF7", "#F0F4FA", "#111827", "#5B6472", "#005EBE")
        case .classicMacOS:
            let dark = appearance == .dark
            return makePalette(
                background: Color(nsColor: .windowBackgroundColor),
                glow: .clear,
                glowSecondary: .clear,
                panel: Color(nsColor: .controlBackgroundColor),
                panelBorder: Color(nsColor: .separatorColor).opacity(0.55),
                inset: Color.primary.opacity(0.045),
                text: Color(nsColor: .labelColor),
                secondaryText: Color(nsColor: .secondaryLabelColor),
                defaultAccent: Color(nsColor: .controlAccentColor),
                material: dark ? .hudWindow : .underWindowBackground,
                veil: 0.70
            )
        }
    }
}

enum MainTab: Int, CaseIterable, Identifiable {
    // The numbers are saved in the preferences, so a new tab gets a new number. The order here is the order on screen.
    case connect = 0, keyboard = 1, trackpad = 2, clipboard = 3, displays = 7, appearance = 4, more = 5, diagnostics = 6
    var id: Int { rawValue }
    var title: String {
        switch self {
        case .connect: return "Connect"
        case .keyboard: return "Keyboard"
        case .trackpad: return "Trackpad"
        case .clipboard: return "Clipboard"
        case .displays: return "Displays"
        case .appearance: return "Look"
        case .more: return "More"
        case .diagnostics: return "Diagnostics"
        }
    }
    var symbol: String {
        switch self {
        case .connect: return "network"
        case .keyboard: return "keyboard"
        case .trackpad: return "hand.point.up.left"
        case .clipboard: return "doc.on.clipboard"
        case .displays: return "display"
        case .appearance: return "paintbrush.fill"
        case .more: return "ellipsis.circle"
        case .diagnostics: return "waveform.path.ecg"
        }
    }
}

private struct ThemePaletteKey: EnvironmentKey {
    static let defaultValue: ThemePalette = ThemePreset.midnight.palette(for: .dark)
}

private struct LiquidGlassEnabledKey: EnvironmentKey {
    static let defaultValue: Bool = true
}

extension EnvironmentValues {
    var themePalette: ThemePalette {
        get { self[ThemePaletteKey.self] }
        set { self[ThemePaletteKey.self] = newValue }
    }

    var liquidGlassEnabled: Bool {
        get { self[LiquidGlassEnabledKey.self] }
        set { self[LiquidGlassEnabledKey.self] = newValue }
    }
}

// MARK: - Hosting

func makeMainContentView(model: AppModel) -> NSView {
    return NSHostingView(rootView: MainView(model: model))
}

// MARK: - Design tokens

enum Theme {
    static let radius: CGFloat = 14
    static let compactRadius: CGFloat = 10
}

struct AdaptiveGlass: ViewModifier {
    let enabled: Bool
    let tint: Color?
    let radius: CGFloat
    let material: Material

    init(enabled: Bool, tint: Color? = nil, radius: CGFloat = Theme.radius, material: Material = .ultraThinMaterial) {
        self.enabled = enabled
        self.tint = tint
        self.radius = radius
        self.material = material
    }

    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled {
            if #available(macOS 26.0, *) {
                content.glassEffect(.regular.tint(tint ?? .clear),
                                    in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            } else {
                content.background(
                    RoundedRectangle(cornerRadius: radius, style: .continuous).fill(material)
                )
            }
        } else {
            content
        }
    }
}

extension View {
    func adaptiveGlass(enabled: Bool, tint: Color? = nil, radius: CGFloat = Theme.radius,
                       material: Material = .ultraThinMaterial) -> some View {
        modifier(AdaptiveGlass(enabled: enabled, tint: tint, radius: radius, material: material))
    }
}

extension Color {
    init(hex: String) {
        let s = hex.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "#", with: "")
        var value: UInt64 = 0
        Scanner(string: s).scanHexInt64(&value)
        let r = Double((value >> 16) & 0xFF) / 255.0
        let g = Double((value >> 8) & 0xFF) / 255.0
        let b = Double(value & 0xFF) / 255.0
        self.init(.sRGB, red: r, green: g, blue: b, opacity: 1)
    }
}

extension Color {
    /// The opaque colour that a translucent one gives on top of `base`.
    func flattened(on base: Color) -> Color {
        guard let t = NSColor(self).usingColorSpace(.sRGB), let b = NSColor(base).usingColorSpace(.sRGB) else { return self }
        let a = t.alphaComponent
        func mix(_ x: CGFloat, _ y: CGFloat) -> Double { Double(x * a + y * (1 - a)) }
        return Color(.sRGB, red: mix(t.redComponent, b.redComponent), green: mix(t.greenComponent, b.greenComponent),
                     blue: mix(t.blueComponent, b.blueComponent), opacity: 1)
    }
}

extension NSColor {
    func hexString() -> String {
        guard let c = usingColorSpace(.deviceRGB) else { return "#5E9BFF" }
        return String(format: "#%02X%02X%02X", Int(c.redComponent * 255), Int(c.greenComponent * 255), Int(c.blueComponent * 255))
    }
}

struct GlassMaterial: NSViewRepresentable {
    let material: NSVisualEffectView.Material
    let radius: CGFloat
    let behindWindow: Bool

    init(material: NSVisualEffectView.Material, radius: CGFloat = 0, behindWindow: Bool = false) {
        self.material = material
        self.radius = radius
        self.behindWindow = behindWindow
    }

    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = material
        v.blendingMode = behindWindow ? .behindWindow : .withinWindow
        v.state = .active
        v.wantsLayer = true
        v.layer?.cornerRadius = radius
        v.layer?.masksToBounds = true
        return v
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = behindWindow ? .behindWindow : .withinWindow
        nsView.layer?.cornerRadius = radius
    }
}

struct PanelBackground: View {
    @Environment(\.themePalette) private var palette
    @Environment(\.liquidGlassEnabled) private var glassEnabled
    var radius: CGFloat = Theme.radius

    var body: some View {
        ZStack {
            if glassEnabled {
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(Color.clear)
                    .adaptiveGlass(enabled: true, tint: palette.background.opacity(0.55),
                                   radius: radius, material: .ultraThinMaterial)
                // The glass itself turns grey: without this the text on it loses contrast.
                RoundedRectangle(cornerRadius: radius, style: .continuous).fill(palette.background.opacity(0.62))
            }
            RoundedRectangle(cornerRadius: radius, style: .continuous).fill(palette.panel)
            if glassEnabled {
                LinearGradient(colors: [Color.white.opacity(0.10), Color.white.opacity(0.01)],
                               startPoint: .top, endPoint: .bottom)
                    .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
            }
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .strokeBorder(palette.panelBorder, lineWidth: 1)
        }
        .shadow(color: .black.opacity(glassEnabled ? 0.16 : 0.06),
                radius: glassEnabled ? 11 : 4, x: 0, y: glassEnabled ? 4 : 2)
    }
}

/// Two soft lights in opposite corners: they give each theme its second colour.
struct ThemeGlow: View {
    let palette: ThemePalette
    let strength: Double
    let radius: CGFloat

    var body: some View {
        ZStack {
            RadialGradient(colors: [palette.glow.opacity(strength), palette.glow.opacity(0)],
                           center: .topTrailing, startRadius: 0, endRadius: radius)
            RadialGradient(colors: [palette.glowSecondary.opacity(strength), palette.glowSecondary.opacity(0)],
                           center: .bottomLeading, startRadius: 0, endRadius: radius)
        }
    }
}

struct AppBackground: View {
    @Environment(\.themePalette) private var palette
    @Environment(\.liquidGlassEnabled) private var glassEnabled

    var body: some View {
        ZStack {
            if glassEnabled {
                GlassMaterial(material: palette.material, radius: 0, behindWindow: true)
                palette.background.opacity(palette.veil)
            } else {
                palette.background
            }
            ThemeGlow(palette: palette, strength: 0.62, radius: 620)
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }
}

extension LinkState {
    var symbol: String {
        switch self {
        case .idle: return "minus"
        case .connecting: return "ellipsis"
        case .connected: return "checkmark"
        case .failed: return "exclamationmark"
        }
    }
}

// MARK: - Root

struct MainView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            HeroBar(model: model)
                .padding(.horizontal, 16)
                .padding(.top, 14)

            TabStrip(selection: $model.selectedTab)
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 8)

            Group {
                switch MainTab(rawValue: model.selectedTab) ?? .connect {
                case .connect:
                    ScrollView { ConnectionCard(model: model).padding(16) }
                case .keyboard:
                    ScrollView {
                        VStack(spacing: 12) {
                            KeyboardCard(model: model)
                            ShortcutsCard(model: model)
                        }
                        .padding(16)
                    }
                case .trackpad:
                    ScrollView { TrackpadCard(model: model).padding(16) }
                case .clipboard:
                    ScrollView { ClipboardCard(model: model).padding(16) }
                case .displays:
                    ScrollView { DisplaysCard(model: model).padding(16) }
                case .appearance:
                    ScrollView { AppearanceCard(model: model).padding(16) }
                case .more:
                    ScrollView {
                        VStack(spacing: 12) {
                            PermissionsCard(model: model)
                            LogCard(model: model)
                        }
                        .padding(16)
                    }
                case .diagnostics:
                    ScrollView {
                        VStack(spacing: 12) {
                            NetworkOverviewCard(model: model)
                            NetworkPerformanceCard(model: model)
                            NetworkDetailsCard(model: model)
                            DiagnosticLogCard(model: model)
                            DiagnosticsSettingsCard(model: model)
                        }
                        .padding(16)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(AppBackground())
        .environment(\.themePalette, model.palette)
        .environment(\.liquidGlassEnabled, model.liquidGlassEnabled)
        .tint(model.palette.accent)
        .foregroundColor(model.palette.text)
        .preferredColorScheme(model.appearance == .light ? .light : model.appearance == .dark ? .dark : nil)
        .animation(.easeInOut(duration: 0.28), value: model.theme)
        .animation(.easeInOut(duration: 0.28), value: model.appearance)
        .animation(.easeInOut(duration: 0.22), value: model.systemAppearanceTick)
        .animation(.easeInOut(duration: 0.22), value: model.customAccent)
        .animation(.easeInOut(duration: 0.22), value: model.useCustomAccent)
        .animation(.easeInOut(duration: 0.28), value: model.liquidGlassEnabled)
    }
}

/// The one screen every user sees first: status, connect and the main action - no scrolling needed.
struct HeroBar: View {
    @ObservedObject var model: AppModel
    @Environment(\.themePalette) private var palette

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 6) {
                DevicePill(symbol: "laptopcomputer", title: "This Mac", active: true)
                LinkTrack(state: model.link, forwarding: model.forwarding, clipboard: model.clipActive)
                    .frame(height: 26)
                    .padding(.horizontal, 2)
                DevicePill(symbol: "desktopcomputer", title: model.host.isEmpty ? "Windows PC" : model.host,
                           active: model.connected)
            }

            HStack(spacing: 12) {
                PulsingDot(color: model.statusColor, pulsing: model.link == .connecting, size: 7)
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.statusText)
                        .font(.headline)
                        .lineLimit(1)
                    Text(model.forwardHint)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 6)
                if model.linkWanted {
                    Button("Disconnect", action: model.toggleConnection)
                        .controlSize(.large)
                }
                Button(action: model.toggleForwarding) {
                    Label(model.forwarding ? "Stop" : "Start Forwarding",
                          systemImage: model.forwarding ? "stop.fill" : "play.fill")
                }
                .buttonStyle(ProminentButtonStyle(tint: model.forwarding ? .red : palette.accent,
                                                  foreground: model.forwarding ? .white : palette.onAccent))
                .disabled(!model.canForward)
                .frame(width: 168)
                .help("Same as the emergency hotkey \(model.hotkey.display)")
            }
        }
        .padding(14)
        .background(PanelBackground())
    }
}

struct DevicePill: View {
    let symbol: String
    let title: String
    let active: Bool
    @Environment(\.themePalette) private var palette
    @Environment(\.liquidGlassEnabled) private var glassEnabled

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: symbol).font(.system(size: 15, weight: .semibold))
            Text(title).font(.subheadline.weight(.medium)).lineLimit(1)
        }
        .foregroundStyle(active ? palette.accent : palette.secondaryText)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Capsule().fill(active ? palette.accent.opacity(0.12) : palette.inset))
        .adaptiveGlass(enabled: glassEnabled, tint: active ? palette.accent.opacity(0.14) : .clear,
                       radius: 999, material: .thinMaterial)
    }
}

struct TabStrip: View {
    @Binding var selection: Int
    @Environment(\.themePalette) private var palette
    @Environment(\.liquidGlassEnabled) private var glassEnabled

    var body: some View {
        HStack(spacing: 4) {
            ForEach(MainTab.allCases) { tab in
                Button {
                    selection = tab.rawValue
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: tab.symbol).font(.system(size: 16, weight: .semibold))
                        Text(tab.title).font(.system(size: 10, weight: .medium))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(selection == tab.rawValue ? palette.accent.opacity(0.16) : Color.clear)
                    )
                    .adaptiveGlass(enabled: glassEnabled && selection == tab.rawValue,
                                   tint: palette.accent.opacity(0.16),
                                   radius: 10, material: .thinMaterial)
                    .foregroundStyle(selection == tab.rawValue ? palette.accent : palette.secondaryText)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(tab.title)
            }
        }
    }
}

// MARK: - Building blocks

struct Card<Accessory: View, Content: View>: View {
    let title: String
    let symbol: String
    let tint: Color
    let symbolColor: Color
    let accessory: Accessory
    let content: Content

    init(_ title: String, symbol: String, tint: Color, symbolColor: Color = .white,
         @ViewBuilder accessory: () -> Accessory, @ViewBuilder content: () -> Content) {
        self.title = title
        self.symbol = symbol
        self.tint = tint
        self.symbolColor = symbolColor
        self.accessory = accessory()
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                IconBadge(symbol: symbol, tint: tint, foreground: symbolColor)
                Text(title).font(.headline)
                Spacer(minLength: 8)
                accessory
            }
            content
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(CardBackground())
    }
}

extension Card where Accessory == EmptyView {
    init(_ title: String, symbol: String, tint: Color, symbolColor: Color = .white, @ViewBuilder content: () -> Content) {
        self.init(title, symbol: symbol, tint: tint, symbolColor: symbolColor, accessory: { EmptyView() }, content: content)
    }
}

struct CardBackground: View {
    var body: some View {
        PanelBackground()
    }
}

/// The coloured rounded square in front of a section title, like in System Settings.
struct IconBadge: View {
    let symbol: String
    let tint: Color
    var foreground: Color = .white

    var body: some View {
        RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(tint.softGradient())
            .frame(width: 24, height: 24)
            .overlay(Image(systemName: symbol).font(.system(size: 12, weight: .semibold)).foregroundColor(foreground))
    }
}

extension Color {
    /// A subtle top-to-bottom gradient (Color.gradient needs macOS 13).
    func softGradient() -> LinearGradient {
        return LinearGradient(colors: [self.opacity(0.85), self], startPoint: .top, endPoint: .bottom)
    }
}

/// A label on the left, a control on the right, an optional explanation underneath the label.
struct SettingRow<Control: View>: View {
    let title: String
    let detail: String?
    let control: Control

    init(_ title: String, detail: String? = nil, @ViewBuilder control: () -> Control) {
        self.title = title
        self.detail = detail
        self.control = control()
    }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if let d = detail {
                    Text(d)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 12)
            control
        }
        .padding(.vertical, 3)
    }
}

struct SwitchRow: View {
    let title: String
    var detail: String? = nil
    @Binding var isOn: Bool

    var body: some View {
        SettingRow(title, detail: detail) {
            Toggle("", isOn: $isOn).toggleStyle(.switch).labelsHidden().controlSize(.small)
        }
    }
}

struct SliderRow: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let format: (Double) -> String

    var body: some View {
        HStack(spacing: 12) {
            Text(title).frame(width: 118, alignment: .leading)
            Slider(value: $value, in: range)
            Text(format(value))
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 44, alignment: .trailing)
        }
        .padding(.vertical, 2)
    }
}

/// Coloured capsule with a dot - used for small status texts.
struct StatusBadge: View {
    let text: String
    let color: Color
    @Environment(\.liquidGlassEnabled) private var glassEnabled

    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(text).font(.caption.weight(.medium))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Capsule().fill(color.opacity(0.13)))
        .adaptiveGlass(enabled: glassEnabled, tint: color.opacity(0.16),
                       radius: 999, material: .thinMaterial)
    }
}

/// A dot that breathes while `pulsing` (connecting).
struct PulsingDot: View {
    let color: Color
    let pulsing: Bool
    var size: CGFloat = 8

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !pulsing)) { ctx in
            let t = ctx.date.timeIntervalSinceReferenceDate
            let k = pulsing ? 0.45 + 0.55 * abs(sin(t * 3.0)) : 1.0
            ZStack {
                Circle().fill(color.opacity(0.25 * k)).frame(width: size * 2, height: size * 2)
                Circle().fill(color.opacity(k)).frame(width: size, height: size)
            }
        }
        .frame(width: size * 2, height: size * 2)
    }
}

/// Full-width filled button; looks the same on macOS 12-15 (the stock bordered style does not stretch on 12).
struct ProminentButtonStyle: ButtonStyle {
    var tint: Color
    var foreground: Color = .white

    func makeBody(configuration: ButtonStyleConfiguration) -> some View {
        ProminentButton(configuration: configuration, tint: tint, foreground: foreground)
    }

    private struct ProminentButton: View {
        let configuration: ButtonStyleConfiguration
        let tint: Color
        let foreground: Color
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.liquidGlassEnabled) private var glassEnabled

        var body: some View {
            configuration.label
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(isEnabled ? foreground : .white.opacity(0.85))
                .frame(maxWidth: .infinity, minHeight: 38)
                .background(
                    ZStack {
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(isEnabled ? tint : Color.gray.opacity(0.45))
                        if glassEnabled && isEnabled {
                            LinearGradient(colors: [Color.white.opacity(0.14), Color.white.opacity(0.0)],
                                           startPoint: .top, endPoint: .bottom)
                                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                        }
                    }
                    .brightness(configuration.isPressed ? -0.08 : 0)
                )
                .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(Color.white.opacity(glassEnabled && isEnabled ? 0.28 : 0.10), lineWidth: 1))
                .shadow(color: tint.opacity(glassEnabled && isEnabled ? 0.28 : 0.12),
                        radius: glassEnabled && isEnabled ? 8 : 3, x: 0, y: 2)
                .adaptiveGlass(enabled: glassEnabled && isEnabled,
                               tint: tint.opacity(0.24), radius: 9, material: .thinMaterial)
                .scaleEffect(configuration.isPressed ? 0.985 : 1)
                .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
                .contentShape(Rectangle())
        }
    }
}

// MARK: - Header: Mac ⇄ Windows

struct BridgeHeader: View {
    @ObservedObject var model: AppModel
    @Environment(\.themePalette) private var palette

    /// The Mac's name from System Settings -> Sharing (Host.current() can block on DNS, this does not).
    private static let macName: String = (SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? "This Mac"

    var body: some View {
        VStack(spacing: 16) {
            HStack(alignment: .center, spacing: 0) {
                DeviceTile(symbol: "laptopcomputer", title: "This Mac", subtitle: BridgeHeader.macName, lit: true)
                LinkTrack(state: model.link, forwarding: model.forwarding, clipboard: model.clipActive)
                    .frame(height: 30)
                    .padding(.horizontal, 4)
                    .padding(.bottom, 34)  // line up with the device icons, not with their captions
                DeviceTile(symbol: "desktopcomputer", title: "Windows PC",
                           subtitle: model.host.isEmpty ? "No address yet" : model.host, lit: model.connected)
            }

            HStack(spacing: 8) {
                PulsingDot(color: model.statusColor, pulsing: model.link == .connecting)
                Text(model.statusText)
                    .font(.callout.weight(.medium))
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(Capsule().fill(model.statusColor.opacity(0.12)))
            .animation(.easeInOut(duration: 0.25), value: model.statusText)

            HStack(spacing: 10) {
                ActivityLight(symbol: "keyboard", title: "Keyboard",
                              detail: keyboardDetail, active: model.keyActive, available: model.forwarding)
                ActivityLight(symbol: "cursorarrow.motionlines", title: "Trackpad",
                              detail: pointerDetail, active: model.pointerActive,
                              available: model.forwarding && model.forwardMouse)
                ActivityLight(symbol: "doc.on.clipboard", title: "Clipboard",
                              detail: clipDetail, active: model.clipActive, available: model.clipStatus == .ready)
            }

            VStack(spacing: 6) {
                Button(action: model.toggleForwarding) {
                    Label(model.forwarding ? "Stop Forwarding" : "Start Forwarding",
                          systemImage: model.forwarding ? "stop.fill" : "play.fill")
                }
                .buttonStyle(ProminentButtonStyle(tint: model.forwarding ? .red : palette.accent,
                                                  foreground: model.forwarding ? .white : palette.onAccent))
                .disabled(!model.canForward)
                .help("Same as the emergency hotkey \(model.hotkey.display)")

                Text(model.forwardHint)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity)
        .background(
            ZStack {
                CardBackground()
                RoundedRectangle(cornerRadius: Theme.radius, style: .continuous)
                    .fill(LinearGradient(colors: [model.statusColor.opacity(0.10), Color.clear],
                                         startPoint: .top, endPoint: .bottom))
            }
        )
        .animation(.easeInOut(duration: 0.3), value: model.forwarding)
        .animation(.easeInOut(duration: 0.3), value: model.link)
    }

    private var keyboardDetail: String {
        if !model.forwarding { return "On this Mac" }
        return model.keyActive ? "Sending" : "→ Windows"
    }

    private var pointerDetail: String {
        if !model.forwardMouse { return "Stays on Mac" }
        if !model.forwarding { return "On this Mac" }
        return model.pointerActive ? "Sending" : "→ Windows"
    }

    private var clipDetail: String {
        switch model.clipStatus {
        case .off: return "Off"
        case .notConnected: return "Not connected"
        case .outdated: return "Needs update"
        case .waiting: return "Waiting…"
        case .remoteOff: return "Off on Windows"
        case .ready: return model.clipActive ? "Transferring" : "Synced"
        }
    }
}

struct DeviceTile: View {
    let symbol: String
    let title: String
    let subtitle: String
    let lit: Bool
    @Environment(\.themePalette) private var palette

    var body: some View {
        VStack(spacing: 6) {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(lit ? palette.accent.opacity(0.14) : palette.inset)
                .frame(width: 68, height: 68)
                .overlay(
                    Image(systemName: symbol)
                        .font(.system(size: 30, weight: .regular))
                        .foregroundColor(lit ? palette.accent : palette.secondaryText)
                )
            Text(title).font(.subheadline.weight(.semibold))
            Text(subtitle)
                .font(.caption)
                .foregroundStyle(palette.secondaryText)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .frame(width: 130)
        .animation(.easeInOut(duration: 0.3), value: lit)
    }
}

struct LinkLine: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: r.minX, y: r.midY))
        p.addLine(to: CGPoint(x: r.maxX, y: r.midY))
        return p
    }
}

/// The line between the two computers: grey dashes = idle, moving orange dots = connecting, solid green = connected,
/// a stream flowing towards Windows = forwarding.
struct LinkTrack: View {
    let state: LinkState
    let forwarding: Bool
    let clipboard: Bool
    @Environment(\.themePalette) private var palette

    private var color: Color {
        if forwarding { return palette.accent }
        switch state {
        case .idle: return .secondary
        case .connecting: return .orange
        case .connected: return .green
        case .failed: return .red
        }
    }

    private var dash: [CGFloat] {
        if forwarding { return [7, 7] }
        return state == .connected ? [] : [2, 7]
    }

    private var speed: Double {
        if forwarding { return 42 }
        return state == .connecting ? 18 : 0
    }

    private var badgeSymbol: String {
        if forwarding { return "arrow.right" }
        if clipboard && state == .connected { return "doc.on.clipboard" }
        return state.symbol
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: speed == 0)) { ctx in
            let period = Double(dash.reduce(0, +))
            let t = ctx.date.timeIntervalSinceReferenceDate
            let phase = period > 0 && speed > 0 ? -(t * speed).truncatingRemainder(dividingBy: period) : 0
            ZStack {
                LinkLine().stroke(color.opacity(0.16), style: StrokeStyle(lineWidth: 4, lineCap: .round))
                LinkLine().stroke(color.opacity(state == .idle ? 0.5 : 1),
                                  style: StrokeStyle(lineWidth: 4, lineCap: .round, dash: dash, dashPhase: CGFloat(phase)))
                Circle()
                    .fill(palette.panel)
                    .overlay(Circle().fill(color.opacity(0.14)))
                    .overlay(Circle().strokeBorder(color.opacity(0.5), lineWidth: 1))
                    .frame(width: 28, height: 28)
                    .overlay(Image(systemName: badgeSymbol)
                        .font(.system(size: 11, weight: .bold))
                        .foregroundColor(color))
            }
        }
        .frame(minWidth: 80, maxWidth: .infinity)
        .animation(.easeInOut(duration: 0.3), value: badgeSymbol)
    }
}

struct ActivityLight: View {
    let symbol: String
    let title: String
    let detail: String
    let active: Bool
    let available: Bool
    @Environment(\.themePalette) private var palette

    var body: some View {
        HStack(spacing: 9) {
            Circle()
                .fill(active ? palette.accent : palette.inset)
                .frame(width: 30, height: 30)
                .overlay(Image(systemName: symbol)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(active ? palette.onAccent : (available ? palette.accent : palette.secondaryText)))
                .shadow(color: active ? palette.accent.opacity(0.45) : .clear, radius: active ? 5 : 0)
                .scaleEffect(active ? 1.08 : 1)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.caption.weight(.semibold))
                Text(detail).font(.caption2).foregroundStyle(palette.secondaryText).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(8)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: Theme.compactRadius, style: .continuous).fill(palette.inset))
        .opacity(available || active ? 1 : 0.7)
        .animation(.easeOut(duration: 0.18), value: active)
        .animation(.easeInOut(duration: 0.25), value: available)
    }
}

// MARK: - Appearance settings

struct AppearanceCard: View {
    @ObservedObject var model: AppModel
    @Environment(\.themePalette) private var palette

    private let accentPresets = ["#5E9BFF", "#A78BFA", "#34C6D9", "#34D399", "#FB7185", "#F59E0B"]

    var body: some View {
        Card("Appearance", symbol: "paintbrush.fill", tint: palette.accent, symbolColor: palette.onAccent) {
            VStack(alignment: .leading, spacing: 16) {
                ThemePreview(model: model)

                VStack(alignment: .leading, spacing: 9) {
                    sectionTitle("Theme")
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 118), spacing: 10)], spacing: 10) {
                        ForEach(ThemePreset.allCases) { preset in
                            ThemeTile(preset: preset, appearance: model.resolvedAppearance,
                                      selected: model.theme == preset) { model.theme = preset }
                        }
                    }
                }

                Divider()

                VStack(alignment: .leading, spacing: 9) {
                    sectionTitle("Appearance")
                    Picker("", selection: $model.appearance) {
                        ForEach(AppearanceMode.allCases) { mode in
                            Label(mode.title, systemImage: mode.symbol).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }

                Divider()

                VStack(alignment: .leading, spacing: 8) {
                    sectionTitle("Material")
                    Toggle(isOn: $model.liquidGlassEnabled) {
                        HStack(spacing: 9) {
                            Image(systemName: "sparkles").foregroundStyle(palette.accent)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Liquid Glass")
                                Text("Blurs what is behind the window, tinted with the theme")
                                    .font(.caption)
                                    .foregroundStyle(palette.secondaryText)
                            }
                        }
                    }
                }

                Divider()

                VStack(alignment: .leading, spacing: 10) {
                    sectionTitle("Accent")
                    Toggle("Use custom accent", isOn: $model.useCustomAccent)
                    if model.useCustomAccent {
                        HStack(spacing: 12) {
                            ColorPicker("Colour", selection: Binding(
                                get: { Color(hex: model.customAccent) },
                                set: { model.customAccent = NSColor($0).hexString() }
                            ))
                            HStack(spacing: 7) {
                                ForEach(accentPresets, id: \.self) { hex in
                                    AccentSwatch(color: Color(hex: hex),
                                                 selected: model.customAccent.lowercased() == hex.lowercased()) {
                                        model.customAccent = hex
                                    }
                                }
                            }
                        }
                    }
                }

                Text("Changes are saved automatically.")
                    .font(.caption)
                    .foregroundStyle(palette.secondaryText)
            }
        }
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text).font(.subheadline.weight(.semibold))
    }
}

struct ThemePreview: View {
    @ObservedObject var model: AppModel
    @Environment(\.themePalette) private var palette
    @Environment(\.liquidGlassEnabled) private var glassEnabled

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("Live preview").font(.caption.weight(.semibold)).foregroundStyle(palette.secondaryText)
                Spacer()
                if glassEnabled {
                    Image(systemName: "sparkles").font(.caption).foregroundStyle(palette.accent)
                }
                Text(model.theme.title).font(.caption.weight(.semibold)).foregroundStyle(palette.accent)
            }

            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous).fill(palette.background)
                ThemeGlow(palette: palette, strength: 0.70, radius: 260)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                if glassEnabled {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.clear)
                        .adaptiveGlass(enabled: true, tint: palette.panel.opacity(0.28),
                                       radius: 12, material: .ultraThinMaterial)
                }

                VStack(spacing: 10) {
                    HStack(spacing: 7) {
                        Circle().fill(palette.accent).frame(width: 7, height: 7)
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .fill(palette.secondaryText.opacity(0.45))
                            .frame(width: 74, height: 6)
                        Spacer()
                        Capsule().fill(palette.accent.opacity(0.16)).frame(width: 48, height: 15)
                    }
                    HStack(spacing: 9) {
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(palette.panel)
                            .frame(height: 42)
                            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .strokeBorder(palette.panelBorder, lineWidth: 1))
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(palette.accent)
                            .frame(width: 82, height: 42)
                            .overlay(Text("Connect").font(.caption.weight(.semibold)).foregroundColor(palette.onAccent))
                    }
                }
                .padding(14)
            }
            .frame(height: 116)
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(palette.panelBorder))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }
}

struct ThemeTile: View {
    let preset: ThemePreset
    let appearance: ThemeAppearance
    let selected: Bool
    let action: () -> Void
    @Environment(\.themePalette) private var palette
    @Environment(\.liquidGlassEnabled) private var glassEnabled

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                ZStack(alignment: .topLeading) {
                    RoundedRectangle(cornerRadius: 9, style: .continuous).fill(previewPalette.background)
                    ThemeGlow(palette: previewPalette, strength: 0.80, radius: 90)
                        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                    VStack(alignment: .leading, spacing: 5) {
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(previewPalette.panel)
                            .frame(height: 18)
                        HStack(spacing: 4) {
                            Capsule().fill(previewPalette.defaultAccent).frame(width: 20, height: 5)
                            Capsule().fill(previewPalette.secondaryText.opacity(0.45)).frame(width: 28, height: 5)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.top, 10)
                }
                .frame(height: 50)
                .adaptiveGlass(enabled: glassEnabled && selected,
                               tint: previewPalette.panel.opacity(0.22), radius: 9, material: .thinMaterial)
                .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(selected ? palette.accent : palette.panelBorder, lineWidth: selected ? 2 : 1))
                Text(preset.title).font(.caption.weight(.medium))
                    .foregroundStyle(selected ? palette.accent : palette.secondaryText)
                    .lineLimit(1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(preset.subtitle)
    }

    private var previewPalette: ThemePalette {
        preset.palette(for: appearance)
    }
}

struct AccentSwatch: View {
    let color: Color
    let selected: Bool
    let action: () -> Void
    @Environment(\.themePalette) private var palette

    var body: some View {
        Button(action: action) {
            Circle()
                .fill(color)
                .frame(width: 18, height: 18)
                .overlay(Circle().strokeBorder(selected ? palette.text : Color.clear, lineWidth: 2))
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Connection

struct ConnectionCard: View {
    @ObservedObject var model: AppModel
    @State private var showSecret = false

    var body: some View {
        Card("Connection", symbol: "network", tint: .blue) {
            VStack(alignment: .leading, spacing: 10) {
                FieldRow(title: "Windows IP") {
                    TextField("192.168.1.20", text: $model.host)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(connectIfIdle)
                }
                FieldRow(title: "Port") {
                    HStack {
                        TextField("47800", text: $model.port)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 90)
                            .onSubmit(connectIfIdle)
                        Spacer()
                    }
                }
                FieldRow(title: "Secret") {
                    HStack(spacing: 6) {
                        Group {
                            if showSecret {
                                TextField("Secret from the Windows app", text: $model.secret)
                            } else {
                                SecureField("Secret from the Windows app", text: $model.secret)
                            }
                        }
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(connectIfIdle)
                        Button(action: { showSecret.toggle() }) {
                            Image(systemName: showSecret ? "eye.slash" : "eye")
                        }
                        .buttonStyle(.borderless)
                        .help(showSecret ? "Hide the secret" : "Show the secret")
                    }
                }
            }
            .disabled(model.linkWanted)

            Divider()

            HStack(spacing: 10) {
                PulsingDot(color: model.statusColor, pulsing: model.link == .connecting, size: 7)
                VStack(alignment: .leading, spacing: 1) {
                    Text(model.statusText)
                        .font(.callout)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    if model.connected {
                        Text(model.peerProtocol >= 3 ? "Protocol \(model.peerProtocol)"
                             : "Protocol \(model.peerProtocol) · update the Windows app for clipboard sync")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 8)
                if model.linkWanted {
                    Button("Disconnect", action: model.toggleConnection)
                        .controlSize(.large)
                } else {
                    Button("Connect", action: model.toggleConnection)
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                }
            }
            .animation(.easeInOut(duration: 0.2), value: model.linkWanted)

            SwitchRow(title: "Connect automatically when MacKeyBridge opens", isOn: $model.autoConnect)

            Label("Port and secret are shown in MacKeyBridge on Windows → Settings → Connection. Use the PC's home network address (192.168.x.x / 10.x.x.x), not a VPN address.",
                  systemImage: "info.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func connectIfIdle() {
        if !model.linkWanted { model.connect() }
    }
}

struct FieldRow<Field: View>: View {
    let title: String
    let field: Field

    init(title: String, @ViewBuilder field: () -> Field) {
        self.title = title
        self.field = field()
    }

    var body: some View {
        HStack(spacing: 12) {
            Text(title).frame(width: 86, alignment: .leading)
            field
        }
    }
}

// MARK: - Keyboard

struct KeyboardCard: View {
    @ObservedObject var model: AppModel
    @Environment(\.themePalette) private var palette

    var body: some View {
        Card("Keyboard", symbol: "keyboard", tint: .indigo) {
            SettingRow("Emergency hotkey",
                       detail: "Starts and stops forwarding from any app. It always gives the Mac back.") {
                HStack(spacing: 8) {
                    if model.recordingHotkey {
                        Text("Press keys…  Esc cancels")
                            .font(.callout.weight(.medium))
                            .foregroundColor(palette.accent)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(Capsule().strokeBorder(palette.accent, lineWidth: 1.5))
                            .transition(.opacity)
                    } else {
                        KeyCaps(hotkey: model.hotkey).transition(.opacity)
                    }
                    Button(model.recordingHotkey ? "Cancel" : "Change…", action: model.changeHotkey)
                    Button("Reset", action: model.resetHotkey)
                        .disabled(model.recordingHotkey || model.hotkey == Hotkey())
                }
                .disabled(model.forwarding)
                .animation(.easeInOut(duration: 0.2), value: model.recordingHotkey)
            }
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                HintLine(symbol: "globe", text: "Tap Fn to switch the Windows keyboard layout.")
                HintLine(symbol: "command", text: "Left ⌘ works as Ctrl, right ⌘ as the Windows key - change the key map in the Windows app.")
                HintLine(symbol: "speaker.wave.2", text: "Volume and media keys are forwarded too; brightness stays on the Mac.")
            }
        }
    }
}

struct ShortcutsCard: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Card("Keyboard Shortcuts", symbol: "command", tint: .blue, accessory: {
            Toggle("", isOn: $model.shortcutMapping).toggleStyle(.switch).labelsHidden()
                .help("Translate macOS shortcuts before sending them to Windows")
        }) {
            Text("Shortcuts are converted on this Mac before they are sent to Windows.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 4) {
                HintLine(symbol: "command", text: "Press ⌘ alone → Windows key. ⌘+letter → Ctrl+letter (copy, paste, undo ...).")
                HintLine(symbol: "option", text: "⌥⌘+key → Windows key + key (⌥⌘E = Explorer, ⌥⌘R = Run, ⌥⌘L = Lock).")
            }

            VStack(alignment: .leading, spacing: 6) {
                SwitchRow(title: "Command → Control",
                          detail: "⌘C → Ctrl+C, ⌘V → Ctrl+V, ⌘A → Ctrl+A and other Cmd shortcuts.",
                          isOn: $model.cmdToCtrl)
                SwitchRow(title: "Command + Shift + Z → Ctrl + Y",
                          detail: "Use the Windows redo shortcut for the macOS undo-redo gesture.",
                          isOn: $model.cmdShiftZToCtrlY)
                SwitchRow(title: "Command + Tab → Alt + Tab",
                          detail: "Switch apps on Windows with the macOS app switcher gesture.",
                          isOn: $model.cmdTabToAltTab)
            }
            .disabled(!model.shortcutMapping)
            .opacity(model.shortcutMapping ? 1 : 0.5)
            .animation(.easeInOut(duration: 0.2), value: model.shortcutMapping)

            Label("⌘⇧Esc, ⌘Space and ⌘Q stay on this Mac; Caps Lock is never remapped.", systemImage: "info.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct HintLine: View {
    let symbol: String
    let text: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol).foregroundStyle(.secondary).frame(width: 16)
            Text(text).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct KeyCaps: View {
    let hotkey: Hotkey
    @Environment(\.themePalette) private var palette

    private var caps: [String] {
        var c: [String] = []
        if hotkey.flags & ctrlFlag != 0 { c.append("⌃") }
        if hotkey.flags & optFlag != 0 { c.append("⌥") }
        if hotkey.flags & shiftFlag != 0 { c.append("⇧") }
        if hotkey.flags & cmdFlag != 0 { c.append("⌘") }
        c.append(hotkey.name)
        return c
    }

    var body: some View {
        HStack(spacing: 4) {
            ForEach(Array(caps.enumerated()), id: \.offset) { _, cap in
                Text(cap)
                    .font(.system(size: 12, weight: .medium, design: .rounded))
                    .frame(minWidth: 22, minHeight: 22)
                    .padding(.horizontal, cap.count > 1 ? 5 : 0)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(palette.panel)
                            .shadow(color: Color.black.opacity(0.18), radius: 0, x: 0, y: 1)
                    )
                    .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(palette.panelBorder))
            }
        }
    }
}

// MARK: - Trackpad

struct TrackpadCard: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Card("Trackpad", symbol: "hand.point.up.left", tint: .purple, accessory: {
            Toggle("", isOn: $model.forwardMouse).toggleStyle(.switch).labelsHidden()
                .help("Forward the trackpad / mouse too")
        }) {
            Text(model.forwardMouse
                 ? "While forwarding, pointer, clicks, drag and scrolling go to Windows and the Mac cursor stays frozen."
                 : "Only the keyboard is forwarded - the trackpad keeps controlling this Mac.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 6) {
                SliderRow(title: "Pointer speed", value: $model.pointerSpeed, range: 0.3...3.0) { String(format: "%.1f×", $0) }
                SliderRow(title: "Scroll speed", value: $model.scrollSpeed, range: 0.3...3.0) { String(format: "%.1f×", $0) }
                SwitchRow(title: "Invert vertical scrolling", isOn: $model.invertV)
                SwitchRow(title: "Invert horizontal scrolling", isOn: $model.invertH)

                Divider().padding(.vertical, 4)

                SwitchRow(title: "Swipe to change slides and pages",
                          detail: "Two fingers left → right = previous, right → left = next. Vertical scrolling is not affected.",
                          isOn: $model.swipeNav)
                VStack(alignment: .leading, spacing: 6) {
                    SliderRow(title: "Swipe distance", value: $model.swipeThreshold, range: 30...300) { String(format: "%.0f", $0) }
                    SettingRow("Swipe sends") {
                        Picker("", selection: $model.swipeKeys) {
                            Text("← / → arrow keys").tag(0)
                            Text("Page Up / Page Down").tag(1)
                            Text("Mouse Back / Forward").tag(2)
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .frame(width: 210)
                    }
                    SwitchRow(title: "Reverse swipe direction", isOn: $model.swipeReverse)
                }
                .disabled(!model.swipeNav)
                .opacity(model.swipeNav ? 1 : 0.5)
            }
            .disabled(!model.forwardMouse)
            .opacity(model.forwardMouse ? 1 : 0.5)
            .animation(.easeInOut(duration: 0.2), value: model.forwardMouse)
            .animation(.easeInOut(duration: 0.2), value: model.swipeNav)
        }
    }
}

// MARK: - Displays

struct DisplaysCard: View {
    @ObservedObject var model: AppModel

    private var stateText: String {
        switch model.displayStatus.state {
        case .off: return "Off"
        case .starting: return "Starting…"
        case .streaming: return "Streaming"
        case .error: return "Error"
        }
    }

    private var stateColor: Color {
        switch model.displayStatus.state {
        case .off: return .secondary
        case .starting: return .orange
        case .streaming: return .green
        case .error: return .red
        }
    }

    var body: some View {
        Card("Virtual Display", symbol: "display", tint: .blue, accessory: {
            Toggle("", isOn: $model.displayEnabled).toggleStyle(.switch).labelsHidden()
                .help("Show the Windows virtual monitor on this Mac")
        }) {
            Text("Windows gets a real extra monitor and this Mac shows it. Needs the Virtual Display Driver and the display helper on the PC (see README).")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if model.displayEnabled && model.displayStatus.state == .error {
                Label(model.displayStatus.message, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundColor(.red)
                    .fixedSize(horizontal: false, vertical: true)
            } else if model.displayEnabled && model.link != .connected {
                Label("Starts as soon as the PC is connected.", systemImage: "info.circle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 8) {
                SettingRow("Status") { StatusBadge(text: stateText, color: stateColor) }
                SettingRow("Windows monitor") {
                    let s = model.displayStatus
                    Text(s.width > 0 ? "\(s.width)×\(s.height) @ \(s.fps) Hz" : "Not configured")
                        .font(.callout.monospacedDigit())
                }
                SettingRow("Stream") { StatusBadge(text: model.displayViewerStats.status, color: model.displayStatus.state == .streaming ? .green : .secondary) }
                SettingRow("FPS / bitrate") {
                    Text("\(Int(model.displayViewerStats.fps)) fps · \(String(format: "%.1f", model.displayViewerStats.bitrateMbps)) Mbps")
                        .font(.callout.monospacedDigit())
                }
                SettingRow("Encode / frames") {
                    Text("\(model.displayStats.encodeMs) ms · \(model.displayViewerStats.frames) frames · \(model.displayViewerStats.dropped) dropped")
                        .font(.callout.monospacedDigit())
                }
                Divider().padding(.vertical, 2)
                SwitchRow(title: "Full-screen viewer", detail: "Opens in its own Space. Esc or closing the window ends the stream.", isOn: $model.displayFullscreen)
                SettingRow("Quality") {
                    Picker("", selection: $model.displayQuality) {
                        ForEach(DisplayQuality.allCases) { Text($0.title).tag($0.rawValue) }
                    }
                    .labelsHidden().pickerStyle(.menu).frame(width: 150)
                }
                SettingRow("Resolution offered to Windows") {
                    HStack {
                        TextField("Width", value: Binding(get: { model.displayWidth }, set: { model.displayWidth = $0 }), format: .number)
                            .frame(width: 70)
                        Text("×")
                        TextField("Height", value: Binding(get: { model.displayHeight }, set: { model.displayHeight = $0 }), format: .number)
                            .frame(width: 70)
                        TextField("Hz", value: $model.displayFps, format: .number).frame(width: 50)
                    }
                    .textFieldStyle(.roundedBorder)
                }
                HStack {
                    Button("Reconnect Display") { gApp?.requestDisplayStart() }
                    Button("Disconnect Display") { model.displayEnabled = false }
                }
            }
            .disabled(!model.displayEnabled)
            .opacity(model.displayEnabled ? 1 : 0.55)

            Label("Display streaming uses a separate UDP channel; large video packets never block keyboard, mouse or clipboard messages. Video is not encrypted - use a trusted local network.",
                  systemImage: "info.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - Clipboard

struct ClipboardCard: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Card("Clipboard", symbol: "doc.on.clipboard", tint: .orange, accessory: {
            Toggle("", isOn: $model.clipboardSync).toggleStyle(.switch).labelsHidden()
                .help("Sync the clipboard with Windows")
        }) {
            Text("Copy on one computer, paste on the other - in both directions.")
                .font(.callout)
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 6) {
                SwitchRow(title: "Include images", detail: "Screenshots and copied pictures (PNG, up to \(byteCountText(clipMaxBytes))).",
                          isOn: $model.clipboardImages)
                    .disabled(!model.clipboardSync)
                SettingRow("Windows") {
                    StatusBadge(text: statusText, color: statusColor)
                        .animation(.easeInOut(duration: 0.2), value: statusText)
                }
                LastTransferRow(transfer: model.lastTransfer, active: model.clipActive)
            }

            Label("Content that password managers mark as private is never sent. Like keystrokes, the clipboard is not encrypted on the network - use a trusted network.",
                  systemImage: "lock")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var statusText: String {
        switch model.clipStatus {
        case .off: return "Sync is off"
        case .notConnected: return "Not connected"
        case .outdated: return "Update MacKeyBridge.exe"
        case .waiting: return "Waiting…"
        case .remoteOff: return "Off in the Windows settings"
        case .ready: return "Ready"
        }
    }

    private var statusColor: Color {
        switch model.clipStatus {
        case .off, .notConnected, .waiting: return .secondary
        case .outdated, .remoteOff: return .orange
        case .ready: return .green
        }
    }
}

struct LastTransferRow: View {
    let transfer: ClipTransfer?
    let active: Bool
    @Environment(\.themePalette) private var palette

    private static let timeFormat: DateFormatter = {
        let f = DateFormatter()
        f.timeStyle = .medium
        f.dateStyle = .none
        return f
    }()

    var body: some View {
        HStack(spacing: 10) {
            if let t = transfer {
                Image(systemName: t.direction == .toWindows ? "arrow.up.right.circle.fill" : "arrow.down.left.circle.fill")
                    .font(.system(size: 20))
                    .foregroundColor(active ? palette.accent : .secondary)
                    .scaleEffect(active ? 1.12 : 1)
                VStack(alignment: .leading, spacing: 1) {
                    Text(t.summary).font(.callout)
                    Text((t.direction == .toWindows ? "Sent to Windows" : "Received from Windows") + " at "
                         + LastTransferRow.timeFormat.string(from: t.date))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .transition(.opacity)
                .id(t.date)
            } else {
                Image(systemName: "clock").foregroundStyle(.secondary)
                Text("Nothing transferred yet").font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(palette.inset))
        .animation(.easeInOut(duration: 0.25), value: transfer)
        .animation(.spring(response: 0.3, dampingFraction: 0.6), value: active)
    }
}

// MARK: - Permissions

struct PermissionsCard: View {
    @ObservedObject var model: AppModel

    private var allGranted: Bool { model.axGranted && model.imGranted }

    var body: some View {
        Card("Permissions", symbol: "lock.shield", tint: allGranted ? .green : .red, accessory: {
            StatusBadge(text: allGranted ? "All granted" : "Action needed", color: allGranted ? .green : .red)
        }) {
            VStack(spacing: 0) {
                PermissionRow(name: "Accessibility", detail: "Capture keys, clicks and scrolling and keep them off the Mac",
                              granted: model.axGranted, action: model.openAccessibility)
                Divider().padding(.leading, 34)
                PermissionRow(name: "Input Monitoring", detail: "Receive keystrokes, including the emergency hotkey",
                              granted: model.imGranted, action: model.openInputMonitoring)
                Divider().padding(.leading, 34)
                PermissionRow(name: "Local Network", detail: "Reach the PC on your network (macOS asks on first connect)",
                              granted: nil, action: model.openLocalNetwork)
            }
            if !allGranted {
                Text("Turn MacKeyBridge on in System Settings → Privacy & Security. The status here updates by itself; after a rebuild, remove and re-add the app.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .animation(.easeInOut(duration: 0.25), value: allGranted)
    }
}

struct PermissionRow: View {
    let name: String
    let detail: String
    let granted: Bool?
    let action: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: granted == nil ? "info.circle.fill" : (granted! ? "checkmark.circle.fill" : "xmark.circle.fill"))
                .font(.system(size: 18))
                .foregroundColor(granted == nil ? .secondary : (granted! ? .green : .red))
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 1) {
                Text(name)
                Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            if granted == false {
                Button("Open Settings…", action: action).buttonStyle(.borderedProminent).controlSize(.small)
            } else {
                Button("Open Settings…", action: action).controlSize(.small)
            }
        }
        .padding(.vertical, 8)
    }
}

// MARK: - Log

struct LogCard: View {
    @ObservedObject var model: AppModel
    @AppStorage("logExpanded") private var expanded = false
    @Environment(\.themePalette) private var palette

    static let timeFormat: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    var body: some View {
        Card("Activity Log", symbol: "text.alignleft", tint: .gray, accessory: {
            HStack(spacing: 4) {
                if expanded {
                    Button(action: model.copyLog) { Image(systemName: "doc.on.doc") }
                        .buttonStyle(.borderless).help("Copy the log")
                    Button(action: model.clearLog) { Image(systemName: "trash") }
                        .buttonStyle(.borderless).help("Clear the log")
                }
                Button(action: { withAnimation(.easeInOut(duration: 0.25)) { expanded.toggle() } }) {
                    Image(systemName: "chevron.down")
                        .rotationEffect(.degrees(expanded ? 0 : -90))
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help(expanded ? "Hide the log" : "Show the log")
            }
        }) {
            if expanded {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 3) {
                            ForEach(model.log) { line in
                                HStack(alignment: .firstTextBaseline, spacing: 8) {
                                    Text(LogCard.timeFormat.string(from: line.time)).foregroundStyle(.tertiary)
                                    Text(line.text).fixedSize(horizontal: false, vertical: true)
                                }
                                .font(.system(size: 11, design: .monospaced))
                                .id(line.id)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .textSelection(.enabled)
                    }
                    .frame(height: 170)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(palette.inset))
                    .onAppear { if let last = model.log.last { proxy.scrollTo(last.id, anchor: .bottom) } }
                    .onReceive(model.$log) { lines in
                        if let id = lines.last?.id { withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(id, anchor: .bottom) } }
                    }
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            } else if let last = model.log.last {
                Text(last.text)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
    }
}

private func diagnosticMs(_ value: Double?) -> String {
    guard let value = value, value.isFinite else { return "—" }
    return value < 10 ? String(format: "%.1f ms", value) : String(format: "%.0f ms", value)
}

private func diagnosticLoss(_ snapshot: NetworkSnapshot) -> String {
    guard snapshot.heartbeatSent > 0 else { return "—" }
    return String(format: "%.1f%%", snapshot.lossPct)
}

private func diagnosticDuration(_ value: TimeInterval) -> String {
    guard value > 0 else { return "0s" }
    let m = Int(value) / 60
    let s = Int(value) % 60
    return m == 0 ? "\(s)s" : "\(m)m \(s)s"
}

private func diagnosticAgo(_ date: Date?) -> String {
    guard let date = date else { return "Never" }
    let d = max(0, Date().timeIntervalSince(date))
    if d < 2 { return "Just now" }
    if d < 60 { return "\(Int(d))s ago" }
    return "\(Int(d) / 60)m ago"
}

private func qualityColor(_ quality: ConnectionQuality) -> Color {
    switch quality {
    case .excellent, .good: return .green
    case .fair: return .yellow
    case .poor: return .orange
    case .unstable, .disconnected: return .red
    }
}

struct MetricTile: View {
    let title: String
    let value: String
    let color: Color
    @Environment(\.themePalette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.caption).foregroundStyle(palette.secondaryText)
            Text(value).font(.system(size: 19, weight: .semibold, design: .rounded)).foregroundColor(color)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(palette.inset))
        .adaptiveGlass(enabled: true, tint: color.opacity(0.08), radius: 10, material: .thinMaterial)
    }
}

struct NetworkOverviewCard: View {
    @ObservedObject var model: AppModel

    var body: some View {
        let snapshot = model.netSnapshot
        Card("Connection Overview", symbol: "network", tint: .blue, accessory: {
            StatusBadge(text: snapshot.status, color: snapshot.connected ? .green : .orange)
        }) {
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                MetricTile(title: "Current latency", value: diagnosticMs(snapshot.latencyMs),
                           color: snapshot.latencyMs.map { $0 > snapshot.config.highLatencyMs ? .orange : .green } ?? .secondary)
                MetricTile(title: "Connection quality", value: snapshot.quality.rawValue,
                           color: qualityColor(snapshot.quality))
                MetricTile(title: "Uptime", value: diagnosticDuration(snapshot.uptime), color: .primary)
                MetricTile(title: "Heartbeat loss", value: diagnosticLoss(snapshot),
                           color: snapshot.heartbeatSent > 0 && snapshot.lossPct >= snapshot.config.lossWarningPct
                                ? .orange : .green)
            }
            if !model.diagnosticsEnabled {
                Label("Network diagnostics is off. The connection keepalive still runs every second.",
                      systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if snapshot.connected && snapshot.protocolVersion < 4 {
                Label("Heartbeat metrics require protocol 4. Update the Windows app for full diagnostics.",
                      systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

struct NetworkPerformanceCard: View {
    @ObservedObject var model: AppModel

    var body: some View {
        let snapshot = model.netSnapshot
        Card("Performance", symbol: "waveform.path.ecg", tint: .purple) {
            LatencyGraph(samples: snapshot.samples, now: snapshot.now,
                         duration: snapshot.config.graphDuration, threshold: snapshot.config.highLatencyMs)
                .frame(height: 150)
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                MetricTile(title: "Average", value: diagnosticMs(snapshot.averageMs), color: .primary)
                MetricTile(title: "Min / Max", value: "\(diagnosticMs(snapshot.minimumMs)) / \(diagnosticMs(snapshot.maximumMs))",
                           color: .primary)
                MetricTile(title: "Jitter", value: diagnosticMs(snapshot.jitterMs), color: .primary)
            }
            HStack(spacing: 10) {
                Text("Frames sent \(snapshot.packetsSent)")
                Text("·")
                Text("Frames received \(snapshot.packetsReceived)")
                Spacer()
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            if !model.diagnosticsEnabled {
                Label("Network diagnostics is off. Enable it in Diagnostics Settings.",
                      systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if snapshot.connected && snapshot.protocolVersion < 4 {
                Label("Latency metrics require protocol 4. Rebuild and run the Windows app to enable them.",
                      systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            } else if !snapshot.connected {
                Label("Connect to Windows to collect latency measurements.",
                      systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

struct NetworkDetailsCard: View {
    @ObservedObject var model: AppModel

    var body: some View {
        let snapshot = model.netSnapshot
        Card("Network Details", symbol: "info.circle", tint: .teal) {
            SettingRow("Windows device") { Text(snapshot.peerHostname ?? "Not announced").foregroundStyle(.secondary) }
            SettingRow("IP address") { Text(snapshot.peerIP.isEmpty ? "—" : snapshot.peerIP).foregroundStyle(.secondary) }
            SettingRow("Protocol") {
                Text(snapshot.protocolVersion == 0 ? "—" : "v\(snapshot.protocolVersion)").foregroundStyle(.secondary)
            }
            SettingRow("Connection duration") { Text(diagnosticDuration(snapshot.uptime)).foregroundStyle(.secondary) }
            SettingRow("Last heartbeat") { Text(diagnosticAgo(snapshot.lastResponseDate)).foregroundStyle(.secondary) }
            SettingRow("Reconnections") { Text("\(snapshot.reconnectionCount)").foregroundStyle(.secondary) }
        }
    }
}

struct DiagnosticLogCard: View {
    @ObservedObject var model: AppModel
    @Environment(\.themePalette) private var palette

    private static let timeFormat: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    private func levelColor(_ level: DiagnosticLevel) -> Color {
        switch level {
        case .debug: return .secondary
        case .info: return .blue
        case .warning: return .orange
        case .error: return .red
        }
    }

    var body: some View {
        Card("Diagnostics Logs", symbol: "text.badge.checkmark", tint: .orange, accessory: {
            HStack(spacing: 4) {
                Button(action: model.exportDiagnostics) { Image(systemName: "square.and.arrow.up") }
                    .buttonStyle(.borderless).help("Export diagnostics as a text file")
                Button(action: model.clearDiagnosticLog) { Image(systemName: "trash") }
                    .buttonStyle(.borderless).help("Clear diagnostics logs")
            }
        }) {
            if !model.diagnosticLogging {
                Text("Diagnostic logging is off.").font(.caption).foregroundStyle(.secondary)
            } else {
                let events = Array(model.netSnapshot.events.suffix(12).reversed())
                if events.isEmpty {
                    Text("No diagnostic events yet.").font(.caption).foregroundStyle(.secondary)
                } else {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(events) { event in
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text(LogCard.timeFormat.string(from: event.time)).foregroundStyle(.tertiary)
                                Text(event.level.rawValue).foregroundColor(levelColor(event.level))
                                Text(event.message).fixedSize(horizontal: false, vertical: true)
                            }
                            .font(.system(size: 10, design: .monospaced))
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(9)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(palette.inset))
                    .textSelection(.enabled)
                }
            }
        }
    }
}

struct DiagnosticsSettingsCard: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Card("Diagnostics Settings", symbol: "gearshape", tint: .gray) {
            SwitchRow(title: "Enable Network Diagnostics", detail: "Measures RTT, jitter and heartbeat delivery on the existing connection.",
                      isOn: $model.diagnosticsEnabled)
            SwitchRow(title: "Enable Diagnostic Logging", detail: "Records connection events without input or clipboard contents.",
                      isOn: $model.diagnosticLogging)
            Divider()
            SliderRow(title: "Heartbeat interval", value: $model.heartbeatInterval, range: 0.25...2.0) {
                String(format: "%.2f s", $0)
            }
            SliderRow(title: "High latency", value: $model.highLatencyThreshold, range: 20...1000) {
                String(format: "%.0f ms", $0)
            }
            SliderRow(title: "Loss warning", value: $model.packetLossWarning, range: 1...50) {
                String(format: "%.0f%%", $0)
            }
            SliderRow(title: "Graph history", value: $model.graphHistoryDuration, range: 30...300) {
                String(format: "%.0f s", $0)
            }
            Label("Heartbeat loss measures diagnostic replies only. TCP still handles reliable delivery for input events.",
                  systemImage: "info.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct LatencyGraph: View {
    struct Point: Identifiable {
        let id: Int
        let position: CGPoint
        let high: Bool
    }

    struct Segment: Identifiable {
        let id: Int
        let points: [Point]
        let high: Bool
    }

    let samples: [LatencySample]
    let now: TimeInterval
    let duration: TimeInterval
    let threshold: Double
    @Environment(\.themePalette) private var palette

    private var upperBound: Double {
        let peak = samples.compactMap { $0.rttMs }.max() ?? 0
        return max(40, threshold * 1.4, peak * 1.15)
    }

    private func segments(size: CGSize) -> [Segment] {
        let start = now - duration
        var result: [Segment] = []
        var current: [Point] = []
        for (index, sample) in samples.enumerated() {
            guard sample.time >= start else { continue }
            guard let rtt = sample.rttMs else {
                if current.count > 1 {
                    result.append(Segment(id: result.count, points: current, high: current.contains { $0.high }))
                }
                current = []
                continue
            }
            let x = CGFloat((sample.time - start) / duration) * size.width
            let y = size.height - CGFloat(rtt / upperBound) * size.height
            current.append(Point(id: index, position: CGPoint(x: x, y: y), high: sample.high))
        }
        if current.count > 1 {
            result.append(Segment(id: result.count, points: current, high: current.contains { $0.high }))
        }
        return result
    }

    private func smoothPath(_ points: [Point]) -> Path {
        var path = Path()
        guard let first = points.first else { return path }
        path.move(to: first.position)
        if points.count == 2 {
            path.addLine(to: points[1].position)
            return path
        }
        var i = 1
        while i < points.count - 1 {
            let control = points[i].position
            let next = points[i + 1].position
            let mid = CGPoint(x: (control.x + next.x) / 2, y: (control.y + next.y) / 2)
            path.addQuadCurve(to: mid, control: control)
            i += 1
        }
        path.addLine(to: points[points.count - 1].position)
        return path
    }

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            let graphSegments = segments(size: size)
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 10, style: .continuous).fill(palette.inset)
                ForEach(1..<4) { i in
                    let y = size.height * CGFloat(i) / 4
                    Path { path in
                        path.move(to: CGPoint(x: 0, y: y))
                        path.addLine(to: CGPoint(x: size.width, y: y))
                    }
                    .stroke(palette.panelBorder, lineWidth: 0.5)
                }
                let thresholdY = size.height - CGFloat(threshold / upperBound) * size.height
                Path { path in
                    path.move(to: CGPoint(x: 0, y: thresholdY))
                    path.addLine(to: CGPoint(x: size.width, y: thresholdY))
                }
                .stroke(Color.orange.opacity(0.35), style: StrokeStyle(lineWidth: 1, lineCap: .butt, dash: [4, 4]))
                ForEach(graphSegments) { segment in
                    smoothPath(segment.points)
                        .stroke(segment.high ? Color.orange : palette.accent,
                                style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                }
                ForEach(graphSegments.flatMap { $0.points.filter { $0.high } }) { point in
                    Circle().fill(Color.orange).frame(width: 4, height: 4)
                        .position(point.position)
                }
                if graphSegments.isEmpty {
                    Text("Waiting for latency measurements…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }
}
