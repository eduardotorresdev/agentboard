import TerminalCore
import XCTest
@testable import AgentBoardPhone

final class TerminalScrollTests: XCTestCase {
    /// A drag moves by points over the row height; down (positive) reaches older output, within the history.
    func testADragMovesByRowsWithinTheHistory() {
        var scroll = TerminalScroll()
        scroll.bounds = 0...10
        scroll.drag(by: 34, rowHeight: 17)
        XCTAssertEqual(scroll.offset, 2, accuracy: 0.0001)
        scroll.drag(by: -8.5, rowHeight: 17)
        XCTAssertEqual(scroll.offset, 1.5, accuracy: 0.0001)
        scroll.drag(by: 1000, rowHeight: 17)
        XCTAssertEqual(scroll.offset, 10)
        scroll.drag(by: -1000, rowHeight: 17)
        XCTAssertEqual(scroll.offset, 0)
    }

    /// A slow release springs onto the nearest whole row.
    func testASlowReleaseSettlesOnTheNearestRow() {
        var scroll = TerminalScroll()
        scroll.bounds = 0...100
        scroll.drag(by: 17 * 3.4, rowHeight: 17)
        scroll.release(pointsPerSecond: 0, rowHeight: 17)
        run(&scroll)
        XCTAssertEqual(scroll.offset, 3)
        XCTAssertFalse(scroll.isMoving)
    }

    /// A fling coasts on (as a scroll view decelerates), further for a faster one, and stops on a whole row.
    func testAFlingCoastsAndStopsOnAWholeRow() {
        func fling(_ speed: CGFloat) -> CGFloat {
            var scroll = TerminalScroll()
            scroll.bounds = 0...1000
            scroll.drag(by: 17 * 5, rowHeight: 17)
            scroll.release(pointsPerSecond: speed, rowHeight: 17)
            run(&scroll)
            XCTAssertEqual(scroll.offset, scroll.offset.rounded())
            return scroll.offset
        }
        let slow = fling(500), fast = fling(2000)
        XCTAssertGreaterThan(slow, 5)
        XCTAssertGreaterThan(fast, slow)
        // About v / (1 - 0.998) / 1000 rows: a scroll view's projection.
        XCTAssertEqual(fast - 5, 2000 / 17 * 0.5, accuracy: 6)
    }

    /// A fling toward live output stops at the bottom.
    func testAFlingStopsAtLiveOutput() {
        var scroll = TerminalScroll()
        scroll.bounds = 0...50
        scroll.drag(by: 17 * 4, rowHeight: 17)
        scroll.release(pointsPerSecond: -5000, rowHeight: 17)
        run(&scroll)
        XCTAssertEqual(scroll.offset, 0)
    }

    private func run(_ scroll: inout TerminalScroll) {
        for _ in 0..<1200 where scroll.isMoving { scroll.step(1.0 / 120) }
    }

    // MARK: Wheel reports

    func testWheelReportsFollowTheProgramsEncoding() {
        let terminal = Terminal(cols: 80, rows: 24)
        XCTAssertFalse(terminal.takesWheel)
        XCTAssertEqual(terminal.wheelReports(2, column: 2, row: 1), [])

        terminal.feed("\u{1b}[?9h")  // X10 reports presses only, no wheel
        XCTAssertFalse(terminal.takesWheel)
        XCTAssertEqual(terminal.wheelReports(1, column: 2, row: 1), [])

        terminal.feed("\u{1b}[?1000h")  // normal tracking, X10 encoding
        XCTAssertTrue(terminal.takesWheel)
        XCTAssertEqual(terminal.wheelReports(1, column: 2, row: 1), [0x1B, 0x5B, 0x4D, 64 + 32, 3 + 32, 2 + 32])
        XCTAssertEqual(terminal.wheelReports(-1, column: 2, row: 1), [0x1B, 0x5B, 0x4D, 65 + 32, 3 + 32, 2 + 32])

        terminal.feed("\u{1b}[?1006h")  // SGR
        XCTAssertEqual(String(decoding: terminal.wheelReports(2, column: 2, row: 1), as: UTF8.self), "\u{1b}[<64;3;2M\u{1b}[<64;3;2M")
        XCTAssertEqual(String(decoding: terminal.wheelReports(-1, column: 0, row: 0), as: UTF8.self), "\u{1b}[<65;1;1M")
        XCTAssertEqual(terminal.wheelReports(0, column: 0, row: 0), [])
    }

    // MARK: History view

    /// The scrolled view shows scrollback lines, then the screen's first rows, with their colors.
    func testTheHistoryViewShowsScrollbackThenTheScreen() {
        let terminal = Terminal(cols: 20, rows: 3)
        terminal.feed((1...8).map { "line \($0)" }.joined(separator: "\r\n"))
        terminal.feed("\r\n\u{1b}[1;31mred\u{1b}[0m")
        // Screen: line 7, line 8, red; scrollback: line 1 ... line 6.
        XCTAssertEqual(terminal.scrollback.count, 6)
        let view = Terminal(cols: 20, rows: 4, scrollback: 0)
        terminal.render(from: 4, into: view)  // two rows up, plus the row above
        XCTAssertEqual(view.screenText(), ["line 5", "line 6", "line 7", "line 8"])
        terminal.render(from: 6, into: view)
        XCTAssertEqual(view.screenText(), ["line 7", "line 8", "red", ""])
        XCTAssertEqual(view.cell(column: 0, row: 2), terminal.cell(column: 0, row: 2))
        terminal.render(from: -1, into: view)
        XCTAssertEqual(view.screenText(), ["", "line 1", "line 2", "line 3"])
    }

    func testTheGridIsWhatFitsAtOneToOne() {
        // 369 x 300 points at 3x, cells 22 x 43 pixels: 1107 / 22 = 50 columns, 900 / 43 = 20 rows.
        let grid = TerminalGrid.fit(CGSize(width: 369, height: 300), scale: 3, cell: (22, 43))
        XCTAssertEqual(grid?.cols, 50)
        XCTAssertEqual(grid?.rows, 20)
    }

    func testTheGridKeepsItsMinimumsAndSkipsAnEmptyView() {
        let tiny = TerminalGrid.fit(CGSize(width: 30, height: 20), scale: 3, cell: (22, 43))
        XCTAssertEqual(tiny?.cols, TerminalGrid.minimum.cols)
        XCTAssertEqual(tiny?.rows, TerminalGrid.minimum.rows)
        XCTAssertNil(TerminalGrid.fit(.zero, scale: 3, cell: (22, 43)))
        XCTAssertNil(TerminalGrid.fit(CGSize(width: 100, height: 100), scale: 3, cell: (0, 43)))
    }
}
