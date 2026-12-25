import Foundation

@main
struct SunnyQuietTests {
    static var failures = 0
    static func check(_ name: String, _ ok: Bool) {
        print((ok ? "  ok   " : "  FAIL ") + name)
        if !ok { failures += 1 }
    }

    static func main() throws {
        print("== Quiet cards")
        // As GET /sunny/deck?quiet=1 sends one.
        let card = SunnyItem(api: [
            "kind": "quiet", "key": "project:garden_project", "title": "Garden: the whole project", "verdict": "19 days",
            "caption": "2 tasks", "detail": "Nothing moved in 19 days.", "lines": ["A", "B"], "taskIds": ["t1", "t2"],
        ])
        check("the API's card decodes with its tasks", card?.kind == .quiet && card?.taskIds == ["t1", "t2"])
        check("its id matches the API's", card?.id == "quiet:project:garden_project")
        check("a kind Merry doesn't know is left out", SunnyItem(api: ["kind": "listing", "key": "k", "title": "t"]) == nil)
        check("wire names", SunnyAction.archive.wireName == "archive" && SunnyAction.backlog.wireName == "backlog")
        check("outcome words match the API's", SunnyAction.archive.outcome == "archived" && SunnyAction.backlog.outcome == "moved to the backlog")

        print("== Putting it back")
        func decision(_ outcome: String, _ item: SunnyItem) -> SunnyDecision { SunnyDecision(item: item, outcome: outcome, note: nil) }
        check("an archived card restores its tasks", decision("archived", card!).restores)
        check("a kept or backlogged one doesn't", !decision("kept", card!).restores && !decision("moved to the backlog", card!).restores)

        print("== The digest")
        let base = #""date":"2026-12-24","questions":[],"review":[]"#
        let quiet = #","quiet":[{"key":"feature:none:x","level":"feature","project":null,"projectTitle":"No project","name":"PDF export","days":21,"why":"w","tasks":[{"id":"t1","title":"A","agentStatus":null}]}],"autoArchived":[]"#
        let old = try JSONDecoder().decode(SunnyDigest.self, from: Data("{\(base)}".utf8))
        let new = try JSONDecoder().decode(SunnyDigest.self, from: Data("{\(base)\(quiet)}".utf8))
        check("one without quiet work still decodes", old.items.isEmpty)
        check("one with it makes a card", new.items.map(\.title) == ["No project: PDF export"] && new.items[0].taskIds == ["t1"])

        if failures > 0 { print("\(failures) failed"); exit(1) }
    }
}
