import AppKit
import Security
import ServiceManagement

enum Settings {
    /// A test launch (ASK_DATA_DIR set) keeps its settings apart too, so a shortcut recorded or an option flipped
    /// in a test never changes the real ones.
    private static let d: UserDefaults = {
        guard ProcessInfo.processInfo.environment["ASK_DATA_DIR"]?.isEmpty == false else { return .standard }
        return UserDefaults(suiteName: "local.nano.ChatGPTLite.test") ?? .standard
    }()

    /// Nothing above "high" is offered: in this window the levels beyond it only make an answer start later.
    static let efforts = ["low", "medium", "high"]
    /// Prompt styles: "chatgpt" (default) = rules tuned to match ChatGPT's answers, "efficient" = those rules + an Efficient personality, "plain" = no developer prompt (not offered in Settings; `defaults write local.nano.ChatGPTLite style plain` for comparisons).
    static let styles = ["chatgpt", "efficient", "plain"]

    static var model: String {
        get { d.string(forKey: "model").flatMap { $0.isEmpty ? nil : $0 } ?? "gpt-6.2-sol" }
        set { d.set(newValue, forKey: "model") }
    }
    /// The Claude models Settings offers; the first is the default.
    static let claudeModels = ["claude-opus-5-6", "claude-fable-5-2", "claude-sonnet-5-6", "claude-haiku-5-5"]
    /// A model chosen when it was the newest of its line counts as the one that replaced it in the menu.
    static func currentClaudeModel(_ saved: String?) -> String {
        guard let saved, !saved.isEmpty else { return claudeModels[0] }
        return ["claude-opus-5-5": "claude-opus-5-6", "claude-sonnet-5-5": "claude-sonnet-5-6"][saved] ?? saved
    }
    static var claudeModel: String {
        get { currentClaudeModel(d.string(forKey: "claudeModel")) }
        set { d.set(newValue, forKey: "claudeModel") }
    }
    static var geminiModel: String {
        get { d.string(forKey: "geminiModel").flatMap { $0.isEmpty ? nil : $0 } ?? "gemini-4-carbon" }
        set { d.set(newValue, forKey: "geminiModel") }
    }
    static var effort: String {
        get {
            // A level saved when there were higher ones counts as the highest there is now.
            guard let saved = d.string(forKey: "effort") else { return "medium" }
            return efforts.contains(saved) ? saved : (["xhigh", "max"].contains(saved) ? "high" : "medium")
        }
        set { d.set(newValue, forKey: "effort") }
    }
    static var webSearch: Bool {
        get { d.object(forKey: "webSearch") as? Bool ?? true }
        set { d.set(newValue, forKey: "webSearch") }
    }
    static var style: String {
        get { d.string(forKey: "style").flatMap { styles.contains($0) ? $0 : nil } ?? "chatgpt" }
        set { d.set(newValue, forKey: "style") }
    }
    /// What the user wrote about themselves for every model to know in every chat.
    static var aboutMe: String {
        get { d.string(forKey: "aboutMe") ?? "" }
        set { d.set(newValue, forKey: "aboutMe") }
    }
    /// The global shortcut that shows and hides the panel.
    static var hotkey: Hotkey {
        get {
            if let data = d.data(forKey: "hotkey"), let saved = try? JSONDecoder().decode(Hotkey.self, from: data) { return saved }
            // Before the recorder, the shortcut was a bare F13–F20 key stored as its key code.
            if let code = d.object(forKey: "hotKeyCode") as? Int, let name = Hotkey.functionKeys[code] {
                return Hotkey(keyCode: UInt16(code), modifiers: 0, doubleTap: false, key: name)
            }
            return .default
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) { d.set(data, forKey: "hotkey") }
            d.removeObject(forKey: "hotKeyCode")
        }
    }
    static var debugHooks: Bool { UserDefaults.standard.bool(forKey: "debugHooks") }

    /// Bottom-left corner of the panel in screen coordinates: the input box stays there and the window opens upward.
    static var panelBottomLeft: NSPoint? {
        get {
            if let a = d.array(forKey: "panelBottomLeft") as? [Double], a.count == 2 { return NSPoint(x: a[0], y: a[1]) }
            // Before the window had a fixed size its top-left corner was remembered; keep the window where it was.
            if let a = d.array(forKey: "panelTopLeft") as? [Double], a.count == 2 { return NSPoint(x: a[0], y: a[1] - 540) }
            return nil
        }
        set {
            if let p = newValue { d.set([p.x, p.y], forKey: "panelBottomLeft") } else { d.removeObject(forKey: "panelBottomLeft") }
            d.removeObject(forKey: "panelTopLeft")
        }
    }

    // MARK: Login item

    /// Only the installed copy touches the login item: macOS points the item at whichever copy of the app last asked
    /// about it, so a test build asking would make the next login open the test build.
    private static var isInstalled: Bool {
        let path = Bundle.main.bundlePath
        return path.hasPrefix("/Applications/") || path.hasPrefix(NSHomeDirectory() + "/Applications/")
    }

    static var launchAtLogin: Bool {
        isInstalled && SMAppService.mainApp.status == .enabled
    }

    static func setLaunchAtLogin(_ on: Bool) {
        guard isInstalled else { return }
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            NSLog("ChatGPT Lite: login item change failed: \(error)")
        }
    }

    /// Adds the login item the first time the installed app runs and never re-adds it if the user removed it.
    /// Later launches just ask about it, which points it at this copy if the app was moved or renamed.
    static func updateLoginItem() {
        guard isInstalled else { return }
        guard d.bool(forKey: "loginItemOffered") else {
            d.set(true, forKey: "loginItemOffered")
            if SMAppService.mainApp.status != .enabled { setLaunchAtLogin(true) }
            return
        }
        _ = SMAppService.mainApp.status
    }
}

/// API key storage. All keys live in one item of the login Keychain, so a new build asks for access once, not once
/// per key. A key in the environment (OPENAI_API_KEY, ANTHROPIC_API_KEY, GEMINI_API_KEY) is for testing: with any
/// of them set the Keychain is never read.
enum Keychain {
    /// A test launch (ASK_DATA_DIR set, or the unit tests) has an item of its own: it never reads, replaces or
    /// deletes the real keys, with or without keys in its environment.
    static let service: String = {
        let test = ProcessInfo.processInfo.environment["ASK_DATA_DIR"]?.isEmpty == false || NSClassFromString("XCTestCase") != nil
        return test ? "local.nano.ChatGPTLite.test" : "local.nano.ChatGPTLite"
    }()
    private static let account = "openai"
    private static var cached: [Provider: String]?
    /// Unit tests put made-up keys here: while it is set, nothing is read from or written to the Keychain at all.
    nonisolated(unsafe) static var standIn: [Provider: String]?

    private static func environment(_ p: Provider) -> String? {
        let name: String
        switch p {
        case .openai: name = "OPENAI_API_KEY"
        case .claude: name = "ANTHROPIC_API_KEY"
        case .gemini: name = "GEMINI_API_KEY"
        }
        let v = ProcessInfo.processInfo.environment[name] ?? ""
        return v.isEmpty ? nil : v
    }

    static var keyFromEnvironment: Bool { Provider.allCases.contains { environment($0) != nil } }

    private static var base: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    /// The item holds either the OpenAI key on its own (as first saved) or a JSON object with one entry per service.
    static func decode(_ stored: String) -> [Provider: String] {
        let s = stored.trimmingCharacters(in: .whitespacesAndNewlines)
        guard s.hasPrefix("{") else { return s.isEmpty ? [:] : [.openai: s] }
        guard let obj = try? JSONSerialization.jsonObject(with: Data(s.utf8)) as? [String: String] else { return [:] }
        var keys: [Provider: String] = [:]
        for (name, key) in obj where !key.isEmpty { if let p = Provider(rawValue: name) { keys[p] = key } }
        return keys
    }

    static func encode(_ keys: [Provider: String]) -> String {
        let obj = Dictionary(uniqueKeysWithValues: keys.map { ($0.key.rawValue, $0.value) })
        let data = (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])) ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self)
    }

    /// The stored keys; nil when the Keychain gave no clear answer (access refused, an error, or an item that
    /// can't be read). An item that isn't there is a clear answer: no keys.
    private static func readStored() -> [Provider: String]? {
        if let s = standIn { return s }
        if let c = cached { return c }
        var q = base
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        let keys: [Provider: String]
        switch status {
        case errSecItemNotFound:
            keys = [:]
        case errSecSuccess:
            guard let data = out as? Data, let s = String(data: data, encoding: .utf8), let k = strictDecode(s) else { return nil }
            keys = k
        default:
            return nil
        }
        // Only a definite answer is remembered; a refused or failed read is asked again next time.
        cached = keys
        return keys
    }

    private static func stored() -> [Provider: String] { readStored() ?? [:] }

    /// `decode`, but nil for text that is neither a bare key nor the JSON this app writes.
    static func strictDecode(_ stored: String) -> [Provider: String]? {
        let s = stored.trimmingCharacters(in: .whitespacesAndNewlines)
        guard s.hasPrefix("{") else { return decode(s) }
        guard (try? JSONSerialization.jsonObject(with: Data(s.utf8)) as? [String: String]) != nil else { return nil }
        return decode(s)
    }

    static func key(_ p: Provider) -> String? {
        if keyFromEnvironment { return environment(p) }
        return stored()[p]
    }

    static func hasKey(_ p: Provider) -> Bool { key(p) != nil }

    @discardableResult
    static func setKey(_ key: String, for p: Provider) -> Bool {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !keyFromEnvironment else { return false }
        // The item holds every service's key: written over without a clear reading, the others would be lost.
        guard var keys = readStored() else { return false }
        keys[p] = trimmed
        if standIn != nil { standIn = keys; return true }
        let data = Data(encode(keys).utf8)
        let label = "ChatGPT Lite API keys"
        var status = SecItemUpdate(base as CFDictionary, [kSecValueData as String: data, kSecAttrLabel as String: label] as CFDictionary)
        if status == errSecItemNotFound {
            var add = base
            add[kSecValueData as String] = data
            add[kSecAttrLabel as String] = label
            status = SecItemAdd(add as CFDictionary, nil)
        }
        if status == errSecSuccess { cached = keys }
        return status == errSecSuccess
    }

    /// Removes the stored keys (used by tests to clean up after the first-run flow).
    static func deleteKeys() {
        if standIn != nil { standIn = [:]; return }
        SecItemDelete(base as CFDictionary)
        cached = nil
    }
}
