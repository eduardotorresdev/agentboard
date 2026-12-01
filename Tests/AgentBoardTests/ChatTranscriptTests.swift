import XCTest
@testable import AgentBoard

final class ChatTranscriptTests: XCTestCase {
    func testClaudeTranscriptKeepsTextTurnsOnly() {
        let jsonl = [
            #"{"type":"user","message":{"role":"user","content":"Fix the bug"}}"#,
            #"{"type":"assistant","message":{"content":[{"type":"text","text":"On it."},{"type":"tool_use","name":"Bash"}]}}"#,
            #"{"type":"user","message":{"content":[{"type":"tool_result","content":"ok"}]}}"#,
            #"{"type":"user","isMeta":true,"message":{"content":"hidden"}}"#,
            #"{"type":"assistant","isSidechain":true,"message":{"content":[{"type":"text","text":"subagent"}]}}"#,
            #"{"type":"user","message":{"content":"<command-name>/clear</command-name>"}}"#,
            #"{"type":"summary","summary":"x"}"#,
            "not json",
            #"{"type":"assistant","message":{"content":[{"type":"text","text":"Done: https://example.com"}]}}"#,
        ].joined(separator: "\n")
        XCTAssertEqual(ChatTranscript.messages(jsonl), [
            ChatMessage(role: .user, text: "Fix the bug"),
            ChatMessage(role: .agent, text: "On it."),
            ChatMessage(role: .agent, text: "Done: https://example.com"),
        ])
    }

    func testCodexRolloutKeepsMessagesOnly() {
        let jsonl = [
            #"{"type":"session_meta","payload":{"id":"x"}}"#,
            #"{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"<environment_context>cwd</environment_context>"}]}}"#,
            #"{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"Add a test"}]}}"#,
            #"{"type":"event_msg","payload":{"type":"user_message","message":"Add a test"}}"#,
            #"{"type":"response_item","payload":{"type":"function_call","name":"shell"}}"#,
            #"{"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Added."}]}}"#,
        ].joined(separator: "\n")
        XCTAssertEqual(ChatTranscript.messages(jsonl), [
            ChatMessage(role: .user, text: "Add a test"),
            ChatMessage(role: .agent, text: "Added."),
        ])
    }
}
