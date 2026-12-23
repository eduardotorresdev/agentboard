import ComposerKit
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

    /// The marks being drawn on `item`'s picture at `picture` (0 the top one): the same state each time it is opened, so
    /// a send still going shows when it is reopened.
    func marks(of item: Media, picture: Int = 0) -> ImageMarks {
        let pictures = item.pictures
        let file = pictures.indices.contains(picture) ? pictures[picture].file : item.file
        if picture == 0 {
            if let state = imageMarks[item.id], state.file == file { return state }
            let state = ImageMarks(file: file, image: item.id)
            imageMarks[item.id] = state
            return state
        }
        let key = "\(item.id.uuidString)/\(picture)"
        if let state = slideMarks[key], state.file == file { return state }
        let state = ImageMarks(file: file, image: item.id, slide: picture)
        slideMarks[key] = state
        return state
    }

    /// Sends every kept mark on `item` to `agent`, as the Mac does, a gallery's pictures in one message: a copy of each
    /// marked picture with them numbered goes to the host, the agent is connected to the picture, and it gets the areas
    /// and remarks. The marks are cleared once sent; the top picture's state says how it went.
    func sendMarks(of item: Media, to agent: Card) async {
        let pictures = item.pictures
        let states = pictures.indices.map { marks(of: item, picture: $0) }
        guard let state = states.first, !state.sending else { return }
        let marked = states.indices.filter { !states[$0].kept.isEmpty }
        guard !marked.isEmpty else { return }
        state.failure = nil
        state.sending = true
        defer { state.sending = false }
        var slides: [ImageMarks.Slide] = []
        for index in marked {
            let picture = pictures[index], marks = states[index].kept
            guard let image = files[picture.file].flatMap({ UIImage(data: $0) }), let cg = ImageMarksPage.upright(image) else {
                state.failure = "A picture isn't here yet. Nothing was sent."
                return
            }
            let pixels = picture.pixelSize ?? CGSize(width: cg.width, height: cg.height)
            guard let png = ImageMarks.render(cg, marks: marks, pixelSize: pixels) else {
                state.failure = "Couldn't draw the marks on the picture. Nothing was sent."
                return
            }
            let file = ImageMarks.fileName(for: png)
            // A chat's marked copies go as the answer's attachments; a board image's into the pictures folder.
            let marked: String
            if chatGalleries[item.id] != nil {
                guard let path = try? await uploadAttachment(png, named: file) else {
                    state.failure = "Couldn't attach the marked picture. Nothing was sent."
                    return
                }
                marked = path
            } else {
                guard await storePicture(png, as: file) else {
                    state.failure = "Couldn't send the picture to \(host.name). Nothing was sent."
                    return
                }
                marked = file
            }
            slides.append(ImageMarks.Slide(number: index + 1, marks: marks, pixelSize: pixels, marked: marked))
        }
        if let gallery = chatGalleries[item.id] {
            // Back in the chat, to the agent that sent the pictures.
            send(BoardSay.sendChat(gallery.chat, to: agent.id, ImageMarks.chatMessage(for: slides, pictures: pictures.count),
                                   files: slides.map(\.marked), replyTo: gallery.message))
        } else {
            drawLine(from: item.id, to: agent.id)
            let mention = BoardMention(name: item.name, type: "image", id: item.id)
            let text = pictures.count == 1
                ? ImageMarks.message(for: slides[0].marks, on: mention, pixelSize: slides[0].pixelSize, marked: slides[0].marked)
                : ImageMarks.message(for: slides, on: mention, pictures: pictures.count)
            send(BoardSay.deliver(from: item.id, text: text, to: agent.id))
            lastMarkedAgent = agent.id
        }
        for index in marked {
            states[index].marks = []
            states[index].selected = nil
        }
        states.forEach { $0.marking = false }
        let count = slides.reduce(0) { $0 + $1.marks.count }
        state.sent = count == 1 ? "Sent 1 annotation to \(agent.name)" : "Sent \(count) annotations to \(agent.name)"
        try? await Task.sleep(for: .seconds(2.5))
        state.sent = nil
    }
}
