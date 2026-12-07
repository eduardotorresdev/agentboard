import SwiftUI

/// Describes a device: start from a preset (which brings its user agent), then change the size
/// or the user agent itself.
struct BrowserDeviceDialog: View {
    let browsers: BrowserStore
    let initial: BrowserDevice
    let isNew: Bool
    let onDone: (BrowserDevice) -> Void

    @Environment(\.dismiss) private var dismiss
    private let presets = BrowserDevice.presets.map { var device = $0; device.title = $0.preset ?? $0.title; return device }
    @State private var start = ""
    @State private var width = ""
    @State private var height = ""
    @State private var userAgent = ""

    private static let sizes = 200...3840

    var body: some View {
        AppDialog(title: isNew ? L("New custom browser") : L("Change device"),
                  subtitle: L("Start from a device, then change what you need.")) {
            VStack(alignment: .leading, spacing: 14) {
                FormRow(label: L("Start from"), message: startMessage) {
                    Picker("", selection: $start) {
                        if !presets.contains(where: { $0.title == start }) { Text(start).tag(start) }
                        ForEach(presets, id: \.title) { Text($0.title).tag($0.title) }
                    }
                    .labelsHidden()
                    .onChange(of: start) { _, name in
                        if let preset = presets.first(where: { $0.title == name }) { fill(from: preset) }
                    }
                }
                FormRow(label: L("Size"), message: sizeMessage, isError: sizeInvalid) {
                    HStack(spacing: 6) {
                        TextField("", text: $width).frame(width: 70)
                        Text("×").foregroundStyle(Theme.inkMuted)
                        TextField("", text: $height).frame(width: 70)
                    }
                }
                FormRow(label: L("User agent"), message: L("What pages see in navigator.userAgent.")) {
                    TextField("", text: $userAgent, axis: .vertical)
                        .lineLimit(2...4)
                        .font(Theme.Font.body.monospaced())
                }
            }
        } footer: {
            Button(L("Cancel"), role: .cancel) { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button(isNew ? L("Add browser") : L("Apply")) {
                onDone(device)
                dismiss()
            }
            .buttonStyle(DialogButtonStyle(prominent: true))
            .keyboardShortcut(.defaultAction)
            .disabled(sizeInvalid)
        }
        .onAppear { fill(from: initial, start: initial.preset ?? "") }
    }

    private var startMessage: String {
        presets.first { $0.title == start }?.mobile == true
            ? L("An approximation of that device: its size and user agent, without touch.")
            : L("Fills in everything below with that device's values.")
    }

    private var sizeInvalid: Bool {
        guard let width = Int(width), let height = Int(height) else { return true }
        return !Self.sizes.contains(width) || !Self.sizes.contains(height)
    }

    private var sizeMessage: String {
        sizeInvalid ? L("Width and height go from 200 to 3840.") : L("Viewport in CSS pixels, width × height.")
    }

    private var device: BrowserDevice {
        let agent = userAgent.trimmingCharacters(in: .whitespacesAndNewlines)
        return BrowserDevice(title: BrowserDevice.customTitle, preset: start.isEmpty ? nil : start,
                             width: Int(width) ?? 1280, height: Int(height) ?? 720, scale: 2,
                             mobile: false, touch: false, userAgent: agent.isEmpty ? nil : agent)
    }

    private func fill(from device: BrowserDevice, start name: String? = nil) {
        if let name { start = name }
        width = String(device.width)
        height = String(device.height)
        userAgent = device.effectiveUserAgent ?? ""
    }
}
