import Orchestration
import SwiftUI

/// The sketch tools, floating at the canvas's leading edge.
struct SketchToolbar: View {
    let board: BoardController

    var body: some View {
        VStack(spacing: 2) {
            tool(.select, "cursorarrow", L("Select (V)"), L("Select: click or drag a box to pick items, then move, resize or turn them."))
            tool(.hand, "hand.raised", L("Hand (H)"), L("Hand: drag to move around the board."))
            tool(.pen, "scribble", L("Draw (D)"), L("Draw: freehand lines."))
            tool(.highlighter, "highlighter", L("Highlight (Shift-D)"), L("Highlight: a wide, see-through stroke."))
            tool(.eraser, "eraser", L("Eraser (E)"), L("Eraser: drag over items to remove them."))
            tool(.arrow, "arrow.up.right", L("Arrow (A)"), L("Arrow: drag from one item or card to another; it follows them when they move."))
            tool(.line, "line.diagonal", L("Line (L)"), L("Line: a straight line; Shift keeps it to 45°."))
            tool(.text, "textformat", L("Text (T)"), L("Text: click to write a label."))
            tool(.geo, Self.symbol(board.sketchStyle.geo), L("Shape (R)"), L("Shape: drag a rectangle, ellipse or other shape; Shift keeps it even."))
            tool(.frame, "rectangle.dashed", L("Frame (F)"), L("Frame: a named area; what lies in it moves with it."))
            tool(.laser, "wand.and.rays", L("Laser (K)"), L("Laser: point at things; the trail fades on its own."))
        }
        .font(.system(size: 15, weight: .medium))
        .padding(5)
        .modifier(CanvasPill())
    }

    private func tool(_ tool: SketchTool, _ symbol: String, _ name: String, _ help: String) -> some View {
        Button { board.sketchTool = tool } label: { Image(systemName: symbol) }
            .buttonStyle(ToolbarButtonStyle(icon: true, active: board.sketchTool == tool))
            .accessibilityLabel(name)
            .help(help)
    }

    static func symbol(_ kind: SketchItem.Kind) -> String {
        switch kind {
        case .ellipse: "circle"
        case .diamond: "diamond"
        case .triangle: "triangle"
        case .star: "star"
        default: "square"
        }
    }
}

/// The style of the next item, and of the selected ones, at the canvas's trailing edge.
struct SketchStylePanel: View {
    let board: BoardController

    var body: some View {
        let style = board.sketchStyle
        VStack(spacing: 2) {
            grid {
            ForEach(SketchItem.colors, id: \.self) { name in
                Button { board.setSketchStyle { $0.color = name } } label: {
                    Circle().fill(Theme.color(SketchRenderer.hex(name))).frame(width: 16, height: 16)
                }
                .buttonStyle(ToolbarButtonStyle(icon: true, active: style.color == name))
                .accessibilityLabel(Self.colorName(name))
                .help(Self.colorName(name))
            }
            }
            group {
                choice(style.fill == nil, "square", L("No fill"), L("No fill: only the outline.")) { $0.fill = nil }
                choice(style.fill == "semi", "square.lefthalf.filled", L("Light fill"), L("Light fill: a see-through tint of the color.")) { $0.fill = "semi" }
                choice(style.fill == "solid", "square.fill", L("Solid fill"), L("Solid fill: the shape filled with its color.")) { $0.fill = "solid" }
            }
            group {
                choice(style.dash == nil, "line.diagonal", L("Solid line"), L("Solid line: one unbroken line.")) { $0.dash = nil }
                choice(style.dash == "dashed", "line.3.horizontal", L("Dashed line"), L("Dashed line: short strokes with gaps.")) { $0.dash = "dashed" }
                choice(style.dash == "dotted", "ellipsis", L("Dotted line"), L("Dotted line: a row of dots.")) { $0.dash = "dotted" }
                choice(style.dash == "draw", "scribble.variable", L("Hand-drawn line"), L("Hand-drawn line: a slightly wobbly stroke, as if sketched.")) { $0.dash = "draw" }
            }
            group {
                ForEach(Array(["S", "M", "L", "XL"].enumerated()), id: \.offset) { index, label in
                    Button { board.setSketchStyle { $0.size = index } } label: { Text(verbatim: label).font(.system(size: 12, weight: .semibold)) }
                        .buttonStyle(ToolbarButtonStyle(icon: true, active: style.size == index))
                        .accessibilityLabel(L("Size \(label)"))
                        .help(L("Size \(label): line width and text size."))
                }
            }
            if board.sketchTool == .geo || board.sketchSelection > 0 {
                group {
                    ForEach([SketchItem.Kind.rect, .ellipse, .diamond, .triangle, .star], id: \.self) { kind in
                        choice(style.geo == kind, SketchToolbar.symbol(kind), Self.shapeName(kind), Self.shapeName(kind)) { $0.geo = kind }
                    }
                }
            }
        }
        .font(.system(size: 14, weight: .medium))
        .padding(5)
        .modifier(CanvasPill())
    }

    private func group<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        grid(content).padding(.top, 8)
    }

    /// Two columns, so the panel fits short windows.
    private func grid<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        LazyVGrid(columns: Array(repeating: GridItem(.fixed(36), spacing: 2), count: 2), spacing: 2) { content() }
            .frame(width: 74)
    }

    private func choice(_ on: Bool, _ symbol: String, _ name: String, _ help: String, _ change: @escaping (inout SketchStyle) -> Void) -> some View {
        Button { board.setSketchStyle(change) } label: { Image(systemName: symbol) }
            .buttonStyle(ToolbarButtonStyle(icon: true, active: on))
            .accessibilityLabel(name)
            .help(help)
    }

    private static func colorName(_ name: String) -> String {
        switch name {
        case "muted": L("Gray")
        case "accent": L("Blue")
        case "deep": L("Pale blue")
        case "you": L("Amber")
        default: L("White")
        }
    }

    private static func shapeName(_ kind: SketchItem.Kind) -> String {
        switch kind {
        case .ellipse: L("Ellipse")
        case .diamond: L("Diamond")
        case .triangle: L("Triangle")
        case .star: L("Star")
        default: L("Rectangle")
        }
    }
}
