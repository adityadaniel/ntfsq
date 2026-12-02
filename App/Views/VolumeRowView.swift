import NTFSQCore
import SwiftUI

/// One NTFS volume: name, size, device, access badge, actions, and the last error.
struct VolumeRowView: View {
    let model: AppModel
    let volume: NTFSVolume

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "externaldrive.fill")
                .font(.title2)
                .foregroundStyle(.secondary)
                .frame(width: 24)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(volume.displayName)
                        .fontWeight(.medium)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(volume.displayName)
                    Spacer(minLength: 4)
                    AccessBadge(access: volume.access)
                }

                Text(details)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if let operation = model.operation(for: volume) {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.small)
                        Text(operation.progressText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(operation.progressText)
                } else if volume.access == .held {
                    HeldNotice()
                } else {
                    actions
                }

                if let error = model.error(for: volume) {
                    ErrorView(
                        error: error,
                        dismiss: model.canDismissError(for: volume) ? { model.dismissError(for: volume) } : nil
                    )
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(volume.displayName)
    }

    /// "931.5 GB · disk4s1"
    private var details: String {
        var parts: [String] = []
        if let size = volume.sizeBytes {
            parts.append(size.formatted(.byteCount(style: .file)))
        }
        parts.append(volume.bsdName)
        return parts.joined(separator: " · ")
    }

    private var actions: some View {
        let isBusy = model.isBusy(volume)
        return HStack(spacing: 8) {
            if volume.access.isWritable {
                Button("Make Read-Only") { model.makeReadOnly(volume) }
                    .help("Unmount the writable copy and let macOS mount “\(volume.displayName)” read-only again.")
            } else {
                Button("Enable Writing") { model.enableWriting(volume) }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.isBackendMissing)
                    .help(model.isBackendMissing
                        ? "Install the missing components above first."
                        : "Mount “\(volume.displayName)” so you can write to it. You will be asked for your administrator password.")
            }

            Spacer()

            if volume.access.isMounted, volume.mountPoint != nil {
                Button { model.showInFinder(volume) } label: {
                    Label("Show in Finder", systemImage: "folder")
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("Show in Finder")
            }

            Button { model.eject(volume) } label: {
                Label("Eject", systemImage: "eject")
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .help("Eject the disk that holds “\(volume.displayName)”")
        }
        .controlSize(.small)
        .disabled(isBusy)
    }
}

/// Access state as icon plus text, so it never depends on colour alone.
struct AccessBadge: View {
    let access: VolumeAccess

    var body: some View {
        Label(title, systemImage: symbolName)
            .labelStyle(.titleAndIcon)
            .font(.caption.weight(.medium))
            .foregroundStyle(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(tint.opacity(0.12), in: Capsule())
            .fixedSize()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Access: \(title)")
    }

    private var title: String {
        switch access {
        case .readOnly: "Read-only"
        case .readWrite: "Read & Write"
        case .unmounted: "Not mounted"
        case .held: "In use"
        }
    }

    private var symbolName: String {
        switch access {
        case .readOnly: "lock.fill"
        case .readWrite: "pencil"
        case .unmounted: "minus.circle"
        case .held: "hourglass"
        }
    }

    private var tint: Color {
        switch access {
        case .readOnly: .secondary
        case .readWrite: .green
        case .unmounted: .secondary
        case .held: .orange
        }
    }
}

/// Replaces the actions of a held volume: the driver still has the disk, so nothing may
/// start on it and it must not be unplugged. Stays until the driver lets go; there is
/// nothing to dismiss.
private struct HeldNotice: View {
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            ProgressView()
                .controlSize(.small)
            VStack(alignment: .leading, spacing: 2) {
                Text("Finishing writes — don’t unplug")
                    .font(.caption.weight(.semibold))
                Text("The NTFS driver still has this disk. This clears by itself once it lets go. "
                    + "If it does not, run `anylinuxfs status` in Terminal.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Finishing writes. Don’t unplug this disk.")
    }
}

/// A failed operation's title and recovery suggestion. Dismissible only when `dismiss`
/// is set.
private struct ErrorView: View {
    let error: MountError
    let dismiss: (() -> Void)?

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.yellow)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(error.title)
                    .font(.caption.weight(.semibold))
                Text(error.suggestion)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if let dismiss {
                Button(action: dismiss) {
                    Label("Dismiss", systemImage: "xmark")
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("Dismiss")
            }
        }
        .padding(8)
        .background(.yellow.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Error: \(error.title)")
    }
}
