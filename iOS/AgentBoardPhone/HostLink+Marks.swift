import Foundation
import UIKit

extension HostLink {
    /// Writes `data` as `file` into the host's pictures folder, whole or not at all: it is written beside the name and
    /// moved in. False when the name isn't one of ours, the picture is too large, or it could not be written.
    func storePicture(_ data: Data, as file: String) async -> Bool {
        guard ImageMarks.isMarkedName(file), data.count <= ImageMarks.maximumBytes else { return false }
        if dataFolder == nil, let ran = await run("agentboard", ["data-folder"]), ran.status == 0 {
            let path = String(decoding: ran.output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if path.hasPrefix("/") { dataFolder = path }
        }
        guard let folder = dataFolder else { return false }
        let destination = folder + "/images/" + file
        let script = "mkdir -p \"$(dirname \"$1\")\" && cat > \"$1.part\" && mv -f \"$1.part\" \"$1\" || { rm -f \"$1.part\"; exit 1; }"
        // The script removes its own half-written copy on failure; the name itself may be a picture an earlier message points at.
        if let ran = await run("sh", ["-c", script, "sh", destination], input: data), ran.status == 0 { return true }
        return false
    }

    /// The marks being drawn on `item`: the same state each time it is opened, so a send still going shows when it is reopened.
    func marks(of item: Media) -> ImageMarks {
        if let state = imageMarks[item.id], state.file == item.file { return state }
        let state = ImageMarks(file: item.file, image: item.id)
        imageMarks[item.id] = state
        return state
    }

    /// Sends the kept marks of `item` to `agent`, as the Mac does: a copy of the picture with them numbered goes to the
    /// host, the agent is connected to the picture, and it gets the areas and remarks. The marks are cleared once sent.
    func sendMarks(_ state: ImageMarks, of item: Media, picture: CGImage, pixelSize: CGSize, to agent: Card) async {
        let marks = state.kept
        guard !marks.isEmpty, !state.sending else { return }
        state.failure = nil
        guard let png = ImageMarks.render(picture, marks: marks, pixelSize: pixelSize) else {
            state.failure = "Couldn't draw the marks on the picture. Nothing was sent."
            return
        }
        state.sending = true
        let file = ImageMarks.fileName(for: png)
        guard await storePicture(png, as: file) else {
            state.sending = false
            state.failure = "Couldn't send the picture to \(host.name). Nothing was sent."
            return
        }
        drawLine(from: item.id, to: agent.id)
        send(BoardSay.deliver(from: item.id, text: ImageMarks.message(for: marks, on: BoardMention(name: item.name, type: "image", id: item.id),
                                                                      pixelSize: pixelSize, marked: file), to: agent.id))
        lastMarkedAgent = agent.id
        state.marks = []
        state.selected = nil
        state.marking = false
        state.sent = marks.count == 1 ? "Sent 1 annotation to \(agent.name)" : "Sent \(marks.count) annotations to \(agent.name)"
        state.sending = false
        try? await Task.sleep(for: .seconds(2.5))
        state.sent = nil
    }
}
