// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "AgentBoard",
    defaultLocalization: "pt-BR",
    platforms: [.macOS(.v14), .iOS("26.0")],
    products: [
        // Exposed so Benchmarks/ can measure them against the previous engine.
        .library(name: "TerminalCore", targets: ["TerminalCore"]),
        .library(name: "TerminalRenderer", targets: ["TerminalRenderer"]),
        .library(name: "AgentRuntime", targets: ["AgentRuntime"]),
        .library(name: "Connections", targets: ["Connections"]),
        .library(name: "ChatMarkup", targets: ["ChatMarkup"]),
        .library(name: "ComposerKit", targets: ["ComposerKit"]),
        .library(name: "Orchestration", targets: ["Orchestration"]),
    ],
    dependencies: [
        // zstd for the bus lanes (docs/bus.md): Apple's Compression framework has none.
        .package(url: "https://github.com/facebook/zstd", exact: "1.5.7"),
    ],
    targets: [
        // Terminal emulation: parser, screen model, scrollback. No UI or platform code.
        .target(name: "TerminalCore"),
        // Draws TerminalCore screens with Metal: glyph atlas, GPU cell buffers, shaders, and a
        // presenter that renders each terminal into its own surface.
        .target(name: "TerminalRenderer", dependencies: ["TerminalCore"]),
        // Agent processes: what to launch (`AgentProvider`), the PTY, and the session that
        // feeds a terminal and tells the board when something visible changed.
        .target(name: "AgentRuntime", dependencies: ["TerminalCore", .product(name: "libzstd", package: "zstd")]),
        // Lines between board elements and the messages that travel along them: the graph, the
        // bus that delivers, the router that lays the lines out, and the MCP server agents use.
        .target(name: "Connections"),
        // What a chat message's text shows as, on the Mac and the phone alike: markdown and HTML
        // as one attributed text, the agents it names, and the quote a reply carries.
        .target(name: "ChatMarkup"),
        // The field the user writes to agents and chats in, the same view on the Mac and the phone; each
        // app gives it its colors, sizes and what sending or attaching does (`ComposerStyle`, `ComposerTarget`).
        .target(name: "ComposerKit", dependencies: ["AgentRuntime", "ChatMarkup", "Connections"]),
        // What boards share with the core (core/, in Rust): the cards and their records, the
        // board's requests and events, and the app's own git and process helpers.
        .target(name: "Orchestration", dependencies: ["AgentRuntime", "Connections"], resources: [.process("Resources")]),
        // Runs every simulator card's device: the only code that loads Apple's private simulator
        // frameworks, so the app links nothing private (see SimulatorHost).
        .executableTarget(name: "simulator-host", dependencies: ["AgentRuntime"], linkerSettings: [.linkedFramework("Cocoa"), .linkedFramework("QuartzCore")]),
        .executableTarget(
            name: "AgentBoard",
            dependencies: ["TerminalCore", "TerminalRenderer", "AgentRuntime", "Connections", "ChatMarkup", "ComposerKit", "Orchestration"],
            resources: [.process("Resources")]
        ),
        // Gives a test run without AGENTBOARD_HOME (xcodebuild) a temporary data folder, before any test.
        .target(name: "TestEnvironment", path: "Tests/TestEnvironment"),
        .testTarget(name: "TerminalCoreTests", dependencies: ["TerminalCore"]),
        .testTarget(name: "AgentRuntimeTests", dependencies: ["AgentRuntime", "TerminalCore", "TestEnvironment"]),
        .testTarget(name: "ConnectionsTests", dependencies: ["Connections"]),
        .testTarget(name: "ChatMarkupTests", dependencies: ["ChatMarkup"]),
        .testTarget(name: "OrchestrationTests", dependencies: ["Orchestration", "AgentRuntime", "Connections", "TestEnvironment"]),
        .testTarget(name: "TerminalRendererTests", dependencies: ["TerminalRenderer", "TerminalCore"]),
        .testTarget(name: "AgentBoardTests", dependencies: ["AgentBoard", "AgentRuntime", "ComposerKit", "Orchestration", "simulator-host", "TestEnvironment"]),
    ]
)
