import Foundation

struct ShortcutMappingOptions: Equatable {
    var enabled = true
    var commandToControl = true
    var cmdShiftZToCtrlY = true
    var cmdTabToAltTab = true
}

enum WireKeyEvent: Equatable {
    case down(code: UInt16, repeat: Bool)
    case up(code: UInt16)
}

enum KeyEventPlan: Equatable {
    case events([WireKeyEvent])
    case leaveOnMac
}

private let mkModifierCodes: Set<UInt16> = [54, 55, 56, 58, 59, 60, 61, 62, 63]

private let mkLeftCommand: UInt16 = 55
private let mkRightCommand: UInt16 = 54
private let mkLeftControl: UInt16 = 59
private let mkRightControl: UInt16 = 62
private let mkLeftOption: UInt16 = 58
private let mkRightOption: UInt16 = 61
private let mkWin: UInt16 = 54
private let mkKeyZ: UInt16 = 6
private let mkKeyY: UInt16 = 16
private let mkKeyQ: UInt16 = 12
private let mkKeyTab: UInt16 = 48
private let mkKeySpace: UInt16 = 49
private let mkKeyEscape: UInt16 = 53
private let mkKeyS: UInt16 = 1
private let mkKeyM: UInt16 = 46
private let mkKey3: UInt16 = 20
private let mkKey4: UInt16 = 21
private let mkLeftArrow: UInt16 = 123
private let mkRightArrow: UInt16 = 124
private let mkDownArrow: UInt16 = 125
private let mkUpArrow: UInt16 = 126
private let mkHome: UInt16 = 115
private let mkEnd: UInt16 = 119
private let mkPrintScreen: UInt16 = 105  // F13: the Windows app maps it to PrintScreen

/// Translates physical Mac keys into the key codes that are put on the wire. The protocol itself is untouched:
/// the Windows side sees ordinary key-down / key-up packets, only with different key codes where a shortcut applies.
///
/// All state is main-thread only (the main event tap runs on the main thread). `physical` is the set of modifier
/// keys actually held by the user, so the result does not depend on the order in which modifiers were pressed.
final class KeyboardMapper {
    var options: ShortcutMappingOptions

    private var physical = Set<UInt16>()
    private var wireSources: [UInt16: Int] = [:]
    private var bindings: [UInt16: [UInt16]] = [:]
    private var consumed = Set<UInt16>()
    private var cmdUsed = Set<UInt16>()
    /// Command keys that currently stand for Alt because the Windows Alt+Tab switcher is open.
    private var switcherCommands = Set<UInt16>()

    init(options: ShortcutMappingOptions = ShortcutMappingOptions()) {
        self.options = options
    }

    func reset() {
        physical.removeAll()
        wireSources.removeAll()
        bindings.removeAll()
        consumed.removeAll()
        cmdUsed.removeAll()
        switcherCommands.removeAll()
    }

    func isModifier(_ code: UInt16) -> Bool { mkModifierCodes.contains(code) }

    var commandHeld: Bool { physical.contains(mkLeftCommand) || physical.contains(mkRightCommand) }
    var shiftHeld: Bool { physical.contains(56) || physical.contains(60) }
    var optionHeld: Bool { physical.contains(mkLeftOption) || physical.contains(mkRightOption) }
    var controlHeld: Bool { physical.contains(mkLeftControl) || physical.contains(mkRightControl) }

    func modifierDown(_ code: UInt16) -> [WireKeyEvent] {
        guard isModifier(code), physical.insert(code).inserted else { return [] }
        if !switcherCommands.isEmpty && (code == mkLeftCommand || code == mkRightCommand) {
            switcherCommands.insert(code)  // the switcher stays open until every Command key is up
            return []
        }
        return press(wireCode(forModifier: code))
    }

    func modifierUp(_ code: UInt16) -> KeyEventPlan {
        guard isModifier(code), physical.remove(code) != nil else { return .leaveOnMac }
        let wasUsed = cmdUsed.remove(code) != nil
        if switcherCommands.remove(code) != nil {  // its Ctrl was lifted when the switcher opened
            return .events(switcherCommands.isEmpty ? lift(mkLeftOption) : [])
        }
        var events = lift(wireCode(forModifier: code))
        // A Command key that was never combined with anything is the Windows key, not Ctrl.
        if options.enabled && (code == mkLeftCommand || code == mkRightCommand) && !wasUsed {
            events.append(contentsOf: [.down(code: mkWin, repeat: false), .up(code: mkWin)])
        }
        return .events(events)
    }

    /// Command was combined with a key, click, drag or scroll: releasing it must not open the Start menu.
    func noteCommandUsed() {
        for c in [mkLeftCommand, mkRightCommand] where physical.contains(c) { cmdUsed.insert(c) }
    }

    func keyDown(_ code: UInt16, isRepeat: Bool) -> KeyEventPlan {
        if options.enabled {
            let cmd = commandHeld
            let shift = shiftHeld
            let opt = optionHeld
            let ctrl = controlHeld

            if consumed.contains(code) { return .events([]) }  // auto-repeat of a chord key

            // Any key press means Command was used as a modifier, so it must not turn into a Windows key on release.
            if cmd { noteCommandUsed() }

            if cmd && opt && code == mkKeyEscape { return .leaveOnMac }
            if cmd && !opt && code == mkKeySpace { return .leaveOnMac }
            if cmd && !opt && code == mkKeyQ { return .leaveOnMac }

            // Switcher open: Alt is held on Windows, so Tab, Up / Down and Escape go through unchanged and control it.
            // Left / Right do not: the Windows app reads Alt+Left as Option+Left (previous word), which would release
            // Alt and close the switcher, so they are sent as Shift+Tab / Tab.
            if !switcherCommands.isEmpty {
                if code == mkRightArrow { return bind(code, to: mkKeyTab, isRepeat: isRepeat) }
                if code == mkLeftArrow && bindings[code] == nil {
                    consumed.insert(code)
                    let tab: [WireKeyEvent] = [.down(code: mkKeyTab, repeat: false), .up(code: mkKeyTab)]
                    return .events(shift ? tab : [.down(code: 56, repeat: false)] + tab + [.up(code: 56)])
                }
                return bind(code, to: code, isRepeat: isRepeat)
            }

            // Option+Command+key is the Windows-key hotkey layer: Win+E, Win+R, Win+L, Win+Tab, ...
            if cmd && opt {
                consumed.insert(code)
                return .events(winChord(key: code, isRepeat: isRepeat))
            }

            if cmd && options.cmdTabToAltTab && code == mkKeyTab {
                let opened = openSwitcher()
                guard case .events(let tab) = bind(code, to: code, isRepeat: isRepeat) else { return .events(opened) }
                return .events(opened + tab)
            }

            // Command is already Ctrl on the wire, so the Windows app cannot recognize its own Command shortcuts
            // any more: translate them here. With commandToControl off it still sees Command and does it itself.
            // A key that was already down before Command keeps its binding, so its release is still sent.
            if cmd && !opt && !ctrl && options.commandToControl, bindings[code] == nil || isShortcutBinding(code),
               let plan = commandShortcut(code, shift: shift, isRepeat: isRepeat) {
                return plan
            }

            if cmd && shift && !opt && !ctrl && options.cmdShiftZToCtrlY && code == mkKeyZ {
                return bind(code, to: mkKeyY, isRepeat: isRepeat)
            }
        }
        return bind(code, to: code, isRepeat: isRepeat)
    }

    func keyUp(_ code: UInt16) -> KeyEventPlan {
        if consumed.remove(code) != nil { return .events([]) }
        guard let wires = bindings.removeValue(forKey: code) else { return .leaveOnMac }
        return .events(wires.reversed().flatMap { lift($0) })
    }

    /// Emits a key-up for every wire key we currently hold. Used when mapping is switched off while forwarding:
    /// the Mac keys themselves stay untouched, but Windows must not keep the translated modifiers pressed.
    func releaseAll() -> [WireKeyEvent] {
        var events: [WireKeyEvent] = []
        for code in wireSources.keys.sorted() {
            if wireSources[code, default: 0] > 0 { events.append(.up(code: code)) }
        }
        reset()
        return events
    }

    private func wireCode(forModifier code: UInt16) -> UInt16 {
        guard options.enabled && options.commandToControl else { return code }
        if code == mkLeftCommand { return mkLeftControl }
        if code == mkRightCommand { return mkRightControl }
        return code
    }

    private func bind(_ physicalCode: UInt16, to wire: UInt16, isRepeat: Bool) -> KeyEventPlan {
        if bindings[physicalCode] == nil {
            bindings[physicalCode] = [wire]
            return .events(press(wire))
        }
        if isRepeat { return .events([.down(code: wire, repeat: true)]) }
        return .events([])
    }

    private func press(_ code: UInt16) -> [WireKeyEvent] {
        let n = wireSources[code, default: 0]
        wireSources[code] = n + 1
        return n == 0 ? [.down(code: code, repeat: false)] : []
    }

    private func lift(_ code: UInt16) -> [WireKeyEvent] {
        let n = wireSources[code, default: 0]
        if n <= 1 {
            wireSources.removeValue(forKey: code)
            return [.up(code: code)]
        }
        wireSources[code] = n - 1
        return []
    }

    /// Lifts the currently held Command / Option translations, taps Win+key, then restores them. The Windows app
    /// maps wire code 54 to VK_RWIN, so no protocol or Windows-side change is needed.
    private func winChord(key: UInt16, isRepeat: Bool) -> [WireKeyEvent] {
        return withLifted([mkLeftCommand, mkRightCommand, mkLeftOption, mkRightOption],
                          [.down(code: mkWin, repeat: false), .down(code: key, repeat: isRepeat),
                           .up(code: key), .up(code: mkWin)])
    }

    /// Releases those of `modifiers` that are held, sends `chord`, then presses them again.
    private func withLifted(_ modifiers: [UInt16], _ chord: [WireKeyEvent]) -> [WireKeyEvent] {
        let lifted = modifiers.filter { physical.contains($0) }.map { wireCode(forModifier: $0) }
        return lifted.map { .up(code: $0) } + chord + lifted.map { .down(code: $0, repeat: false) }
    }

    /// The key is held as Command+Up / Down (Home / End on the wire), so its auto-repeat belongs to the shortcut.
    private func isShortcutBinding(_ code: UInt16) -> Bool {
        return (code == mkUpArrow && bindings[code] == [mkHome]) || (code == mkDownArrow && bindings[code] == [mkEnd])
    }

    /// Mac shortcuts that are not simply "Command = Ctrl". nil = not one of them.
    private func commandShortcut(_ code: UInt16, shift: Bool, isRepeat: Bool) -> KeyEventPlan? {
        let commands = [mkLeftCommand, mkRightCommand]
        let events: [WireKeyEvent]
        switch code {
        // Shift stays pressed for the arrows, so Command+Shift+arrow extends the selection.
        case mkUpArrow: return bind(code, to: mkHome, isRepeat: isRepeat)   // Ctrl is already held: Ctrl+Home
        case mkDownArrow: return bind(code, to: mkEnd, isRepeat: isRepeat)
        case mkLeftArrow: events = withLifted(commands, [.down(code: mkHome, repeat: false), .up(code: mkHome)])
        case mkRightArrow: events = withLifted(commands, [.down(code: mkEnd, repeat: false), .up(code: mkEnd)])
        case mkKeyM where !shift: events = winChord(key: mkDownArrow, isRepeat: false)
        case mkKey3 where shift:
            events = withLifted(commands + [56, 60], [.down(code: mkPrintScreen, repeat: false), .up(code: mkPrintScreen)])
        case mkKey4 where shift: events = winChord(key: mkKeyS, isRepeat: false)  // Shift is held: Win+Shift+S
        default: return nil
        }
        consumed.insert(code)
        return .events(events)
    }

    /// The Windows switcher stays open only while Alt is held: turn the held Command keys from Ctrl into Alt until
    /// they are released (see modifierUp).
    private func openSwitcher() -> [WireKeyEvent] {
        var events: [WireKeyEvent] = []
        for cmd in [mkLeftCommand, mkRightCommand] where physical.contains(cmd) {
            events += lift(wireCode(forModifier: cmd))
            switcherCommands.insert(cmd)
        }
        return events + press(mkLeftOption)
    }
}
