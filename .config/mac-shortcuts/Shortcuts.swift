import AppKit
import ApplicationServices
import Carbon.HIToolbox

struct Applications: Decodable {
    let terminals: [String]
    let excluded: [String]
}

enum Context { case terminal, excluded, normal }

struct Policy {
    let terminals: [NSRegularExpression]
    let excluded: [NSRegularExpression]

    init(path: String) throws {
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let apps = try JSONDecoder().decode(Applications.self, from: data)
        terminals = try apps.terminals.map { try NSRegularExpression(pattern: $0) }
        excluded = try apps.excluded.map { try NSRegularExpression(pattern: $0) }
    }

    func context(_ id: String?) -> Context {
        guard let id, !id.isEmpty else { return .excluded }
        let range = NSRange(id.startIndex..., in: id)
        func matches(_ regex: NSRegularExpression) -> Bool {
            regex.firstMatch(in: id, range: range) != nil
        }
        if terminals.contains(where: matches) { return .terminal }
        return excluded.contains(where: matches) ? .excluded : .normal
    }
}

// Track only translated C/V/X chords, so release and repeat stay paired even
// when the user changes focus or releases Control before the letter.
struct Translator {
    private var active: [Int: CGEventFlags] = [:]

    mutating func translate(_ key: Int, _ flags: CGEventFlags, _ context: Context,
                            up: Bool = false, repeated: Bool = false) -> CGEventFlags? {
        guard key == kVK_ANSI_C || key == kVK_ANSI_V || key == kVK_ANSI_X else { return nil }
        if up { return active.removeValue(forKey: key) }
        if repeated { return active[key] }
        active[key] = nil
        guard flags.contains(.maskControl), context != .excluded else { return nil }
        var result = flags
        // Clear device-specific left/right bits as well as aggregate modifiers.
        result.remove([.maskControl, CGEventFlags(rawValue: 0x2001)])
        if context == .terminal {
            guard flags.contains(.maskShift), key != kVK_ANSI_X else { return nil }
            result.remove([.maskShift, CGEventFlags(rawValue: 0x06)])
        }
        result.insert(.maskCommand)
        active[key] = result
        return result
    }
}

final class Service {
    var translator = Translator()
    var context = Context.excluded
    var tap: CFMachPort?

    func start() -> Bool {
        let mask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue)
        tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
            options: .defaultTap, eventsOfInterest: CGEventMask(mask), callback: { _, type, event, ptr in
                let service = Unmanaged<Service>.fromOpaque(ptr!).takeUnretainedValue()
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    service.translator = Translator()
                    if let tap = service.tap { CGEvent.tapEnable(tap: tap, enable: true) }
                } else if type == .keyDown || type == .keyUp {
                    let code = Int(event.getIntegerValueField(.keyboardEventKeycode))
                    let repeatKey = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
                    if let flags = service.translator.translate(code, event.flags, service.context,
                        up: type == .keyUp, repeated: repeatKey) { event.flags = flags }
                }
                return Unmanaged.passUnretained(event)
            }, userInfo: Unmanaged.passUnretained(self).toOpaque())
        guard let tap, let source = CFMachPortCreateRunLoopSource(nil, tap, 0) else { return false }
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        return CGEvent.tapIsEnabled(tap: tap)
    }
}

func test(_ policy: Policy) {
    var t = Translator()
    let c = kVK_ANSI_C, v = kVK_ANSI_V, x = kVK_ANSI_X
    let terminal = policy.context("com.mitchellh.ghostty")
    let app = policy.context("org.mozilla.firefox")
    precondition(app == .normal && terminal == .terminal)
    for id in [nil, "org.gnu.Emacs", "com.microsoft.rdc.mac", "com.vmware.fusion"] {
        precondition(t.translate(c, .maskControl, policy.context(id)) == nil)
    }
    for key in [c,v,x] {
        precondition(t.translate(key, .maskControl, app) == .maskCommand)
        precondition(t.translate(key, [], terminal, repeated: true) == .maskCommand)
        precondition(t.translate(key, [], terminal, up: true) == .maskCommand)
        precondition(t.translate(key, .maskControl, terminal) == nil)
        precondition(t.translate(key, [], app) == nil)
    }
    for key in [c,v] {
        precondition(t.translate(key, [.maskControl,.maskShift], terminal) == .maskCommand)
    }
    precondition(t.translate(x, [.maskControl,.maskShift], terminal) == nil)
    precondition(t.translate(x, [.maskControl,.maskAlternate], app) == [.maskCommand,.maskAlternate])
    precondition(t.translate(kVK_ANSI_A, .maskControl, app) == nil)
    print("Shortcut policy tests passed")
}

// Launch via Finder/LaunchServices so this checks the app, not Terminal.
if CommandLine.arguments.dropFirst().first == "--access" {
    print("Mac Shortcuts Accessibility: " + (AXIsProcessTrusted() ? "granted" : "not granted"))
    exit(0)
}
if CommandLine.arguments.count == 1 || CommandLine.arguments[1] == "--request" {
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)
    app.finishLaunching()
    app.activate(ignoringOtherApps: true)
    let alert = NSAlert()
    alert.messageText = "Mac Shortcuts"
    if AXIsProcessTrusted() {
        alert.informativeText = "Accessibility is enabled. The shortcut service has not been started by this check."
        alert.addButton(withTitle: "OK")
    } else {
        alert.informativeText = "Accessibility isn’t enabled. Mac Shortcuts needs it to translate clipboard shortcuts. In Privacy & Security → Accessibility, enable Mac Shortcuts. If missing, click + and select the app in your Applications folder."
        alert.addButton(withTitle: "Open Accessibility Settings")
        alert.addButton(withTitle: "Cancel")
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }
    if alert.runModal() == .alertFirstButtonReturn && alert.buttons.count == 2 {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }
    exit(0)
}
guard CommandLine.arguments.count == 3,
      ["--test", "--probe", "--run"].contains(CommandLine.arguments[1]) else { exit(64) }
let policy = try Policy(path: CommandLine.arguments[2])
if CommandLine.arguments[1] == "--test" { test(policy); exit(0) }
let service = Service()
let workspace = NSWorkspace.shared
func refresh() { service.context = policy.context(workspace.frontmostApplication?.bundleIdentifier) }
for name in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.didWakeNotification] {
    workspace.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { _ in refresh() }
}
refresh()
guard service.start() else { fputs("mac-shortcuts: event tap unavailable; check Accessibility.\n", stderr); exit(77) }
if CommandLine.arguments[1] == "--probe" { exit(0) }
CFRunLoopRun()
