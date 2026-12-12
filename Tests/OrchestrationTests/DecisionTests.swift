import AgentRuntime
import Connections
import Foundation
import Testing
@testable import Orchestration

/// A well-formed `decision_open` call; `change` breaks it.
private func arguments(_ change: (inout [String: Any]) -> Void = { _ in }) -> [String: Any] {
    var arguments: [String: Any] = [
        "family": "surface", "framing": "Validate the invite screen", "intent": "The new send button",
        "cards": [["claim": "The screen ended up like this", "evidence": ["type": "image", "after": "After", "before": "Before"]]],
        "ask": ["question": "Can the screen stay like this?"],
        "verified": ["Built and opened the screen"],
    ]
    change(&arguments)
    return arguments
}

private let card: [String: Any] = ["claim": "The list", "evidence": ["type": "image", "after": "After"], "reference": "Against a table: denser, but no avatars."]

private func refusal(_ change: (inout [String: Any]) -> Void) -> String {
    do { _ = try DecisionDraft(arguments(change)) } catch let refused as DecisionDraft.Refused { return refused.reason } catch {}
    return ""
}

@Test func aWellFormedDecisionIsTaken() throws {
    let draft = try DecisionDraft(arguments())
    #expect(draft.ask == .validation(question: "Can the screen stay like this?"))
    #expect(draft.cards == [.init(claim: "The screen ended up like this", kind: "image", before: "Before", target: "After", reference: nil, pins: [])])
    #expect(!draft.blocking && !draft.final)

    let choice = try DecisionDraft(arguments {
        $0["cards"] = [card]
        $0["ask"] = ["question": "Which one?", "variants": [["name": "Dense list", "detail": "More rows"], ["name": "Card grid"]]]
        $0["blocking"] = true
    })
    #expect(choice.ask.variants.map(\.title) == ["A - Dense list", "B - Card grid"])
    #expect(choice.blocking)
}

@Test func malformedDecisionsAreRefusedWithTheReason() {
    #expect(refusal { $0["ask"] = [["question": "One?"], ["question": "Two?"]] }.contains("One decision, one ask"))
    #expect(refusal { $0["cards"] = [card.merging(["ask": "Is it fine?"]) { $1 }] }.contains("Card 1 asks something"))
    #expect(refusal { $0["cards"] = Array(repeating: card, count: 7) }.contains("at most 6 cards; you gave 7"))
    #expect(refusal { $0["cards"] = [[String: Any]]() }.contains("Give `cards`"))
    #expect(refusal { $0["cards"] = [card.merging(["reference": " "]) { $1 }] }.contains("evaluated in a vacuum"))
    #expect(refusal { $0["cards"] = [["claim": "A page", "evidence": ["type": "browser"], "reference": "New"]] }.contains("Card 1 has no `evidence`: an object with `type` (image, diagram)"))
    #expect(refusal { $0["family"] = "layout" }.contains("Give `family`"))
    #expect(refusal { $0["cards"] = [card.merging(["pins": [["x": 1.5, "y": 0.2, "question": "Here?"]]]) { $1 }] }.contains("a pin takes"))
    #expect(refusal { $0["ask"] = ["question": "Which?", "variants": [["name": "Only one"]]] }.contains("2 to 4 variants"))
    #expect(refusal { $0["ask"] = ["question": "Which?", "variants": [["name": "A very long name"], ["name": "Short"]]] }.contains("at most 3 words"))
    #expect(refusal { $0["verified"] = [String]() }.contains("Give `verified`"))
    #expect(refusal { $0["intent"] = nil }.contains("Give `intent`"))
    #expect(refusal { $0["family"] = nil }.contains("Give `family`"))
    #expect(refusal { $0["framing"] = "Two\nlines" }.contains("Give `framing`"))
}

private let guideDiagram = (try? String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .appendingPathComponent("../../core/fixtures/diagrams/guide.svg"), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

/// A diagram is checked by the renderer's own parser: the guide's example passes, and what the
/// renderer can't draw is refused with its reason.
@Test func aDiagramIsCheckedByWhatDrawsIt() throws {
    let diagram: [String: Any] = ["claim": "The answer goes to the core", "evidence": ["type": "diagram", "svg": guideDiagram], "reference": "Before, the Mac answered alone."]
    let draft = try DecisionDraft(arguments { $0["cards"] = [diagram] })
    #expect(draft.cards.first?.kind == "diagram" && draft.cards.first?.target == guideDiagram)
    #expect(refusal { $0["cards"] = [["claim": "x", "evidence": ["type": "diagram"], "reference": "r"]] }.contains("give the diagram's SVG in `svg`"))
    #expect(refusal { $0["cards"] = [["claim": "x", "evidence": ["type": "diagram", "svg": "<svg viewBox='0 0 9 9'><image/></svg>"], "reference": "r"]] }
        .contains("Card 1: the diagram can't be drawn. `<image>` isn't drawn"))
    #expect(refusal { $0["cards"] = [["claim": "x", "evidence": ["type": "diagram", "svg": guideDiagram]]] }.contains("evaluated in a vacuum"))
}

/// The drafts both cores check (`core/fixtures/decisions/drafts.json`): each is taken as the
/// fixture says, or refused for the same reason, here and in the Rust core.
@Test func theSharedDraftsAreTakenOrRefusedAlike() throws {
    let data = try Data(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("../../core/fixtures/decisions/drafts.json"))
    let fixture = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    let base = try #require(fixture["base"] as? [String: Any])
    let cases = try #require(fixture["cases"] as? [[String: Any]])
    #expect(cases.count > 20)
    for item in cases {
        let name = item["name"] as? String ?? ""
        var arguments = base
        for (key, value) in item["set"] as? [String: Any] ?? [:] { arguments[key] = value is NSNull ? nil : value }
        do {
            let draft = try DecisionDraft(arguments)
            let taken: [String: Any] = [
                "family": draft.family, "framing": draft.framing, "question": draft.ask.question, "variants": draft.ask.variants.map(\.title),
                "verified": draft.verified, "blocking": draft.blocking, "final": draft.final,
                "cards": draft.cards.map { card -> [String: Any] in
                    ["claim": card.claim, "kind": card.kind, "before": card.before ?? NSNull(), "target": card.target,
                     "reference": card.reference ?? NSNull(), "pins": card.pins.map { [$0.x, $0.y, $0.question] as [Any] }]
                },
            ]
            #expect(item["refused"] is NSNull, "\(name) was taken")
            #expect(NSDictionary(dictionary: taken).isEqual(to: item["taken"] as? [String: Any] ?? [:]), "\(name)")
        } catch let refused as DecisionDraft.Refused {
            #expect(refused.reason == item["refused"] as? String, "\(name)")
        }
    }
}
