import Foundation
@testable import Orchestration
import Testing

@Test func cancellingTheCallerStopsBlockingGit() async {
    let work = Task {
        try await Git.blocking {
            while true { try Git.run(["--version"]) }
        }
    }
    try? await Task.sleep(for: .milliseconds(200))
    work.cancel()
    await #expect(throws: CancellationError.self) { try await work.value }
}
