import Foundation
import Testing
@testable import Orchestration

/// A card started under another card counts only toward its own root.
@Test func nestedRootIsLeftToItsOwnTree() {
    let children: [pid_t: [pid_t]] = [1: [2, 3], 3: [4]]
    #expect(ProcessInspector.descendants(of: 1, children: children, stoppingAt: [1, 3]) == [1, 2])
    #expect(ProcessInspector.descendants(of: 3, children: children, stoppingAt: [1, 3]) == [3, 4])
    #expect(ProcessInspector.descendants(of: 1, children: children) == [1, 2, 3, 4])
}
