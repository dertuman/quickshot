import Foundation

/// Where a screenshot goes in Kingdoms: a new Pushkin chat (auto routed, or in one kingdom),
/// or an existing Kingdoms chat thread.
struct ChatTarget: Codable, Equatable {
    enum Kind: String, Codable { case pushkin, thread }

    var kind: Kind
    var kingdom: String? = nil  // nil: Home, Pushkin picks the kingdom
    var threadID: String? = nil
    var title: String? = nil    // thread title

    static let pushkin = ChatTarget(kind: .pushkin)

    var label: String {
        switch kind {
        case .pushkin: return kingdom == nil ? "Pushkin" : "Pushkin in \(place)"
        case .thread: return title ?? "Thread"
        }
    }

    /// Where it lives: Home (Pushkin routes it), or the kingdom's name.
    var place: String { kingdom.map { $0.prefix(1).uppercased() + $0.dropFirst() } ?? "Home" }

    /// One line: "Pushkin · Home", "Pushkin in Mac", "<thread> · Mac".
    var summary: String { kind == .pushkin && kingdom != nil ? label : "\(label) · \(place)" }

    static func == (a: ChatTarget, b: ChatTarget) -> Bool {
        a.kind == b.kind && (a.kind == .thread ? a.threadID == b.threadID : a.kingdom == b.kingdom)
    }

    // MARK: Default

    private static let defaultsKey = "KingdomsChatTarget"

    /// The target both ⌘ sends to. Pushkin in Home until another one is made the default.
    static var standard: ChatTarget {
        get {
            UserDefaults.standard.removeObject(forKey: "QuickChatTarget")   // the old T3 default
            if let data = UserDefaults.standard.data(forKey: defaultsKey),
               let target = try? JSONDecoder().decode(ChatTarget.self, from: data) { return target }
            return .pushkin
        }
        set {
            if newValue == .pushkin { UserDefaults.standard.removeObject(forKey: defaultsKey); return }
            if let data = try? JSONEncoder().encode(newValue) { UserDefaults.standard.set(data, forKey: defaultsKey) }
        }
    }
}

/// Kingdoms and recent chat threads, from the Kingdoms engine (GET /chat/threads).
enum Catalog {
    /// Pushkin first (Home), then one new-chat target per kingdom with recent chats; threads newest first.
    static func load() -> (pushkin: [ChatTarget], threads: [ChatTarget]) {
        let rows = KingdomsClient.listThreads()
        var kingdoms: [String] = []
        // Home is Pushkin's own; the home kingdom is not listed twice.
        for r in rows { if let k = r.kingdom, k.lowercased() != "home", !kingdoms.contains(k) { kingdoms.append(k) } }
        let pushkin = [ChatTarget.pushkin] + kingdoms.map { ChatTarget(kind: .pushkin, kingdom: $0) }
        let threads = rows.prefix(80).map { ChatTarget(kind: .thread, kingdom: $0.kingdom, threadID: $0.id, title: $0.title) }
        return (pushkin, Array(threads))
    }
}
