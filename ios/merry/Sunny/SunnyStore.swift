import Foundation
import SwiftUI

/// Sunny's deck from the Planner API (`/sunny/deck`), shared with the web
/// app and Planner.app: a card decided on one device is gone on all of them.
/// The API makes the Planner writes for each decision. The Planner trusts the
/// owner's tailnet devices, so the phone gets a session from
/// `/auth/trusted-session` with no key or password.
@MainActor
final class SunnyStore: ObservableObject {
    static let digestURLKey = "sunnyDigestURL"
    static let plannerURLKey = "sunnyPlannerURL"
    static let defaultDigestURL = "https://ms-mac-mini.tail901772.ts.net/wrinkles/sunny/latest.json"
    static let defaultPlannerURL = "http://ms-mac-mini.tail901772.ts.net:3579"

    @Published private(set) var digest: SunnyDigest?
    /// Every card in digest order, as the API built them.
    @Published private(set) var items: [SunnyItem] = []
    @Published private(set) var isLoading = false
    @Published var error: String?
    /// Decisions on this digest, by item id, from the API plus this
    /// session's own (shown at once, before the API answers).
    @Published private(set) var handled: [String: String] = [:]
    /// Cards put off with "later", in that order; they go to the back.
    @Published private(set) var deferred: [String] = []
    @Published private(set) var busy: Set<String> = []
    /// What Marlin typed with a decision (an answer, a redo note), by item id.
    @Published private(set) var notes: [String: String] = [:]
    /// Where each decision was made (merry, web, mac), by item id.
    @Published private(set) var sources: [String: String] = [:]
    /// The Planner task behind a card, by task id, once "Show more" asked.
    @Published private(set) var contexts: [String: SunnyTaskContext] = [:]
    @Published private(set) var contextErrors: [String: String] = [:]

    /// Day notes from the last week, newest first.
    @Published private(set) var dayNotes: [DayNote] = []
    @Published private(set) var dayNotesLoaded = false

    private var token: String?

    /// Only used to find the digest page when the API gives no URL.
    var digestURL: String {
        UserDefaults.standard.string(forKey: Self.digestURLKey).flatMap { $0.isEmpty ? nil : $0 } ?? Self.defaultDigestURL
    }
    var plannerURL: String {
        UserDefaults.standard.string(forKey: Self.plannerURLKey).flatMap { $0.isEmpty ? nil : $0 } ?? Self.defaultPlannerURL
    }
    /// The digest page on the hub, for "open the full page".
    var pageURL: URL? {
        if let u = digest?.url, let url = URL(string: u) { return url }
        return URL(string: digestURL.replacingOccurrences(of: "latest.json", with: ""))
    }

    /// Undecided cards, put-off ones last.
    var pending: [SunnyItem] {
        let open = items.filter { handled[$0.id] == nil }
        let later = Set(deferred)
        return open.filter { !later.contains($0.id) } + deferred.compactMap { id in open.first { $0.id == id } }
    }

    func pending(_ kind: SunnyItem.Kind?) -> [SunnyItem] {
        guard let kind else { return pending }
        return pending.filter { $0.kind == kind }
    }

    var total: Int { items.count }

    /// Cards already decided on this digest, in digest order.
    var decided: [SunnyDecision] {
        items.compactMap { item in
            handled[item.id].map { SunnyDecision(item: item, outcome: $0, note: notes[item.id], source: sources[item.id]) }
        }
    }

    // MARK: - Loading

    func load() async {
        guard !isLoading else { return }
        if let fixture = Self.fixtureDigest() {
            digest = fixture
            items = fixture.items
            return
        }
        isLoading = true
        defer { isLoading = false }
        do {
            let data = try await planner("GET", "sunny/deck", nil, query: ["quiet": "1"])
            let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            guard let deck = obj?["data"] as? [String: Any] else {
                error = "No digest yet. Sunny publishes one after its 04:30 run."
                return
            }
            try apply(deck)
            await carryOverLocalMarks()
            error = nil
        } catch {
            self.error = "Couldn't load Sunny's deck: \(error.localizedDescription)"
        }
    }

    private func apply(_ deck: [String: Any]) throws {
        guard let raw = deck["digest"] else { throw SunnyError("the Planner sent no digest") }
        var d = try JSONDecoder().decode(SunnyDigest.self, from: JSONSerialization.data(withJSONObject: raw))
        d.serverHeadline = deck["headline"] as? String
        digest = d
        items = (deck["items"] as? [[String: Any]] ?? []).compactMap(SunnyItem.init(api:))
        var handled: [String: String] = [:], notes: [String: String] = [:], sources: [String: String] = [:]
        for row in deck["decided"] as? [[String: Any]] ?? [] {
            guard let id = (row["item"] as? [String: Any])?["id"] as? String, let outcome = row["outcome"] as? String else { continue }
            handled[id] = outcome
            if let n = row["note"] as? String, !n.isEmpty { notes[id] = n }
            if let s = row["source"] as? String { sources[id] = s }
        }
        self.handled = handled
        self.notes = notes
        self.sources = sources
        deferred = deck["later"] as? [String] ?? []
    }

    /// Before the shared deck, Merry kept its decisions on the phone. Those
    /// were already written to the Planner, so they go up record-only (no
    /// writes) once, and the local copy is cleared.
    private func carryOverLocalMarks() async {
        guard let date = digest?.date else { return }
        let key = "sunnyHandled.\(date)", notesKey = "sunnyNotes.\(date)"
        guard let local = UserDefaults.standard.dictionary(forKey: key) as? [String: String], !local.isEmpty else { return }
        let localNotes = UserDefaults.standard.dictionary(forKey: notesKey) as? [String: String] ?? [:]
        var failed = false
        for (id, outcome) in local where handled[id] == nil && items.contains(where: { $0.id == id }) {
            guard let action = SunnyAction.wireName(forOutcome: outcome) else { continue }
            do {
                var body: [String: Any] = ["date": date, "itemId": id, "action": action, "source": "merry", "recordOnly": true]
                if let n = localNotes[id] { body["note"] = n }
                do { try await planner("POST", "sunny/decisions", body) }
                catch let e as SunnyError where e.status == 409 { continue }
                handled[id] = outcome
                notes[id] = localNotes[id]
                sources[id] = "merry"
            } catch { failed = true }
        }
        if !failed {
            UserDefaults.standard.removeObject(forKey: key)
            UserDefaults.standard.removeObject(forKey: notesKey)
        }
    }

    // MARK: - Context

    /// Loads the task's brief, notes and agent state for the detail sheet.
    /// Read-only, so it also runs against a fixture digest.
    func loadContext(for item: SunnyItem, force: Bool = false) async {
        guard let id = item.taskId, force || contexts[id] == nil else { return }
        do {
            let data = try await planner("GET", "tasks/\(id)", nil)
            let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            guard let task = obj?["data"] as? [String: Any] else { throw SunnyError("the Planner sent no task") }
            contexts[id] = SunnyTaskContext(task)
            contextErrors[id] = nil
        } catch {
            contextErrors[id] = "Couldn't load the task: \(error.localizedDescription)"
        }
    }

    /// `-SunnyFixture <path>` in the launch arguments loads a digest file
    /// instead of the API, for the simulator and screenshots.
    private static func fixtureDigest() -> SunnyDigest? {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-SunnyFixture"), i + 1 < args.count,
              let data = FileManager.default.contents(atPath: args[i + 1]) else { return nil }
        return try? JSONDecoder().decode(SunnyDigest.self, from: data)
    }

    private var isFixture: Bool { ProcessInfo.processInfo.arguments.contains("-SunnyFixture") }

    // MARK: - Decisions

    /// Decides a card. The API makes the Planner writes and records the
    /// decision for every device.
    func perform(_ action: SunnyAction, on item: SunnyItem) async -> Bool {
        guard let date = digest?.date else { return false }
        if action == .later {
            deferred.removeAll { $0 == item.id }
            deferred.append(item.id)
            if !isFixture {
                // A failure loses the order, and on quiet work the fresh week
                // before it archives itself; the card is back tomorrow either way.
                _ = try? await planner("POST", "sunny/decisions", ["date": date, "itemId": item.id, "action": "later", "source": "merry"])
            }
            return true
        }
        busy.insert(item.id)
        defer { busy.remove(item.id) }
        do {
            if !isFixture {
                var body: [String: Any] = ["date": date, "itemId": item.id, "action": action.wireName, "source": "merry"]
                if let note = action.note { body["note"] = note }
                let data = try await planner("POST", "sunny/decisions", body)
                let reply = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["data"] as? [String: Any]
                if let warning = reply?["warning"] as? String, !warning.isEmpty { self.error = warning }
            }
            mark(item, action.outcome, note: action.note)
            if let id = item.taskId { contexts[id] = nil }
            return true
        } catch let e as SunnyError where e.status == 409 {
            // Decided on another device since this deck loaded.
            self.error = e.message
            await load()
            return false
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    /// Brings a card back on every device. The Planner writes stay, except
    /// that archived tasks are restored: Merry has no archive to do it from.
    func unmark(_ item: SunnyItem) {
        guard let date = digest?.date, let outcome = handled[item.id] else { return }
        let restore = SunnyDecision(item: item, outcome: outcome, note: nil).restores
        let note = notes[item.id], source = sources[item.id]
        handled[item.id] = nil
        if isFixture { return }
        Task {
            do {
                if restore { try await planner("POST", "tasks/batch/shelve", ["ids": item.taskIds, "to": "restore"]) }
                try await planner("DELETE", "sunny/decisions", nil, query: ["date": date, "itemId": item.id])
            } catch {
                handled[item.id] = outcome
                notes[item.id] = note
                sources[item.id] = source
                self.error = "Couldn't put it back: \(error.localizedDescription)"
            }
        }
    }

    private func mark(_ item: SunnyItem, _ outcome: String, note: String?) {
        handled[item.id] = outcome
        notes[item.id] = note
        sources[item.id] = "merry"
        deferred.removeAll { $0 == item.id }
    }

    // MARK: - Day notes

    static let dayNoteDraftKey = "sunnyDayNoteDraft"

    func loadDayNotes() async {
        if let fixture = Self.fixtureNotes() { dayNotes = fixture; dayNotesLoaded = true; return }
        let from = DayNote.date(for: Date().addingTimeInterval(-7 * 86_400))
        do {
            let data = try await planner("GET", "planning/notes", nil, query: ["from": from])
            let rows = (try JSONSerialization.jsonObject(with: data) as? [String: Any])?["data"] as? [[String: Any]] ?? []
            dayNotes = rows.compactMap(DayNote.init)
            dayNotesLoaded = true
        } catch {
            self.error = "Couldn't load your day notes: \(error.localizedDescription)"
        }
    }

    /// Saves a note for the day that is ending. Throws so the sheet can keep
    /// the words on screen when the Planner can't be reached.
    func saveDayNote(_ text: String) async throws {
        if isFixture { return }
        let data = try await planner("POST", "planning/notes", ["text": text, "date": DayNote.date(for: Date()), "source": "merry"])
        if let row = (try JSONSerialization.jsonObject(with: data) as? [String: Any])?["data"] as? [String: Any], let note = DayNote(row) {
            dayNotes.insert(note, at: 0)
        }
    }

    func deleteDayNote(_ note: DayNote) async {
        do {
            if !isFixture { try await planner("DELETE", "planning/notes/\(note.id)", nil) }
            dayNotes.removeAll { $0.id == note.id }
        } catch {
            self.error = "Couldn't delete the note: \(error.localizedDescription)"
        }
    }

    /// `-SunnyNotesFixture <path>`: day notes from a file (the Planner's
    /// `GET /planning/notes` reply), for the simulator and screenshots.
    private static func fixtureNotes() -> [DayNote]? {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-SunnyNotesFixture"), i + 1 < args.count,
              let data = FileManager.default.contents(atPath: args[i + 1]),
              let rows = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["data"] as? [[String: Any]] else { return nil }
        return rows.compactMap(DayNote.init)
    }

    // MARK: - Planner API

    @discardableResult
    private func planner(_ method: String, _ path: String, _ body: [String: Any]?, query: [String: String] = [:], retry: Bool = true) async throws -> Data {
        guard let base = URL(string: plannerURL) else { throw SunnyError("the Planner URL is not valid") }
        if token == nil { token = try await trustedSession(base) }
        var url = base.appendingPathComponent(path)
        if !query.isEmpty { url.append(queryItems: query.map { URLQueryItem(name: $0.key, value: $0.value) }) }
        var req = URLRequest(url: url, timeoutInterval: 20)
        req.httpMethod = method
        req.setValue("Bearer \(token ?? "")", forHTTPHeaderField: "Authorization")
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, resp) = try await URLSession.shared.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if status == 401 && retry {
            token = nil
            return try await planner(method, path, body, query: query, retry: false)
        }
        guard (200..<300).contains(status) else {
            let msg = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])
                .flatMap { ($0["error"] as? [String: Any])?["message"] as? String ?? $0["message"] as? String }
            throw SunnyError(msg ?? "the Planner answered \(status)", status: status)
        }
        return data
    }

    private func trustedSession(_ base: URL) async throws -> String {
        var req = URLRequest(url: base.appendingPathComponent("auth/trusted-session"), timeoutInterval: 15)
        req.httpMethod = "POST"
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200,
              let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let token = (obj["data"] as? [String: Any])?["token"] as? String
        else { throw SunnyError("the Planner didn't trust this phone (is Tailscale on?)") }
        return token
    }
}

struct SunnyError: LocalizedError {
    let message: String
    /// The HTTP status when the Planner refused; 409 means already decided.
    var status: Int? = nil
    init(_ message: String, status: Int? = nil) { self.message = message; self.status = status }
    var errorDescription: String? { message }
}
