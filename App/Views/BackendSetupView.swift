import AppKit
import NTFSQCore
import SwiftUI

/// Setup panel shown while the NTFS driver is missing: each missing component with its
/// fix text, copy buttons for the commands in it, and "Check Again".
struct BackendSetupView: View {
    let components: [MissingComponent]
    let isChecking: Bool
    let checkAgain: () -> Void

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                Text("NTFSQ can read NTFS disks, but needs these components to write to them:")
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)

                ForEach(components) { component in
                    MissingComponentView(component: component)
                }

                HStack(spacing: 6) {
                    Spacer()
                    if isChecking {
                        ProgressView()
                            .controlSize(.small)
                            .accessibilityLabel("Checking NTFS driver")
                    }
                    Button("Check Again", action: checkAgain)
                        .disabled(isChecking)
                }
            }
            .padding(4)
        } label: {
            Label("Set Up Writing", systemImage: "wrench.and.screwdriver")
                .font(.subheadline.weight(.semibold))
        }
    }
}

private struct MissingComponentView: View {
    let component: MissingComponent
    @State private var copied: String?

    var body: some View {
        let commands = InstallInstructions.commands(in: component.fix)
        let links = InstallInstructions.links(in: component.fix)

        VStack(alignment: .leading, spacing: 4) {
            Text(component.name)
                .font(.callout.weight(.semibold))
            Text(component.fix)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)

            if commands.isEmpty {
                copyButton(for: component.fix, title: "Copy Instructions")
            } else {
                ForEach(commands, id: \.self) { command in
                    HStack(spacing: 6) {
                        Text(command)
                            .font(.caption.monospaced())
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                            .help(command)
                        Spacer(minLength: 4)
                        copyButton(for: command, title: "Copy")
                            .accessibilityLabel("Copy command \(command)")
                    }
                }
            }

            ForEach(links, id: \.self) { url in
                Link(destination: url) {
                    Label("Open \(url.host() ?? url.absoluteString)", systemImage: "safari")
                }
                .font(.caption)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Missing: \(component.name)")
    }

    private func copyButton(for text: String, title: String) -> some View {
        Button {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
            copied = text
            Task {
                try? await Task.sleep(for: .seconds(1.5))
                if copied == text { copied = nil }
            }
        } label: {
            Label(copied == text ? "Copied" : title, systemImage: copied == text ? "checkmark" : "doc.on.doc")
        }
        .controlSize(.small)
        .help("Copy to the clipboard")
    }
}
