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

    // Sound
    @Published var audioDirection = prefs.audioDirection {
        didSet {
            guard audioDirection != oldValue else { return }
            prefs.audioDirection = audioDirection
            if audioDirection != .off { prefs.audioLastDirection = audioDirection }
            gApp?.restartAudio()
        }
    }
    @Published var audioMuteSource = prefs.audioMuteSource {
        didSet { prefs.audioMuteSource = audioMuteSource; gApp?.restartAudio() }
    }
    @Published private(set) var audioStatus = AudioStatus()
    @Published private(set) var audioStats = AudioBridgeStats()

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
    func updateAudio(status: AudioStatus) { update(\.audioStatus, status) }
    func updateAudio(stats: AudioBridgeStats) { update(\.audioStats, stats) }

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
    func openAudioRecording() { gApp.openPane("Privacy_AudioCapture") }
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
        if !ready { return "Grant Accessibility and Input Monitoring - forwarding unlocks automatically." }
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
    /// The three lights behind the glass, and how strong they are.
    let lights: [Color]
    let lightStrength: Double
    let panel: Color
    let panelBorder: Color
    let inset: Color
    let text: Color
    let secondaryText: Color
    let defaultAccent: Color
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

private func darkPalette(_ background: String, lights: [String], _ accent: String, secondaryAlpha: Double = 0.68) -> ThemePalette {
    return ThemePalette(background: Color(hex: background), lights: lights.map { Color(hex: $0) }, lightStrength: 0.84,
                        panel: .white.opacity(0.07), panelBorder: .white.opacity(0.12), inset: .white.opacity(0.09),
                        text: .white, secondaryText: .white.opacity(secondaryAlpha),
                        defaultAccent: Color(hex: accent), accent: Color(hex: accent))
}

private func lightPalette(_ background: String, lights: [String], _ text: String, _ secondary: String,
                          _ accent: String) -> ThemePalette {
    return ThemePalette(background: Color(hex: background), lights: lights.map { Color(hex: $0) }, lightStrength: 0.56,
                        panel: .white.opacity(0.86), panelBorder: .black.opacity(0.09), inset: .black.opacity(0.055),
                        text: Color(hex: text), secondaryText: Color(hex: secondary),
                        defaultAccent: Color(hex: accent), accent: Color(hex: accent))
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
                ? darkPalette("#070A12", lights: ["#2F6BFF", "#6D3BF0", "#0F9BD7"], "#5E9BFF")
                : lightPalette("#EEF2F8", lights: ["#2F6BFF", "#6D3BF0", "#0F9BD7"], "#111827", "#5A6474", "#1252D1")
        case .obsidian:
            return appearance == .dark
                ? darkPalette("#111214", lights: ["#6B7688", "#474F5E", "#8A8D9A"], "#B8C0CC")
                : lightPalette("#F2F2F4", lights: ["#6B7688", "#474F5E", "#8A8D9A"], "#1D1D1F", "#6E6E73", "#585F6A")
        case .aurora:
            return appearance == .dark
                ? darkPalette("#090714", lights: ["#8B5CF6", "#0FB5C9", "#D946A8"], "#A78BFA")
                : lightPalette("#F4F1FB", lights: ["#8B5CF6", "#0FB5C9", "#D946A8"], "#241B3A", "#6C6280", "#6E25EB")
        case .ocean:
            return appearance == .dark
                ? darkPalette("#04121F", lights: ["#0EA5C6", "#2456E0", "#10B79A"], "#34C6D9")
                : lightPalette("#EEF8FA", lights: ["#0EA5C6", "#2456E0", "#10B79A"], "#0B2A38", "#4E7382", "#0A697B")
        case .emerald:
            return appearance == .dark
                ? darkPalette("#05140F", lights: ["#10B070", "#0B8F9A", "#84B52E"], "#34D399")
                : lightPalette("#EFF8F3", lights: ["#10B070", "#0B8F9A", "#84B52E"], "#0C2A1E", "#527565", "#056D3F")
        case .sunset:
            return appearance == .dark
                ? darkPalette("#170C14", lights: ["#F0517A", "#F08A2C", "#8B3FD9"], "#FB7185")
                : lightPalette("#FDF3EE", lights: ["#F0517A", "#F08A2C", "#8B3FD9"], "#3B1D2B", "#8A6474", "#B6173A")
        case .sakura:
            return appearance == .dark
                ? darkPalette("#170915", lights: ["#EC4899", "#8B5CF6", "#FB7E9C"], "#F472B6")
                : lightPalette("#FDF1F7", lights: ["#EC4899", "#8B5CF6", "#FB7E9C"], "#3A1430", "#80566F", "#AD216D")
        case .amber:
            return appearance == .dark
                ? darkPalette("#120D05", lights: ["#E69A10", "#C2480C", "#A8841A"], "#F5B83D")
                : lightPalette("#FBF6EA", lights: ["#E69A10", "#C2480C", "#A8841A"], "#2E2208", "#70603A", "#855609")
        case .mocha:
            return appearance == .dark
                ? darkPalette("#1C1512", lights: ["#B0764C", "#84434F", "#C79A5B"], "#DDB08A")
                : lightPalette("#F6F0EA", lights: ["#B0764C", "#84434F", "#C79A5B"], "#2F211A", "#705D51", "#84502D")
        case .nordic:
            return appearance == .dark
                ? darkPalette("#242933", lights: ["#5E9CC0", "#5E81AC", "#6FA39A"], "#88C0D0", secondaryAlpha: 0.72)
                : lightPalette("#ECEFF4", lights: ["#5E9CC0", "#5E81AC", "#6FA39A"], "#2E3440", "#586377", "#375F84")
        case .snow:
            return appearance == .dark
                ? darkPalette("#1C1E22", lights: ["#4A8FE0", "#7E8BA8", "#5FB3D9"], "#64B5FF", secondaryAlpha: 0.70)
                : lightPalette("#F7F8FA", lights: ["#4A8FE0", "#7E8BA8", "#5FB3D9"], "#111827", "#5B6472", "#005EBE")
        case .classicMacOS:
            return ThemePalette(
                background: Color(nsColor: .windowBackgroundColor),
                lights: [Color(nsColor: .controlAccentColor), Color.gray, Color(nsColor: .controlAccentColor)],
                lightStrength: 0.30,
                panel: Color(nsColor: .controlBackgroundColor),
                panelBorder: Color(nsColor: .separatorColor),
                inset: Color.primary.opacity(0.07),
                text: Color(nsColor: .labelColor),
                secondaryText: Color(nsColor: .secondaryLabelColor),
                defaultAccent: Color(nsColor: .controlAccentColor),
                accent: Color(nsColor: .controlAccentColor)
            )
        }
    }
}

enum MainTab: Int, CaseIterable, Identifiable {
    // The numbers are saved in the preferences, so a new tab gets a new number. `Sidebar` decides the order on screen.
    case connect = 0, keyboard = 1, trackpad = 2, clipboard = 3, displays = 7, sound = 8, appearance = 4, more = 5, diagnostics = 6
    var id: Int { rawValue }
    var title: String {
        switch self {
        case .connect: return "Home"
        case .keyboard: return "Keyboard"
        case .trackpad: return "Trackpad"
        case .clipboard: return "Clipboard"
        case .displays: return "Display"
        case .sound: return "Sound"
        case .appearance: return "Appearance"
        case .more: return "Permissions"
        case .diagnostics: return "Network"
        }
    }
    var symbol: String {
        switch self {
        case .connect: return "house.fill"
        case .keyboard: return "keyboard.fill"
        case .trackpad: return "hand.point.up.left.fill"
        case .clipboard: return "doc.on.clipboard.fill"
        case .displays: return "display"
        case .sound: return "speaker.wave.2.fill"
        case .appearance: return "paintbrush.fill"
        case .more: return "lock.shield.fill"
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

// MARK: - Surfaces

enum Theme {
    static let radius: CGFloat = 20
    static let compactRadius: CGFloat = 12
    static let sidebarWidth: CGFloat = 212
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
        guard let c = usingColorSpace(.sRGB) else { return "#5E9BFF" }
        return String(format: "#%02X%02X%02X", Int((c.redComponent * 255).rounded()), Int((c.greenComponent * 255).rounded()),
                      Int((c.blueComponent * 255).rounded()))
    }
}

/// What every panel stands on. With Liquid Glass it is the bare system glass: anything painted over it (a fill, a tint,
/// a gradient) turns it into a grey plate, and glass on top of glass does the same. So panels get this, and the
/// things inside them get `palette.inset`.
struct PanelSurface: View {
    @Environment(\.themePalette) private var palette
    @Environment(\.liquidGlassEnabled) private var glassEnabled
    var radius: CGFloat = Theme.radius

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        if !glassEnabled {
            shape.fill(palette.panel).overlay(shape.strokeBorder(palette.panelBorder, lineWidth: 1))
        } else if #available(macOS 26.0, *) {
            Color.clear.glassEffect(.regular, in: shape)
                .overlay(shape.strokeBorder(rim, lineWidth: 1))
        } else {
            shape.fill(.ultraThinMaterial).overlay(shape.strokeBorder(rim, lineWidth: 1))
        }
    }

    /// Light caught by the edge of the glass.
    private var rim: LinearGradient {
        LinearGradient(colors: [.white.opacity(0.34), .white.opacity(0.06), .white.opacity(0.04), .white.opacity(0.24)],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
    }
}

/// Soft lights in the theme's colours. Glass has nothing to show without them.
struct Backdrop: View {
    let palette: ThemePalette
    let strength: Double

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height, d = max(w, h)
            ZStack {
                light(palette.lights[0], x: w * 0.86, y: h * 0.10, d: d * 0.92)
                light(palette.lights[1], x: w * 0.10, y: h * 0.42, d: d * 0.80)
                light(palette.lights[2], x: w * 0.68, y: h * 1.00, d: d * 0.84)
            }
        }
    }

    private func light(_ color: Color, x: CGFloat, y: CGFloat, d: CGFloat) -> some View {
        RadialGradient(colors: [color.opacity(strength), color.opacity(strength * 0.62), color.opacity(0)],
                       center: .center, startRadius: 0, endRadius: d / 2)
            .frame(width: d, height: d)
            .position(x: x, y: y)
    }
}

struct AppBackground: View {
    @Environment(\.themePalette) private var palette
    @Environment(\.liquidGlassEnabled) private var glassEnabled

    var body: some View {
        ZStack {
            palette.background
            if glassEnabled { Backdrop(palette: palette, strength: palette.lightStrength) }
        }
        .clipped()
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

    private var tab: MainTab { MainTab(rawValue: model.selectedTab) ?? .connect }

    var body: some View {
        HStack(spacing: 0) {
            Sidebar(model: model, tab: tab)
                .frame(width: Theme.sidebarWidth)
                .padding(8)
            ScrollView {
                page
                    .padding(.leading, 16)
                    .padding(.trailing, 24)
                    .padding(.top, 26)
                    .padding(.bottom, 24)
                    .frame(maxWidth: 860)
                    .frame(maxWidth: .infinity)
            }
            .id(tab)  // every page starts at its top
        }
        .ignoresSafeArea()
        .background(AppBackground())
        .toggleStyle(AccentSwitchStyle())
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

    @ViewBuilder private var page: some View {
        switch tab {
        case .connect: HomePage(model: model)
        case .keyboard: KeyboardPage(model: model)
        case .trackpad: TrackpadPage(model: model)
        case .clipboard: ClipboardPage(model: model)
        case .displays: DisplayPage(model: model)
        case .sound: SoundPage(model: model)
        case .appearance: AppearancePage(model: model)
        case .diagnostics: NetworkPage(model: model)
        case .more: PermissionsPage(model: model)
        }
    }
}

/// Navigation on top; the state of the bridge and the start / stop button at the bottom, visible on every page.
struct Sidebar: View {
    @ObservedObject var model: AppModel
    let tab: MainTab
    @Environment(\.themePalette) private var palette
    @Namespace private var selection

    private static let groups: [(title: String?, tabs: [MainTab])] = [
        (nil, [.connect]),
        ("Control", [.keyboard, .trackpad]),
        ("Share", [.clipboard, .displays, .sound]),
        ("App", [.appearance, .diagnostics, .more]),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(Array(Sidebar.groups.enumerated()), id: \.offset) { _, group in
                    if let title = group.title {
                        Text(title)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(palette.secondaryText)
                            .padding(.leading, 10)
                            .padding(.top, 14)
                            .padding(.bottom, 3)
                    }
                    ForEach(group.tabs) { row($0) }
                }
            }
            Spacer(minLength: 12)
            footer
        }
        .padding(.horizontal, 10)
        .padding(.top, 44)  // the window buttons are here
        .padding(.bottom, 12)
        .frame(maxHeight: .infinity)
        .background(PanelSurface(radius: 18))
    }

    private func row(_ t: MainTab) -> some View {
        let selected = t == tab
        return Button {
            withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) { model.selectedTab = t.rawValue }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: t.symbol)
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: 20)
                Text(t.title).font(.system(size: 13, weight: selected ? .semibold : .medium))
                Spacer(minLength: 0)
                if t == .more && !model.ready {
                    Circle().fill(Color.red).frame(width: 7, height: 7)
                        .accessibilityLabel("Action needed")
                }
            }
            .foregroundColor(selected ? palette.onAccent : palette.text)
            .padding(.horizontal, 10)
            .frame(height: 32)
            .background(
                ZStack {
                    if selected {
                        RoundedRectangle(cornerRadius: 10, style: .continuous).fill(palette.accent)
                            .matchedGeometryEffect(id: "selection", in: selection)
                    }
                }
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                PulsingDot(color: model.statusColor, pulsing: model.link == .connecting, size: 8)
                Text(model.statusText)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if tab != .connect {
                ForwardButton(model: model, height: 34)
                Text("\(model.hotkey.display) from any app")
                    .font(.system(size: 11))
                    .foregroundColor(palette.secondaryText)
                    .frame(maxWidth: .infinity)
            }
        }
        .padding(.horizontal, 4)
    }
}

/// Start / stop, or connect when there is no connection to forward over.
struct ForwardButton: View {
    @ObservedObject var model: AppModel
    var height: CGFloat = 44
    @Environment(\.themePalette) private var palette

    var body: some View {
        if model.linkWanted || model.forwarding {
            Button(action: model.toggleForwarding) {
                Label(model.forwarding ? "Stop Forwarding" : "Start Forwarding",
                      systemImage: model.forwarding ? "stop.fill" : "play.fill")
            }
            .buttonStyle(FilledButtonStyle(tint: model.forwarding ? .red : palette.accent,
                                           foreground: model.forwarding ? .white : palette.onAccent, height: height))
            .disabled(!model.canForward)
            .help("Same as the emergency hotkey \(model.hotkey.display)")
        } else {
            Button(action: model.connect) { Label("Connect", systemImage: "link") }
                .buttonStyle(FilledButtonStyle(tint: palette.accent, foreground: palette.onAccent, height: height))
        }
    }
}

// MARK: - Building blocks

/// A page: a large title, what it is about, an optional master switch, and panels.
struct Page<Accessory: View, Content: View>: View {
    let title: String
    let subtitle: String
    let accessory: Accessory
    let content: Content
    @Environment(\.themePalette) private var palette

    init(_ title: String, subtitle: String, @ViewBuilder accessory: () -> Accessory, @ViewBuilder content: () -> Content) {
        self.title = title
        self.subtitle = subtitle
        self.accessory = accessory()
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.system(size: 28, weight: .bold))
                        .accessibilityAddTraits(.isHeader)
                    Text(subtitle)
                        .font(.system(size: 13))
                        .foregroundColor(palette.text.opacity(0.78))
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                accessory
            }
            .padding(.horizontal, 4)
            .padding(.bottom, 6)
            content
        }
    }
}

extension Page where Accessory == EmptyView {
    init(_ title: String, subtitle: String, @ViewBuilder content: () -> Content) {
        self.init(title, subtitle: subtitle, accessory: { EmptyView() }, content: content)
    }
}

/// A group of related settings on one surface.
struct Panel<Accessory: View, Content: View>: View {
    let title: String?
    let accessory: Accessory
    let content: Content

    init(_ title: String?, @ViewBuilder accessory: () -> Accessory, @ViewBuilder content: () -> Content) {
        self.title = title
        self.accessory = accessory()
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let title = title {
                HStack(spacing: 10) {
                    Text(title).font(.system(size: 15, weight: .semibold))
                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 8)
                    accessory
                }
            }
            content
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(PanelSurface())
    }
}

extension Panel where Accessory == EmptyView {
    init(_ title: String? = nil, @ViewBuilder content: () -> Content) {
        self.init(title, accessory: { EmptyView() }, content: content)
    }
}

/// A label on the left, a control on the right, an optional explanation underneath the label.
struct SettingRow<Control: View>: View {
    let title: String
    let detail: String?
    let control: Control
    @Environment(\.themePalette) private var palette

    init(_ title: String, detail: String? = nil, @ViewBuilder control: () -> Control) {
        self.title = title
        self.detail = detail
        self.control = control()
    }

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13))
                if let d = detail {
                    Text(d).font(.system(size: 11)).foregroundColor(palette.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            control
        }
        .frame(minHeight: 28)
    }
}

struct SwitchRow: View {
    let title: String
    var detail: String?
    @Binding var isOn: Bool

    var body: some View {
        SettingRow(title, detail: detail) {
            Toggle(title, isOn: $isOn).labelsHidden()
        }
    }
}

/// A slider in the theme's accent (the system one always uses the accent from System Settings).
struct AccentSlider: NSViewRepresentable {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    @Environment(\.themePalette) private var palette
    @Environment(\.isEnabled) private var isEnabled

    func makeNSView(context: Context) -> SliderView { SliderView() }

    func updateNSView(_ v: SliderView, context: Context) {
        v.onChange = { value = $0 }
        v.range = range
        v.value = value
        v.isEnabled = isEnabled
        v.fill = NSColor(palette.accent)
        v.track = NSColor(palette.text).withAlphaComponent(0.18)
        v.setAccessibilityLabel(title)
        v.needsDisplay = true
    }
}

/// An AppKit view and not a SwiftUI drag gesture: the window moves by its background, and only an NSView can refuse that.
final class SliderView: NSView {
    var onChange: ((Double) -> Void)?
    var range: ClosedRange<Double> = 0...1
    var value = 0.0
    var isEnabled = true
    var fill = NSColor.controlAccentColor
    var track = NSColor.gray
    private var grab: CGFloat = 0  // where the knob was taken, so that it does not jump
    private let knob = NSSize(width: 26, height: 18)

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 22) }
    override var mouseDownCanMoveWindow: Bool { false }
    override var acceptsFirstResponder: Bool { isEnabled && NSApp.isFullKeyboardAccessEnabled }
    override var focusRingMaskBounds: NSRect { knobRect }
    override func drawFocusRingMask() { NSBezierPath(roundedRect: knobRect, xRadius: 9, yRadius: 9).fill() }

    private var knobRect: NSRect {
        let part = CGFloat((min(max(value, range.lowerBound), range.upperBound) - range.lowerBound) / (range.upperBound - range.lowerBound))
        return NSRect(x: (bounds.width - knob.width) * part, y: (bounds.height - knob.height) / 2, width: knob.width, height: knob.height)
    }

    override func draw(_ dirtyRect: NSRect) {
        let k = knobRect
        let line = NSRect(x: 2, y: bounds.midY - 3, width: bounds.width - 4, height: 6)
        track.setFill()
        NSBezierPath(roundedRect: line, xRadius: 3, yRadius: 3).fill()
        fill.setFill()
        NSBezierPath(roundedRect: NSRect(x: line.minX, y: line.minY, width: k.midX - line.minX, height: line.height), xRadius: 3, yRadius: 3).fill()
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.28)
        shadow.shadowBlurRadius = 2
        shadow.shadowOffset = NSSize(width: 0, height: -0.5)
        shadow.set()
        NSColor.white.setFill()
        NSBezierPath(roundedRect: k.insetBy(dx: 1, dy: 1), xRadius: 8, yRadius: 8).fill()
        NSGraphicsContext.restoreGraphicsState()
    }

    private func set(_ v: Double) {
        let v = min(max(v, range.lowerBound), range.upperBound)
        guard isEnabled, v != value else { return }
        value = v
        needsDisplay = true
        noteFocusRingMaskChanged()
        onChange?(v)
        NSAccessibility.post(element: self, notification: .valueChanged)
    }

    private func move(to x: CGFloat) {
        let part = Double((x - grab - knob.width / 2) / max(1, bounds.width - knob.width))
        set(range.lowerBound + part * (range.upperBound - range.lowerBound))
    }

    override func mouseDown(with event: NSEvent) {
        let x = convert(event.locationInWindow, from: nil).x, k = knobRect
        grab = k.minX <= x && x <= k.maxX ? x - k.midX : 0
        move(to: x)
    }

    override func mouseDragged(with event: NSEvent) { move(to: convert(event.locationInWindow, from: nil).x) }

    private var step: Double { (range.upperBound - range.lowerBound) / 27 }  // 0.1 for the speeds

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 123, 125: set(value - step)  // left, down
        case 124, 126: set(value + step)  // right, up
        default: super.keyDown(with: event)
        }
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .slider }
    override func isAccessibilityEnabled() -> Bool { isEnabled }
    override func accessibilityValue() -> Any? { NSNumber(value: value) }
    override func accessibilityMinValue() -> Any? { NSNumber(value: range.lowerBound) }
    override func accessibilityMaxValue() -> Any? { NSNumber(value: range.upperBound) }
    override func accessibilityPerformIncrement() -> Bool { set(value + step); return true }
    override func accessibilityPerformDecrement() -> Bool { set(value - step); return true }
}

struct SliderRow: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let format: (Double) -> String

    var body: some View {
        HStack(spacing: 14) {
            Text(title).font(.system(size: 13)).frame(width: 130, alignment: .leading)
            AccentSlider(title: title, value: $value, range: range)
            Text(format(value))
                .font(.system(size: 12, weight: .medium).monospacedDigit())
                .frame(width: 56, alignment: .trailing)
        }
        .frame(minHeight: 28)
    }
}

/// Small print under the settings it belongs to.
struct Footnote: View {
    let text: String
    var symbol = "info.circle"
    var color: Color?
    @Environment(\.themePalette) private var palette

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Image(systemName: symbol)
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
        .font(.system(size: 11))
        .foregroundColor(color ?? palette.secondaryText)
    }
}

/// A switch in the theme's accent (the system one always uses the accent from System Settings).
/// It never draws its label: `SettingRow` or the page title already shows it; VoiceOver still reads it.
struct AccentSwitchStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View { Switch(configuration: configuration) }

    private struct Switch: View {
        let configuration: ToggleStyleConfiguration
        @Environment(\.themePalette) private var palette
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            Button { configuration.isOn.toggle() } label: {
                Capsule()
                    .fill(configuration.isOn ? palette.accent : palette.text.opacity(0.20))
                    .overlay(Capsule().strokeBorder(palette.text.opacity(configuration.isOn ? 0 : 0.14)))
                    .frame(width: 40, height: 23)
                    .overlay(
                        Circle()
                            .fill(configuration.isOn ? palette.onAccent : .white)
                            .shadow(color: .black.opacity(0.22), radius: 1.5, x: 0, y: 1)
                            .padding(3),
                        alignment: configuration.isOn ? .trailing : .leading)
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .opacity(isEnabled ? 1 : 0.5)
            .animation(.spring(response: 0.26, dampingFraction: 0.8), value: configuration.isOn)
            .accessibilityRepresentation {
                Toggle(isOn: configuration.$isOn) { configuration.label }.toggleStyle(.switch)
            }
        }
    }
}

/// The main action of a page: filled with the accent, full width.
struct FilledButtonStyle: ButtonStyle {
    var tint: Color
    var foreground: Color = .white
    var height: CGFloat = 44

    func makeBody(configuration: Configuration) -> some View {
        Filled(configuration: configuration, tint: tint, foreground: foreground, height: height)
    }

    private struct Filled: View {
        let configuration: ButtonStyleConfiguration
        let tint: Color
        let foreground: Color
        let height: CGFloat
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.themePalette) private var palette

        var body: some View {
            configuration.label
                .font(.system(size: height > 38 ? 14 : 13, weight: .semibold))
                .foregroundColor(isEnabled ? foreground : palette.secondaryText)
                .padding(.horizontal, 14)
                .frame(maxWidth: .infinity)
                .frame(height: height)
                .background(Capsule().fill(isEnabled ? tint : palette.text.opacity(0.12)))
                .brightness(configuration.isPressed ? -0.07 : 0)
                .scaleEffect(configuration.isPressed ? 0.98 : 1)
                .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
                .contentShape(Capsule())
        }
    }
}

/// Every other button.
struct SoftButtonStyle: ButtonStyle {
    var height: CGFloat = 28

    func makeBody(configuration: Configuration) -> some View { Soft(configuration: configuration, height: height) }

    private struct Soft: View {
        let configuration: ButtonStyleConfiguration
        let height: CGFloat
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.themePalette) private var palette
        @State private var hovering = false

        var body: some View {
            configuration.label
                .font(.system(size: height > 38 ? 14 : 12, weight: .medium))
                .foregroundColor(palette.text)
                .padding(.horizontal, height > 38 ? 20 : 12)
                .frame(height: height)
                .background(Capsule().fill(palette.text.opacity(configuration.isPressed ? 0.24 : hovering ? 0.17 : 0.11)))
                .opacity(isEnabled ? 1 : 0.45)
                .contentShape(Capsule())
                .onHover { hovering = $0 }
        }
    }
}

/// Text fields: a plain field on an inset surface.
struct FieldSurface: ViewModifier {
    @Environment(\.themePalette) private var palette

    func body(content: Content) -> some View {
        content
            .textFieldStyle(.plain)
            .font(.system(size: 13))
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(palette.inset))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(palette.panelBorder))
    }
}

/// One choice out of a few, like a segmented control.
struct ChoiceBar<Value: Hashable>: View {
    let options: [(value: Value, title: String, symbol: String?)]
    @Binding var selection: Value
    @Environment(\.themePalette) private var palette

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.value) { o in
                let on = o.value == selection
                Button { selection = o.value } label: {
                    HStack(spacing: 6) {
                        if let s = o.symbol { Image(systemName: s) }
                        Text(o.title)
                    }
                    .font(.system(size: 12, weight: on ? .semibold : .medium))
                    .foregroundColor(on ? palette.onAccent : palette.text)
                    .padding(.horizontal, 12)
                    .frame(height: 26)
                    .background(Capsule().fill(on ? palette.accent : Color.clear))
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .padding(3)
        .background(Capsule().fill(palette.inset))
        .animation(.easeOut(duration: 0.16), value: selection)
    }
}

/// Coloured dot and a short word.
struct StatusBadge: View {
    let text: String
    let color: Color

    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(text).font(.system(size: 12, weight: .medium))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(Capsule().fill(color.opacity(0.18)))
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

struct MetricTile: View {
    let title: String
    let value: String
    var color: Color?
    @Environment(\.themePalette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.system(size: 11)).foregroundColor(palette.secondaryText)
            HStack(spacing: 7) {
                if let c = color { Circle().fill(c).frame(width: 8, height: 8) }
                Text(value)
                    .font(.system(size: 18, weight: .semibold).monospacedDigit())
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(RoundedRectangle(cornerRadius: Theme.compactRadius, style: .continuous).fill(palette.inset))
    }
}

// MARK: - Home

struct HomePage: View {
    @ObservedObject var model: AppModel
    @Environment(\.themePalette) private var palette

    var body: some View {
        VStack(spacing: 14) {
            BridgePanel(model: model)
            if !model.ready { PermissionsNotice(model: model) }
            QuickTiles(model: model)
            ConnectionPanel(model: model)
        }
    }
}

/// The two computers, the line between them, what is going on, and the main action.
struct BridgePanel: View {
    @ObservedObject var model: AppModel
    @Environment(\.themePalette) private var palette

    /// The Mac's name from System Settings -> Sharing (Host.current() can block on DNS, this does not).
    private static let macName: String = (SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? "This Mac"

    var body: some View {
        VStack(spacing: 22) {
            HStack(alignment: .top, spacing: 0) {
                DeviceTile(symbol: "laptopcomputer", title: "This Mac", subtitle: BridgePanel.macName, lit: !model.forwarding)
                LinkTrack(state: model.link, forwarding: model.forwarding, clipboard: model.clipActive)
                    .frame(height: DeviceTile.side)
                DeviceTile(symbol: "desktopcomputer", title: "Windows PC",
                           subtitle: model.host.isEmpty ? "No address yet" : model.host, lit: model.forwarding)
            }

            VStack(spacing: 5) {
                Text(headline)
                    .font(.system(size: 22, weight: .bold))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                Text(model.forwardHint)
                    .font(.system(size: 13))
                    .foregroundColor(palette.secondaryText)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .animation(.easeInOut(duration: 0.2), value: headline)

            HStack(spacing: 10) {
                ForwardButton(model: model).frame(width: 230)
                if model.linkWanted {
                    Button("Disconnect", action: model.toggleConnection).buttonStyle(SoftButtonStyle(height: 44))
                }
            }
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 26)
        .frame(maxWidth: .infinity)
        .background(PanelSurface(radius: 28))
        .animation(.easeInOut(duration: 0.3), value: model.forwarding)
        .animation(.easeInOut(duration: 0.3), value: model.link)
    }

    private var headline: String {
        if model.forwarding { return "You are controlling Windows" }
        switch model.link {
        case .connected: return "Ready to control Windows"
        default: return model.statusText
        }
    }
}

struct DeviceTile: View {
    static let side: CGFloat = 92
    let symbol: String
    let title: String
    let subtitle: String
    let lit: Bool  // the computer that has the keyboard right now
    @Environment(\.themePalette) private var palette

    var body: some View {
        VStack(spacing: 4) {
            RoundedRectangle(cornerRadius: 26, style: .continuous)
                .fill(lit ? palette.accent : palette.inset)
                .frame(width: DeviceTile.side, height: DeviceTile.side)
                .overlay(Image(systemName: symbol)
                    .font(.system(size: 38, weight: .regular))
                    .foregroundColor(lit ? palette.onAccent : palette.text))
                .padding(.bottom, 6)
            Text(title).font(.system(size: 13, weight: .semibold))
            Text(subtitle)
                .font(.system(size: 11))
                .foregroundColor(palette.secondaryText)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .frame(width: 150)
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
        case .idle: return palette.secondaryText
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
                    .fill(palette.background)
                    .overlay(Circle().fill(color.opacity(0.22)))
                    .overlay(Circle().strokeBorder(color.opacity(0.7), lineWidth: 1.5))
                    .frame(width: 34, height: 34)
                    .overlay(Image(systemName: badgeSymbol)
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(color))
            }
        }
        .frame(minWidth: 80, maxWidth: .infinity)
        .animation(.easeInOut(duration: 0.3), value: badgeSymbol)
    }
}

struct PermissionsNotice: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Panel {
            HStack(spacing: 14) {
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 20)).foregroundColor(.orange)
                SettingRow("macOS has not allowed keyboard forwarding yet",
                           detail: "Turn on Accessibility and Input Monitoring for MacKeyBridge.") {
                    Button("Fix…") { model.selectedTab = MainTab.more.rawValue }.buttonStyle(SoftButtonStyle())
                }
            }
        }
    }
}

/// What goes to Windows besides the keyboard. A click switches it, the dot lights up while something is being sent.
struct QuickTiles: View {
    @ObservedObject var model: AppModel

    var body: some View {
        HStack(spacing: 14) {
            QuickTile(symbol: "hand.point.up.left.fill", title: "Trackpad", on: model.forwardMouse, active: model.pointerActive,
                      detail: model.forwardMouse ? "Goes to Windows" : "Stays on the Mac") { model.forwardMouse.toggle() }
            QuickTile(symbol: "doc.on.clipboard.fill", title: "Clipboard", on: model.clipboardSync, active: model.clipActive,
                      detail: model.clipDetail) { model.clipboardSync.toggle() }
            QuickTile(symbol: "display", title: "Display", on: model.displayEnabled,
                      active: model.displayStatus.state == .streaming, detail: displayDetail) { model.displayEnabled.toggle() }
            QuickTile(symbol: "speaker.wave.2.fill", title: "Sound", on: model.audioDirection != .off, active: model.audioStats.sounding,
                      detail: soundDetail) {
                model.audioDirection = model.audioDirection == .off ? prefs.audioLastDirection : .off
            }
        }
    }

    private var soundDetail: String {
        if model.audioDirection == .off { return "Off" }
        if model.audioStatus.state == .error { return "Needs attention" }
        return model.audioDirection == .fromWindows ? "PC → Mac" : "Mac → PC"
    }

    private var displayDetail: String {
        if !model.displayEnabled { return "Off" }
        switch model.displayStatus.state {
        case .off: return model.connected ? "Waiting…" : "Starts after connecting"
        case .starting: return "Starting…"
        case .streaming: return "\(Int(model.displayViewerStats.fps.rounded())) fps"
        case .error: return "Needs attention"
        }
    }
}

struct QuickTile: View {
    let symbol: String
    let title: String
    let on: Bool
    let active: Bool
    let detail: String
    let action: () -> Void
    @Environment(\.themePalette) private var palette

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Image(systemName: symbol)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(on ? palette.onAccent : palette.secondaryText)
                        .frame(width: 38, height: 38)
                        .background(Circle().fill(on ? palette.accent : palette.inset))
                    Spacer()
                    Circle().fill(active ? Color.green : Color.clear).frame(width: 8, height: 8)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.system(size: 14, weight: .semibold))
                    Text(detail).font(.system(size: 11)).foregroundColor(palette.secondaryText).lineLimit(1)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(PanelSurface())
            .contentShape(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous))
        }
        .buttonStyle(.plain)
        .animation(.easeInOut(duration: 0.2), value: on)
        .animation(.easeOut(duration: 0.18), value: active)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(on ? "On, \(detail)" : "Off")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(.default, action)
    }
}

struct ConnectionPanel: View {
    @ObservedObject var model: AppModel
    @State private var showSecret = false
    @Environment(\.themePalette) private var palette

    var body: some View {
        Panel("Connection", accessory: {
            if model.connected { StatusBadge(text: "Protocol \(model.peerProtocol)", color: .green) }
        }) {
            HStack(alignment: .top, spacing: 12) {
                field("Windows IP") {
                    TextField("192.168.1.20", text: $model.host).onSubmit(connectIfIdle).modifier(FieldSurface())
                }
                field("Port") {
                    TextField("47800", text: $model.port).onSubmit(connectIfIdle).modifier(FieldSurface())
                }
                .frame(width: 84)
                field("Secret") {
                    HStack(spacing: 6) {
                        Group {
                            if showSecret {
                                TextField("From the Windows app", text: $model.secret)
                            } else {
                                SecureField("From the Windows app", text: $model.secret)
                            }
                        }
                        .onSubmit(connectIfIdle)
                        Button { showSecret.toggle() } label: { Image(systemName: showSecret ? "eye.slash" : "eye") }
                            .buttonStyle(.plain)
                            .foregroundColor(palette.secondaryText)
                            .help(showSecret ? "Hide the secret" : "Show the secret")
                    }
                    .modifier(FieldSurface())
                }
            }
            .disabled(model.linkWanted)
            .opacity(model.linkWanted ? 0.7 : 1)
            if model.connected && model.peerProtocol < 3 {
                Footnote(text: "Update the Windows app for clipboard sync.", symbol: "exclamationmark.triangle", color: .orange)
            }
            SwitchRow(title: "Connect automatically when MacKeyBridge opens", isOn: $model.autoConnect)
            Footnote(text: "Port and secret are shown in MacKeyBridge on Windows → Settings → Connection. Use the PC's home network address (192.168.x.x / 10.x.x.x), not a VPN address.")
        }
    }

    private func field<F: View>(_ title: String, @ViewBuilder _ content: () -> F) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.system(size: 11, weight: .medium)).foregroundColor(palette.secondaryText)
            content()
        }
    }

    private func connectIfIdle() {
        if !model.linkWanted { model.connect() }
    }
}

// MARK: - Keyboard

struct KeyboardPage: View {
    @ObservedObject var model: AppModel
    @Environment(\.themePalette) private var palette

    var body: some View {
        Page("Keyboard", subtitle: "Mac shortcuts are translated before they are sent to Windows.") {
            Panel {
                SettingRow("Emergency hotkey",
                           detail: "Starts and stops forwarding from any app. It always gives the Mac back.") {
                    HStack(spacing: 8) {
                        if model.recordingHotkey {
                            Text("Press keys…  Esc cancels")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundColor(palette.accent)
                                .padding(.horizontal, 12)
                                .frame(height: 28)
                                .background(Capsule().strokeBorder(palette.accent, lineWidth: 1.5))
                                .transition(.opacity)
                        } else {
                            KeyCaps(hotkey: model.hotkey).transition(.opacity)
                        }
                        Button(model.recordingHotkey ? "Cancel" : "Change…", action: model.changeHotkey)
                        Button("Reset", action: model.resetHotkey)
                            .disabled(model.recordingHotkey || model.hotkey == Hotkey())
                    }
                    .buttonStyle(SoftButtonStyle())
                    .disabled(model.forwarding)
                    .animation(.easeInOut(duration: 0.2), value: model.recordingHotkey)
                }
            }
            Panel("Shortcut translation", accessory: {
                Toggle("Shortcut translation", isOn: $model.shortcutMapping).labelsHidden()
                    .help("Translate macOS shortcuts before sending them to Windows")
            }) {
                VStack(spacing: 8) {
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
            }
            Panel("Good to know") {
                VStack(alignment: .leading, spacing: 9) {
                    HintLine(symbol: "command", text: "Press ⌘ alone → Windows key. ⌘+letter → Ctrl+letter (copy, paste, undo ...).")
                    HintLine(symbol: "option", text: "⌥⌘+key → Windows key + key (⌥⌘E = Explorer, ⌥⌘R = Run, ⌥⌘L = Lock).")
                    HintLine(symbol: "globe", text: "Tap Fn to switch the Windows keyboard layout.")
                    HintLine(symbol: "keyboard", text: "Left ⌘ works as Ctrl, right ⌘ as the Windows key - change the key map in the Windows app.")
                    HintLine(symbol: "speaker.wave.2", text: "Volume and media keys are forwarded too; brightness stays on the Mac.")
                    HintLine(symbol: "lock", text: "⌘⇧Esc, ⌘Space and ⌘Q stay on this Mac; Caps Lock is never remapped.")
                }
            }
        }
    }
}

struct HintLine: View {
    let symbol: String
    let text: String
    @Environment(\.themePalette) private var palette

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: symbol).foregroundColor(palette.accent).frame(width: 18)
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
        .font(.system(size: 12))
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
                    .font(.system(size: 13, weight: .medium))
                    .frame(minWidth: 28, minHeight: 28)
                    .padding(.horizontal, cap.count > 1 ? 7 : 0)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(palette.inset))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(palette.panelBorder))
            }
        }
    }
}

// MARK: - Trackpad

struct TrackpadPage: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Page("Trackpad",
             subtitle: model.forwardMouse
                ? "While forwarding, pointer, clicks, drag and scrolling go to Windows and the Mac cursor stays frozen."
                : "Only the keyboard is forwarded - the trackpad keeps controlling this Mac.",
             accessory: {
                 Toggle("Forward the trackpad", isOn: $model.forwardMouse).labelsHidden()
                     .help("Forward the trackpad / mouse too")
             }) {
            Group {
                Panel("Pointer and scrolling") {
                    VStack(spacing: 8) {
                        SliderRow(title: "Pointer speed", value: $model.pointerSpeed, range: 0.3...3.0) { String(format: "%.1f×", $0) }
                        SliderRow(title: "Scroll speed", value: $model.scrollSpeed, range: 0.3...3.0) { String(format: "%.1f×", $0) }
                        SwitchRow(title: "Invert vertical scrolling", isOn: $model.invertV)
                        SwitchRow(title: "Invert horizontal scrolling", isOn: $model.invertH)
                    }
                }
                Panel("Swipe to change slides and pages", accessory: {
                    Toggle("Swipe to change slides and pages", isOn: $model.swipeNav).labelsHidden()
                }) {
                    Footnote(text: "Two fingers left → right = previous, right → left = next. Vertical scrolling is not affected.",
                             symbol: "hand.draw")
                    VStack(spacing: 8) {
                        SliderRow(title: "Swipe distance", value: $model.swipeThreshold, range: 30...300) { String(format: "%.0f", $0) }
                        SettingRow("Swipe sends") {
                            ChoiceBar(options: [(0, "Arrow keys", nil), (1, "Page Up / Down", nil), (2, "Mouse Back / Forward", nil)],
                                      selection: $model.swipeKeys)
                        }
                        SwitchRow(title: "Reverse swipe direction", isOn: $model.swipeReverse)
                    }
                    .disabled(!model.swipeNav)
                    .opacity(model.swipeNav ? 1 : 0.5)
                }
            }
            .disabled(!model.forwardMouse)
            .opacity(model.forwardMouse ? 1 : 0.55)
            .animation(.easeInOut(duration: 0.2), value: model.forwardMouse)
            .animation(.easeInOut(duration: 0.2), value: model.swipeNav)
        }
    }
}

// MARK: - Display

struct DisplayPage: View {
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
        case .off: return .gray
        case .starting: return .orange
        case .streaming: return .green
        case .error: return .red
        }
    }

    var body: some View {
        Page("Display", subtitle: "Windows gets a real extra monitor and this Mac shows it.", accessory: {
            Toggle("Virtual display", isOn: $model.displayEnabled).labelsHidden()
                .help("Show the Windows virtual monitor on this Mac")
        }) {
            if model.displayEnabled && model.displayStatus.state == .error {
                Panel {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.red)
                        Text(model.displayStatus.message)
                            .font(.system(size: 13, weight: .medium))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            } else if model.displayEnabled && model.link != .connected {
                Panel { Footnote(text: "Starts as soon as the PC is connected.") }
            }

            Panel("Stream", accessory: { StatusBadge(text: stateText, color: stateColor) }) {
                let s = model.displayStatus, v = model.displayViewerStats
                HStack(spacing: 10) {
                    MetricTile(title: "Windows monitor", value: s.width > 0 ? "\(s.width)×\(s.height)" : "—")
                    MetricTile(title: "Frame rate", value: "\(Int(v.fps.rounded())) fps")
                    MetricTile(title: "Bitrate", value: String(format: "%.1f Mbps", v.bitrateMbps))
                    MetricTile(title: "Encoding", value: "\(model.displayStats.encodeMs) ms")
                }
                HStack(spacing: 8) {
                    Footnote(text: (s.width > 0 ? "\(s.fps) Hz · " : "") + "\(v.status) · \(v.frames) frames · \(v.dropped) dropped",
                             symbol: "waveform")
                    Spacer()
                    Button("Reconnect") { gApp?.requestDisplayStart() }
                    Button("Disconnect") { model.displayEnabled = false }
                }
                .buttonStyle(SoftButtonStyle())
                .disabled(!model.displayEnabled)
            }

            Panel("Picture") {
                VStack(spacing: 8) {
                    SwitchRow(title: "Full-screen viewer", detail: "Opens in its own Space. Esc or closing the window ends the stream.",
                              isOn: $model.displayFullscreen)
                    SettingRow("Quality") {
                        ChoiceBar(options: DisplayQuality.allCases.map { ($0.rawValue, $0.title, nil) }, selection: $model.displayQuality)
                    }
                    SettingRow("Resolution offered to Windows") {
                        HStack(spacing: 6) {
                            number("Width", $model.displayWidth, 64)
                            Text("×")
                            number("Height", $model.displayHeight, 64)
                            Text("at")
                            number("Hz", $model.displayFps, 48)
                            Text("Hz")
                        }
                        .font(.system(size: 12))
                    }
                }
            }
            .disabled(!model.displayEnabled)
            .opacity(model.displayEnabled ? 1 : 0.55)

            Panel {
                Footnote(text: "Needs the Virtual Display Driver and the display helper on the PC (see README).", symbol: "desktopcomputer")
                Footnote(text: "Display streaming uses a separate UDP channel; large video packets never block keyboard, mouse or clipboard messages. Video is not encrypted - use a trusted local network.",
                         symbol: "lock.open")
            }
        }
    }

    private func number(_ title: String, _ value: Binding<Int>, _ width: CGFloat) -> some View {
        TextField(title, value: value, format: .number.grouping(.never))
            .multilineTextAlignment(.center)
            .modifier(FieldSurface())
            .frame(width: width)
    }
}

// MARK: - Sound

struct SoundPage: View {
    @ObservedObject var model: AppModel

    private var on: Bool { model.audioDirection != .off }

    private var badge: (text: String, color: Color) {
        guard on else { return ("Off", .gray) }
        switch model.audioStatus.state {
        case .off: return ("Not connected", .gray)
        case .starting: return ("Starting…", .orange)
        case .error: return ("Error", .red)
        case .running:
            if !model.audioStats.pcReachable { return ("No answer from the PC", .orange) }
            return model.audioStats.sounding ? ("Playing", .green) : ("Ready, no sound right now", .green)
        }
    }

    var body: some View {
        Page("Sound", subtitle: "Hear the PC on this Mac, or this Mac on the PC.") {
            if on && model.audioStatus.state == .error {
                Panel { Footnote(text: model.audioStatus.message, symbol: "exclamationmark.triangle.fill", color: .red) }
            } else if on && model.link != .connected {
                Panel { Footnote(text: "Starts as soon as the PC is connected.") }
            }

            Panel("Direction", accessory: { StatusBadge(text: badge.text, color: badge.color) }) {
                ChoiceBar(options: [(.off, "Off", "speaker.slash.fill"), (.fromWindows, "PC → Mac", "laptopcomputer"),
                                    (.toWindows, "Mac → PC", "desktopcomputer")], selection: $model.audioDirection)
                SwitchRow(title: "Mute the computer that sends",
                          detail: "The sound is heard on one computer only. Off = on both, slightly apart.",
                          isOn: $model.audioMuteSource)
            }

            if model.audioDirection == .toWindows {
                Panel {
                    SettingRow("Permission to record the Mac's sound",
                               detail: model.audioStats.captured ? "Works: sound of this Mac is being recorded."
                                   : "macOS asks once. Without it the PC stays silent and no error is shown. Look for “System Audio Recording Only”.") {
                        Button("Open Settings…", action: model.openAudioRecording).buttonStyle(SoftButtonStyle())
                    }
                }
            }

            Panel("Stream") {
                HStack(spacing: 10) {
                    MetricTile(title: "Data", value: "\(model.audioStats.kbps) kbit/s")
                    if model.audioDirection == .fromWindows {
                        MetricTile(title: "Buffer", value: "\(model.audioStats.delayMs) ms")
                        MetricTile(title: "Lost sound", value: "\(model.audioStats.lostMs) ms")
                    }
                }
                if on && model.audioStatus.state == .running && !model.audioStats.pcReachable {
                    Footnote(text: "Nothing arrives from the PC: allow incoming connections for MacKeyBridge in the macOS firewall, and check that no VPN is between the computers.",
                             symbol: "exclamationmark.triangle", color: .orange)
                }
            }

            Panel {
                Footnote(text: "While the PC is heard here, the volume keys always control the Mac.", symbol: "speaker.wave.2")
                Footnote(text: "Uncompressed 48 kHz stereo, about 1.6 Mbit/s, nothing while it is silent. Sound is not encrypted - use a trusted local network.",
                         symbol: "lock.open")
            }
        }
    }
}

// MARK: - Clipboard

extension AppModel {
    var clipDetail: String {
        switch clipStatus {
        case .off: return "Off"
        case .notConnected: return "Not connected"
        case .outdated: return "Update the Windows app"
        case .waiting: return "Waiting…"
        case .remoteOff: return "Off in the Windows settings"
        case .ready: return clipActive ? "Transferring" : "In sync"
        }
    }

    var clipColor: Color {
        switch clipStatus {
        case .off, .notConnected, .waiting: return .gray
        case .outdated, .remoteOff: return .orange
        case .ready: return .green
        }
    }
}

struct ClipboardPage: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Page("Clipboard", subtitle: "Copy on one computer, paste on the other - in both directions.", accessory: {
            Toggle("Clipboard sync", isOn: $model.clipboardSync).labelsHidden().help("Sync the clipboard with Windows")
        }) {
            Panel("Last transfer", accessory: { StatusBadge(text: model.clipDetail, color: model.clipColor) }) {
                LastTransferRow(transfer: model.lastTransfer, active: model.clipActive)
            }
            Panel {
                SwitchRow(title: "Include images",
                          detail: "Screenshots and copied pictures (PNG, up to \(byteCountText(clipMaxBytes))).",
                          isOn: $model.clipboardImages)
                    .disabled(!model.clipboardSync)
                Footnote(text: "Content that password managers mark as private is never sent. Like keystrokes, the clipboard is not encrypted on the network - use a trusted network.",
                         symbol: "lock")
            }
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
        HStack(spacing: 12) {
            if let t = transfer {
                icon(t.direction == .toWindows ? "arrow.up.right" : "arrow.down.left", lit: true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(t.summary).font(.system(size: 13, weight: .medium))
                    Text((t.direction == .toWindows ? "Sent to Windows" : "Received from Windows") + " at "
                         + LastTransferRow.timeFormat.string(from: t.date))
                        .font(.system(size: 11))
                        .foregroundColor(palette.secondaryText)
                }
                .transition(.opacity)
                .id(t.date)
            } else {
                icon("clock", lit: false)
                Text("Nothing transferred yet").font(.system(size: 13)).foregroundColor(palette.secondaryText)
            }
            Spacer()
        }
        .animation(.easeInOut(duration: 0.25), value: transfer)
        .animation(.spring(response: 0.3, dampingFraction: 0.6), value: active)
    }

    private func icon(_ symbol: String, lit: Bool) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 15, weight: .semibold))
            .foregroundColor(lit ? palette.onAccent : palette.secondaryText)
            .frame(width: 38, height: 38)
            .background(Circle().fill(lit ? palette.accent : palette.inset))
            .scaleEffect(active ? 1.1 : 1)
    }
}

// MARK: - Appearance

struct AppearancePage: View {
    @ObservedObject var model: AppModel
    @Environment(\.themePalette) private var palette

    private let accentPresets = ["#5E9BFF", "#A78BFA", "#34C6D9", "#34D399", "#FB7185", "#F59E0B"]

    var body: some View {
        Page("Appearance", subtitle: "Changes apply at once and are saved automatically.") {
            Panel("Theme") {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 128), spacing: 12)], spacing: 14) {
                    ForEach(ThemePreset.allCases) { preset in
                        ThemeTile(preset: preset, appearance: model.resolvedAppearance,
                                  selected: model.theme == preset) { model.theme = preset }
                    }
                }
            }
            Panel {
                VStack(spacing: 10) {
                    SettingRow("Light or dark") {
                        ChoiceBar(options: AppearanceMode.allCases.map { ($0, $0.title, $0.symbol) }, selection: $model.appearance)
                    }
                    SwitchRow(title: "Liquid Glass", detail: "Panels let the theme's colours shine through. Off: solid panels on a plain background.",
                              isOn: $model.liquidGlassEnabled)
                    SwitchRow(title: "Own accent colour", detail: "Instead of the one that comes with the theme.",
                              isOn: $model.useCustomAccent)
                    if model.useCustomAccent {
                        HStack(spacing: 10) {
                            ForEach(accentPresets, id: \.self) { hex in
                                AccentSwatch(color: Color(hex: hex),
                                             selected: model.customAccent.lowercased() == hex.lowercased()) {
                                    model.customAccent = hex
                                }
                            }
                            Spacer()
                            ColorPicker("Other colour", selection: Binding(
                                get: { Color(hex: model.customAccent) },
                                set: { model.customAccent = NSColor($0).hexString() }
                            ), supportsOpacity: false)
                            .font(.system(size: 12))
                        }
                    }
                }
            }
        }
    }
}

/// A small window in the theme's own colours.
struct ThemeTile: View {
    let preset: ThemePreset
    let appearance: ThemeAppearance
    let selected: Bool
    let action: () -> Void
    @Environment(\.themePalette) private var palette

    var body: some View {
        let p = preset.palette(for: appearance)
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        Button(action: action) {
            VStack(spacing: 7) {
                ZStack {
                    p.background
                    Backdrop(palette: p, strength: min(1, p.lightStrength * 1.25))
                    HStack(spacing: 6) {
                        RoundedRectangle(cornerRadius: 5, style: .continuous).fill(p.text.opacity(0.16)).frame(width: 26)
                        VStack(alignment: .leading, spacing: 5) {
                            RoundedRectangle(cornerRadius: 5, style: .continuous).fill(p.text.opacity(0.16))
                            Capsule().fill(p.accent).frame(width: 34, height: 9)
                        }
                    }
                    .padding(9)
                }
                .frame(height: 74)
                .clipShape(shape)
                .overlay(shape.strokeBorder(palette.panelBorder))
                .padding(3)
                .overlay(RoundedRectangle(cornerRadius: 17, style: .continuous)
                    .strokeBorder(selected ? palette.accent : Color.clear, lineWidth: 2))
                Text(preset.title)
                    .font(.system(size: 12, weight: selected ? .semibold : .regular))
                    .lineLimit(1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(preset.subtitle)
        .accessibilityLabel(preset.title)
        .accessibilityAddTraits(selected ? .isSelected : [])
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
                .frame(width: 24, height: 24)
                .padding(3)
                .overlay(Circle().strokeBorder(selected ? palette.text : Color.clear, lineWidth: 2))
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Permissions and log

struct PermissionsPage: View {
    @ObservedObject var model: AppModel

    private var allGranted: Bool { model.axGranted && model.imGranted }

    var body: some View {
        Page("Permissions", subtitle: "What macOS has to allow, and what MacKeyBridge has been doing.", accessory: {
            StatusBadge(text: allGranted ? "All granted" : "Action needed", color: allGranted ? .green : .red)
        }) {
            Panel {
                VStack(spacing: 10) {
                    PermissionRow(name: "Accessibility", detail: "Capture keys, clicks and scrolling and keep them off the Mac",
                                  granted: model.axGranted, action: model.openAccessibility)
                    PermissionRow(name: "Input Monitoring", detail: "Receive keystrokes, including the emergency hotkey",
                                  granted: model.imGranted, action: model.openInputMonitoring)
                    PermissionRow(name: "Local Network", detail: "Reach the PC on your network (macOS asks on first connect)",
                                  granted: nil, action: model.openLocalNetwork)
                }
                if !allGranted {
                    Footnote(text: "Turn MacKeyBridge on in System Settings → Privacy & Security. The status here updates by itself; after a rebuild, remove and re-add the app.")
                }
            }
            .animation(.easeInOut(duration: 0.25), value: allGranted)
            LogPanel(model: model)
        }
    }
}

struct PermissionRow: View {
    let name: String
    let detail: String
    let granted: Bool?
    let action: () -> Void
    @Environment(\.themePalette) private var palette

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: granted == nil ? "info.circle.fill" : (granted! ? "checkmark.circle.fill" : "xmark.circle.fill"))
                .font(.system(size: 22))
                .foregroundColor(granted == nil ? palette.secondaryText : (granted! ? .green : .red))
                .frame(width: 26)
                .accessibilityLabel(granted == nil ? "Asked by macOS" : (granted! ? "Granted" : "Not granted"))
            SettingRow(name, detail: detail) {
                Button("Open Settings…", action: action).buttonStyle(SoftButtonStyle())
            }
        }
    }
}

struct LogPanel: View {
    @ObservedObject var model: AppModel
    @AppStorage("logExpanded") private var expanded = false
    @Environment(\.themePalette) private var palette

    static let timeFormat: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    var body: some View {
        Panel("Activity log", accessory: {
            HStack(spacing: 8) {
                if expanded {
                    Button("Copy", action: model.copyLog)
                    Button("Clear", action: model.clearLog)
                }
                Button(expanded ? "Hide" : "Show") { withAnimation(.easeInOut(duration: 0.25)) { expanded.toggle() } }
            }
            .buttonStyle(SoftButtonStyle())
        }) {
            if expanded {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 3) {
                            ForEach(model.log) { line in
                                HStack(alignment: .firstTextBaseline, spacing: 8) {
                                    Text(LogPanel.timeFormat.string(from: line.time)).foregroundColor(palette.secondaryText)
                                    Text(line.text).fixedSize(horizontal: false, vertical: true)
                                }
                                .font(.system(size: 11, design: .monospaced))
                                .id(line.id)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .textSelection(.enabled)
                    }
                    .frame(height: 200)
                    .background(RoundedRectangle(cornerRadius: Theme.compactRadius, style: .continuous).fill(palette.inset))
                    .onAppear { if let last = model.log.last { proxy.scrollTo(last.id, anchor: .bottom) } }
                    .onReceive(model.$log) { lines in
                        if let id = lines.last?.id { withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(id, anchor: .bottom) } }
                    }
                }
                .transition(.opacity)
            } else if let last = model.log.last {
                Text(last.text)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(palette.secondaryText)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
    }
}

// MARK: - Network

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

struct NetworkPage: View {
    @ObservedObject var model: AppModel
    @Environment(\.themePalette) private var palette

    var body: some View {
        let s = model.netSnapshot
        Page("Network", subtitle: "How fast and how reliably the two computers talk.", accessory: {
            StatusBadge(text: s.status, color: s.connected ? .green : .orange)
        }) {
            Panel("Latency", accessory: {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(diagnosticMs(s.latencyMs)).font(.system(size: 22, weight: .bold).monospacedDigit())
                    Text("now").font(.system(size: 12)).foregroundColor(palette.secondaryText)
                }
            }) {
                LatencyGraph(samples: s.samples, now: s.now, duration: s.config.graphDuration, threshold: s.config.highLatencyMs)
                    .frame(height: 170)
                HStack(spacing: 10) {
                    MetricTile(title: "Average", value: diagnosticMs(s.averageMs))
                    MetricTile(title: "Min / Max", value: "\(diagnosticMs(s.minimumMs)) / \(diagnosticMs(s.maximumMs))")
                    MetricTile(title: "Jitter", value: diagnosticMs(s.jitterMs))
                }
                HStack(spacing: 10) {
                    MetricTile(title: "Quality", value: s.quality.rawValue, color: qualityColor(s.quality))
                    MetricTile(title: "Heartbeat loss", value: diagnosticLoss(s),
                               color: s.heartbeatSent == 0 ? .gray : s.lossPct >= s.config.lossWarningPct ? .orange : .green)
                    MetricTile(title: "Uptime", value: diagnosticDuration(s.uptime))
                }
                if !model.diagnosticsEnabled {
                    Footnote(text: "Network diagnostics is off. The connection keepalive still runs every second.")
                } else if s.connected && s.protocolVersion < 4 {
                    Footnote(text: "Latency metrics require protocol 4. Update the Windows app to enable them.",
                             symbol: "exclamationmark.triangle", color: .orange)
                } else if !s.connected {
                    Footnote(text: "Connect to Windows to collect latency measurements.")
                }
            }
            Panel("Details") {
                VStack(spacing: 2) {
                    detail("Windows device", s.peerHostname ?? "Not announced")
                    detail("IP address", s.peerIP.isEmpty ? "—" : s.peerIP)
                    detail("Protocol", s.protocolVersion == 0 ? "—" : "v\(s.protocolVersion)")
                    detail("Last heartbeat", diagnosticAgo(s.lastResponseDate))
                    detail("Reconnections", "\(s.reconnectionCount)")
                    detail("Frames sent / received", "\(s.packetsSent) / \(s.packetsReceived)")
                }
            }
            Panel("Measuring") {
                VStack(spacing: 8) {
                    SwitchRow(title: "Network diagnostics", detail: "Measures RTT, jitter and heartbeat delivery on the existing connection.",
                              isOn: $model.diagnosticsEnabled)
                    SwitchRow(title: "Diagnostic log", detail: "Records connection events without input or clipboard contents.",
                              isOn: $model.diagnosticLogging)
                    SliderRow(title: "Heartbeat interval", value: $model.heartbeatInterval, range: 0.25...2.0) { String(format: "%.2f s", $0) }
                    SliderRow(title: "High latency", value: $model.highLatencyThreshold, range: 20...1000) { String(format: "%.0f ms", $0) }
                    SliderRow(title: "Loss warning", value: $model.packetLossWarning, range: 1...50) { String(format: "%.0f%%", $0) }
                    SliderRow(title: "Graph history", value: $model.graphHistoryDuration, range: 30...300) { String(format: "%.0f s", $0) }
                }
                Footnote(text: "Heartbeat loss measures diagnostic replies only. TCP still handles reliable delivery for input events.")
            }
            DiagnosticLogPanel(model: model)
        }
    }

    private func detail(_ title: String, _ value: String) -> some View {
        SettingRow(title) {
            Text(value).font(.system(size: 13).monospacedDigit()).foregroundColor(palette.secondaryText).textSelection(.enabled)
        }
    }
}

struct DiagnosticLogPanel: View {
    @ObservedObject var model: AppModel
    @Environment(\.themePalette) private var palette

    private func levelColor(_ level: DiagnosticLevel) -> Color {
        switch level {
        case .debug: return palette.secondaryText
        case .info: return palette.accent
        case .warning: return .orange
        case .error: return .red
        }
    }

    var body: some View {
        Panel("Diagnostic log", accessory: {
            HStack(spacing: 8) {
                Button("Export…", action: model.exportDiagnostics).help("Export diagnostics as a text file")
                Button("Clear", action: model.clearDiagnosticLog).help("Clear diagnostics logs")
            }
            .buttonStyle(SoftButtonStyle())
        }) {
            let events = Array(model.netSnapshot.events.suffix(12).reversed())
            if !model.diagnosticLogging {
                Footnote(text: "Diagnostic logging is off.")
            } else if events.isEmpty {
                Footnote(text: "No diagnostic events yet.")
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(events) { event in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(LogPanel.timeFormat.string(from: event.time)).foregroundColor(palette.secondaryText)
                            Text(event.level.rawValue).foregroundColor(levelColor(event.level))
                            Text(event.message).fixedSize(horizontal: false, vertical: true)
                        }
                        .font(.system(size: 11, design: .monospaced))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(RoundedRectangle(cornerRadius: Theme.compactRadius, style: .continuous).fill(palette.inset))
                .textSelection(.enabled)
            }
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
                    result.append(Segment(id: result.count, points: current))
                }
                current = []
                continue
            }
            let x = CGFloat((sample.time - start) / duration) * size.width
            let y = size.height - CGFloat(rtt / upperBound) * size.height
            current.append(Point(id: index, position: CGPoint(x: x, y: y), high: sample.high))
        }
        if current.count > 1 {
            result.append(Segment(id: result.count, points: current))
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
                        .stroke(palette.accent,
                                style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                }
                ForEach(graphSegments.flatMap { $0.points.filter { $0.high } }) { point in
                    Circle().fill(Color.orange).frame(width: 6, height: 6)
                        .position(point.position)
                }
                if graphSegments.isEmpty {
                    Text("Waiting for latency measurements…")
                        .font(.system(size: 12))
                        .foregroundColor(palette.secondaryText)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }
}
