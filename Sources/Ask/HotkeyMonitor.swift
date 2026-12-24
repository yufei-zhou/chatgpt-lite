import AppKit
import Carbon.HIToolbox

/// Single-press shortcuts (F18, ⌥Space) are registered with the system, so the key doesn't reach other apps.
/// No permission needed.
final class CarbonHotkey {
    /// The system's part: registering a shortcut under an id, and letting it go. Tests stand in for it.
    struct System {
        /// Nil when the system refuses the shortcut.
        var register: (_ hotkey: Hotkey, _ id: UInt32) -> AnyObject?
        var unregister: (_ registration: AnyObject) -> Void

        /// Takes every shortcut as registered and registers none: for test launches, which must not take a key
        /// away from the rest of the Mac.
        static let pretend = System(register: { _, _ in NSObject() }, unregister: { _ in })
    }
    private final class Registration {
        let ref: EventHotKeyRef
        init(_ ref: EventHotKeyRef) { self.ref = ref }
    }

    var onPress: (() -> Void)?
    private var system: System?
    private var held: (hotkey: Hotkey, registration: AnyObject)?
    private var lastId: UInt32 = 0
    private var handler: EventHandlerRef?
    private static let signature: OSType = 0x4153_4B21 // "ASK!"

    init(system: System? = nil) { self.system = system }

    /// False when the system refuses the shortcut; the one registered until now stays registered then.
    @discardableResult
    func register(_ hotkey: Hotkey) -> Bool {
        // The same keys again: the system refuses a second registration, even to the app that holds the first.
        if let held, held.hotkey.keyCode == hotkey.keyCode, held.hotkey.carbonModifiers == hotkey.carbonModifiers { return true }
        let system = system ?? carbon()
        lastId += 1
        guard let registration = system.register(hotkey, lastId) else { return false }
        // The new one is had before the old one is let go, so a refusal never leaves the app without a shortcut.
        if let held { system.unregister(held.registration) }
        held = (hotkey, registration)
        return true
    }

    func unregister() {
        if let held { (system ?? carbon()).unregister(held.registration) }
        held = nil
    }

    private func carbon() -> System {
        let made = System(
            register: { [unowned self] hotkey, id in
                if self.handler == nil {
                    var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
                    InstallEventHandler(GetApplicationEventTarget(), { _, _, userData in
                        guard let userData else { return noErr }
                        let me = Unmanaged<CarbonHotkey>.fromOpaque(userData).takeUnretainedValue()
                        DispatchQueue.main.async { me.onPress?() }
                        return noErr
                    }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &self.handler)
                }
                var ref: EventHotKeyRef?
                let status = RegisterEventHotKey(UInt32(hotkey.keyCode), hotkey.carbonModifiers, EventHotKeyID(signature: Self.signature, id: id),
                                                 GetApplicationEventTarget(), 0, &ref)
                if status != noErr { NSLog("ChatGPT Lite: RegisterEventHotKey(\(hotkey.display)) failed: \(status)") }
                guard status == noErr, let ref else { return nil }
                return Registration(ref)
            },
            unregister: { registration in
                if let registration = registration as? Registration { UnregisterEventHotKey(registration.ref) }
            })
        system = made
        return made
    }
}

/// Watches for a double-press shortcut (⌘C C) or a modifier tapped twice on its own (⌘ ⌘) in any app, as Sayso does.
/// Uses a listen-only event tap, which needs the Input Monitoring permission; the first press still reaches the
/// frontmost app. Runs only while such a shortcut is chosen.
final class HotkeyMonitor {
    var onTrigger: (() -> Void)?
    /// The double-press shortcut to watch for.
    var doubleTap: Hotkey?
    /// While a new shortcut is being recorded, presses shouldn't trigger anything.
    var paused = false
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var lastPress: TimeInterval = 0
    /// For a modifier tapped on its own: when it went down (nil once anything else happened), the time of the last
    /// clean tap, and the modifiers held a moment ago.
    private var modifierDown: TimeInterval?
    private var lastModifierTap: TimeInterval = 0
    private var heldModifiers: CGEventFlags = []
    /// How long a tap may be held, and the most time between the two taps (or the two presses).
    private static let tapHold: TimeInterval = 0.3
    private static let tapGap: TimeInterval = 0.35
    private static let interval: TimeInterval = 0.4
    private var retryTimer: Timer?

    static var hasPermission: Bool { CGPreflightListenEventAccess() }
    static func requestPermission() { CGRequestListenEventAccess() }

    var isRunning: Bool { tap != nil }

    @discardableResult
    func start() -> Bool {
        if tap != nil { return true }
        let mask = CGEventMask(1 << CGEventType.keyDown.rawValue) | CGEventMask(1 << CGEventType.flagsChanged.rawValue)
            | CGEventMask(1 << CGEventType.leftMouseDown.rawValue) | CGEventMask(1 << CGEventType.rightMouseDown.rawValue)
            | CGEventMask(1 << CGEventType.otherMouseDown.rawValue) | CGEventMask(1 << CGEventType.scrollWheel.rawValue)
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
            eventsOfInterest: mask,
            callback: { _, type, event, refcon in
                if let refcon {
                    Unmanaged<HotkeyMonitor>.fromOpaque(refcon).takeUnretainedValue().handle(type: type, event: event)
                }
                return Unmanaged.passUnretained(event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return false }
        let source = CFMachPortCreateRunLoopSource(nil, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        self.tap = tap
        self.source = source
        return true
    }

    func stop() {
        retryTimer?.invalidate()
        retryTimer = nil
        guard let tap else { return }
        CGEvent.tapEnable(tap: tap, enable: false)
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        CFMachPortInvalidate(tap)
        self.tap = nil
        source = nil
    }

    /// Keeps retrying until the user grants Input Monitoring, then starts.
    func startWhenPermitted(_ started: @escaping () -> Void) {
        retryTimer?.invalidate()
        retryTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] timer in
            guard let self, HotkeyMonitor.hasPermission, self.start() else { return }
            timer.invalidate()
            started()
        }
    }

    /// A modifier shortcut fires on the second clean tap: pressed alone, released within `tapHold`, nothing else
    /// in between, and the two taps within `tapGap` of each other.
    private func handleModifiers(_ flags: CGEventFlags, at now: TimeInterval) {
        defer { heldModifiers = flags }
        guard !paused, let hotkey = doubleTap, hotkey.isModifierOnly else { return }
        let target = hotkey.cgFlags
        if heldModifiers.isEmpty, flags == target {
            modifierDown = now // went down on its own
        } else if heldModifiers == target, flags.isEmpty, let down = modifierDown {
            modifierDown = nil
            guard now - down <= Self.tapHold else { lastModifierTap = 0; return }
            if now - lastModifierTap <= Self.tapGap {
                lastModifierTap = 0
                DispatchQueue.main.async { self.onTrigger?() }
            } else {
                lastModifierTap = now
            }
        } else {
            // Another modifier joined in, or this one was part of a combination.
            modifierDown = nil
            lastModifierTap = 0
        }
    }

    private func handle(type: CGEventType, event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return
        }
        if type == .flagsChanged {
            // The event's own time, not the time it's handled: a busy moment must not stretch or shrink a tap.
            handleModifiers(event.flags.intersection([.maskCommand, .maskShift, .maskAlternate, .maskControl]),
                            at: Double(event.timestamp) / 1_000_000_000)
            return
        }
        // Anything else between the two taps (a key, a click, a scroll) means the modifier was used, not tapped.
        modifierDown = nil
        lastModifierTap = 0
        guard type == .keyDown else { return }
        let flags = event.flags.intersection([.maskCommand, .maskShift, .maskAlternate, .maskControl])
        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        guard !paused, let hotkey = doubleTap, !hotkey.isModifierOnly, flags == hotkey.cgFlags, keyCode == Int64(hotkey.keyCode),
              event.getIntegerValueField(.keyboardEventAutorepeat) == 0 else {
            lastPress = 0
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastPress < Self.interval {
            lastPress = 0
            DispatchQueue.main.async { self.onTrigger?() }
        } else {
            lastPress = now
        }
    }
}
