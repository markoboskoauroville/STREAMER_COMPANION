// The site (stream.mantraproduction.org) and the keys.
// Keys: the site's API key (Admin -> API keys -> Create; a file with one line "ms_...") and the relay's publish key
// (the file the admin keeps: the key is its line of one long word). The app reads the file the admin picks ONCE and keeps the
// keys in the macOS Keychain; they are never shown, only "saved, ends …abcd".
import Foundation
import Security

enum Keys {
    static let service = "org.mantraproduction.streamercompanion"
    static func read(_ account: String) -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account,
                                kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }
    static func set(_ account: String, _ value: String) {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
        SecItemDelete(base as CFDictionary)
        var add = base; add[kSecValueData as String] = Data(value.utf8); add[kSecAttrLabel as String] = "\(APP_NAME): \(account)"
        SecItemAdd(add as CFDictionary, nil)
    }
    static func remove(_ account: String) {
        SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account] as CFDictionary)
    }
    static var api: String? { read("site-api-key") }
    static var relay: String? { read("relay-publish-key") }
    static func tail(_ s: String?) -> String { guard let s, s.count > 4 else { return "" }; return "…" + s.suffix(4) }

    /// Reads a key file: an "ms_" line is the site's API key, a line of one long word (16+ letters/digits) the relay key.
    /// Returns what it found (names only).
    static func importFile(_ url: URL) -> [String] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        var found: [String] = []
        for raw in text.components(separatedBy: .newlines) {
            let l = raw.trimmingCharacters(in: .whitespaces)
            if l.hasPrefix("ms_"), l.count > 20, !l.contains(" ") { set("site-api-key", l); found.append("site API key") }
            else if l.count >= 16, l.count <= 128, l.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) != nil { set("relay-publish-key", l); found.append("relay key") }
        }
        return Array(Set(found)).sorted()
    }
}

struct SiteEvent: Identifiable, Hashable {
    let slug: String; let title: String; let status: String; let source: String; let start: Double?; let visibility: String
    var id: String { slug }
    var path: String { source.isEmpty ? "ev-" + slug : source }
    var url: URL { URL(string: SITE + "/" + slug)! }
    var when: String {
        guard let s = start else { return "" }
        let f = DateFormatter(); f.dateFormat = "d.M.yyyy HH:mm"; return f.string(from: Date(timeIntervalSince1970: s / 1000))
    }
}

enum Site {
    struct Err: LocalizedError { let m: String; var errorDescription: String? { m } }
    private static func req(_ path: String, _ body: [String: Any]? = nil) async throws -> [String: Any] {
        guard let key = Keys.api else { throw Err(m: "No site API key yet (Keys…).") }
        var r = URLRequest(url: URL(string: SITE + path)!); r.timeoutInterval = 15
        r.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        if let body { r.httpMethod = "POST"; r.setValue("application/json", forHTTPHeaderField: "Content-Type"); r.httpBody = try JSONSerialization.data(withJSONObject: body) }
        let (d, resp) = try await URLSession.shared.data(for: r)
        let j = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] ?? [:]
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code == 401 { throw Err(m: "The site refused the API key (made a new one? Keys…).") }
        guard (200..<300).contains(code) else { throw Err(m: (j["error"] as? String) ?? "The site answered \(code).") }
        return j
    }
    private static func event(_ e: [String: Any]) -> SiteEvent? {
        guard let slug = e["slug"] as? String else { return nil }
        return SiteEvent(slug: slug, title: e["title"] as? String ?? slug, status: e["status"] as? String ?? "", source: e["source"] as? String ?? "",
                         start: e["startUtc"] as? Double, visibility: e["visibility"] as? String ?? "")
    }
    static func events() async throws -> [SiteEvent] {
        let j = try await req("/api/admin/events")
        return ((j["events"] as? [[String: Any]]) ?? []).compactMap(event)
    }
    /// a new stream by name (the site makes the address from it), its relay path set to ev-<slug>
    static func create(title: String, listed: Bool) async throws -> SiteEvent {
        let j = try await req("/api/admin/events", ["action": "create", "title": title, "status": "soon", "visibility": listed ? "public" : "unlisted"])
        let slug = ((j["event"] as? [String: Any])?["slug"] as? String) ?? (j["slug"] as? String) ?? ""
        guard !slug.isEmpty else { throw Err(m: "The site made the stream but did not say its address.") }
        _ = try await req("/api/admin/events", ["action": "update", "slug": slug, "source": "ev-" + slug])
        let one = try await req("/api/admin/events?slug=" + slug)
        guard let e = (one["event"] as? [String: Any]).flatMap(event) else { throw Err(m: "The new stream is not readable.") }
        return e
    }
    static func setSource(_ slug: String, _ path: String) async throws { _ = try await req("/api/admin/events", ["action": "update", "slug": slug, "source": path]) }
    static func setStatus(_ slug: String, _ status: String) async throws { _ = try await req("/api/admin/events", ["action": "update", "slug": slug, "status": status]) }
    /// public: is the stream reaching the page (the relay has the path)?
    static func onAir(_ slug: String) async -> Bool {
        guard let u = URL(string: SITE + "/api/event/" + slug),
              let (d, _) = try? await URLSession.shared.data(from: u),
              let j = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { return false }
        return j["onAir"] as? Bool ?? false
    }
    struct Recording { let state: String; let file: String; let link: String; let duration: Double; let ok: Bool; let note: String }
    struct RecordInfo { let record: Bool; let latest: Recording? }
    private static func recInfo(_ j: [String: Any]) -> RecordInfo {
        let arr = (j["recordings"] as? [[String: Any]]) ?? []
        // newest by "at" when present, else the first
        let pick = arr.max { (($0["at"] as? Double) ?? 0) < (($1["at"] as? Double) ?? 0) } ?? arr.first
        let r = pick.map { Recording(state: $0["state"] as? String ?? "", file: $0["file"] as? String ?? "", link: $0["link"] as? String ?? "",
                                      duration: ($0["duration"] as? Double) ?? 0, ok: $0["ok"] as? Bool ?? false, note: $0["note"] as? String ?? "") }
        return RecordInfo(record: j["record"] as? Bool ?? false, latest: r)
    }
    static func record(_ slug: String) async throws -> RecordInfo {
        recInfo(try await req("/api/admin/record?slug=" + (slug.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? slug)))
    }
    static func setRecord(_ slug: String, _ on: Bool) async throws -> RecordInfo {
        recInfo(try await req("/api/admin/record", ["slug": slug, "on": on]))
    }
    static func srtURL(path: String, key: String) -> String {
        "srt://\(RELAY_HOST):\(RELAY_SRT_PORT)?streamid=publish:\(path):stream:\(key)&pkt_size=1128&mss=1200&latency=200000"
    }
}
