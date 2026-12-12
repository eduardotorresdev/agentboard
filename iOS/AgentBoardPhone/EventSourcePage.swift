import SwiftUI
import UIKit

/// An event source card, full screen, as the Mac's `EventSourceView`: whether it is getting
/// events, where to post them and the secret that signs them, its channels and its last events.
struct EventSourcePage: View {
    let link: HostLink
    let id: UUID
    @State private var confirmingRegenerate = false
    @State private var copied: String?

    private var source: EventSourceRecord? { link.eventSources.first { $0.id == id } }

    var body: some View {
        ScrollView {
            if let source {
                VStack(alignment: .leading, spacing: 18) {
                    status(source)
                    if let url = source.url { secretRow("URL", value: url, shown: url) }
                    if let secret = source.secret, !secret.isEmpty { secretRow("SECRET", value: secret, shown: String(repeating: "•", count: 16)) }
                    regenerate
                    channels(source)
                    history(source)
                }
                .padding(16)
            } else {
                Text("This source isn't on the board anymore.").font(Theme.Font.body).foregroundStyle(Theme.inkMuted).padding(24)
            }
        }
        .background(Theme.canvas)
        .navigationTitle(source?.name ?? "Events")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func status(_ source: EventSourceRecord) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let last = source.lastEvent {
                Text("Active · last event \(last.formatted(.relative(presentation: .named)))").font(Theme.Font.title).foregroundStyle(Theme.ink)
            } else {
                Text("Waiting for the first event").font(Theme.Font.title).foregroundStyle(Theme.ink)
            }
            Text("\(source.eventsToday) today").font(Theme.Font.caption).foregroundStyle(Theme.inkMuted)
            if let error = source.lastError { Text(error).font(Theme.Font.caption).foregroundStyle(Theme.danger) }
        }
    }

    /// A value to copy without showing it (the secret), or shown as it is (the URL).
    private func secretRow(_ title: String, value: String, shown: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(Theme.Font.eyebrow).tracking(Theme.Font.eyebrowTracking).foregroundStyle(Theme.inkMuted)
            HStack(spacing: 8) {
                Text(shown).font(Theme.Font.mono).foregroundStyle(Theme.ink).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 8)
                Button(copied == title ? "Copied" : "Copy") {
                    UIPasteboard.general.string = value
                    withAnimation(.snappy) { copied = title }
                }
                .buttonStyle(SolidButton(fill: Theme.surfaceDeep, text: Theme.ink))
            }
            .padding(12)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
        }
    }

    private var regenerate: some View {
        VStack(alignment: .leading, spacing: 8) {
            if confirmingRegenerate {
                Text("Regenerate the secret? Programs using the old one get refused until they use the new one.")
                    .font(Theme.Font.caption).foregroundStyle(Theme.inkMuted)
                HStack {
                    Button("Cancel") { withAnimation(.snappy) { confirmingRegenerate = false } }
                        .buttonStyle(SolidButton(fill: Theme.surfaceDeep, text: Theme.ink))
                    Button("Regenerate") {
                        link.send(BoardSay.json(["regenerateEventSecret": ["_0": id.uuidString]]))
                        withAnimation(.snappy) { confirmingRegenerate = false }
                    }
                    .buttonStyle(SolidButton())
                }
            } else {
                Button("Regenerate secret") { withAnimation(.snappy) { confirmingRegenerate = true } }
                    .buttonStyle(SolidButton(fill: Theme.surfaceDeep, text: Theme.ink))
            }
        }
    }

    private func channels(_ source: EventSourceRecord) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("CHANNELS").font(Theme.Font.eyebrow).tracking(Theme.Font.eyebrowTracking).foregroundStyle(Theme.inkMuted)
            let channels = source.channels ?? []
            if channels.isEmpty {
                Text("Channels show up with their first event. Draw a line from the source to an agent to wake it with every channel, or from one channel for only that one.")
                    .font(Theme.Font.caption).foregroundStyle(Theme.inkMuted)
            }
            ForEach(channels) { channel in
                HStack {
                    Image(systemName: "dot.radiowaves.left.and.right").foregroundStyle(Theme.accentText)
                    Text(channel.title.isEmpty ? channel.key : channel.title).font(Theme.Font.body).foregroundStyle(Theme.ink)
                    Spacer()
                }
                .padding(12)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
            }
        }
    }

    private func history(_ source: EventSourceRecord) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("LAST EVENTS").font(Theme.Font.eyebrow).tracking(Theme.Font.eyebrowTracking).foregroundStyle(Theme.inkMuted)
            let entries = source.history ?? []
            if entries.isEmpty { Text("No events yet.").font(Theme.Font.caption).foregroundStyle(Theme.inkMuted) }
            ForEach(Array(entries.enumerated()), id: \.offset) { _, entry in
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(entry.channel).font(Theme.Font.label).foregroundStyle(Theme.ink)
                        Spacer()
                        Text(entry.date.formatted(.relative(presentation: .named))).font(Theme.Font.caption).foregroundStyle(Theme.inkMuted)
                    }
                    Text(entry.summary).font(Theme.Font.body).foregroundStyle(Theme.ink).lineLimit(3)
                    if let error = entry.error { Text(error).font(Theme.Font.caption).foregroundStyle(Theme.danger) }
                    else if !entry.deliveredTo.isEmpty {
                        Text("To \(entry.deliveredTo.joined(separator: ", "))").font(Theme.Font.caption).foregroundStyle(Theme.inkMuted)
                    }
                }
                .padding(12)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
            }
        }
    }
}

extension EventSourceRecord {
    /// Events today, counting `countDay`'s only when it is today, as the Mac's `eventsToday`.
    var eventsToday: Int {
        let parts = Calendar.current.dateComponents([.year, .month, .day], from: Date())
        let today = String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
        return countDay == today ? todayCount ?? 0 : 0
    }
}
