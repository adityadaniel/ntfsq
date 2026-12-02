import AppKit
import NTFSQCore
import SwiftUI

/// Content of the menu bar window: driver status, volume list, footer.
struct MenuContentView: View {
    @Bindable var model: AppModel
    /// Measured natural height of the volume rows, which sizes their scroll view.
    @State private var volumeListContentHeight: CGFloat = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header

            if case .missing(let components) = model.backendStatus {
                BackendSetupView(
                    components: components,
                    isChecking: model.isCheckingBackend,
                    checkAgain: model.refreshBackendStatus
                )
            }

            if let name = model.ejectedVolumeName {
                EjectNoticeView(volumeName: name, dismiss: model.dismissEjectNotice)
            }

            Divider()

            volumeList

            Divider()

            footer
        }
        .padding(12)
        .frame(width: 340, alignment: .leading)
        // Catch up with changes made outside NTFSQ each time the window opens. Both
        // hooks are used because `onAppear` is not guaranteed to fire on every open of
        // a `.window`-style `MenuBarExtra`; the window becoming key is. The app is an
        // agent with no other windows, so any key window is this one. The model
        // ignores a second call while the first is running.
        .onAppear { model.menuWindowDidOpen() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            model.menuWindowDidOpen()
        }
    }

    /// The tallest the volume list grows before it scrolls, leaving room for the header,
    /// setup panel and footer on small screens.
    private var maxVolumeListHeight: CGFloat {
        let screenHeight = NSScreen.main?.visibleFrame.height ?? 800
        return max(160, min(420, screenHeight - 300))
    }

    // MARK: Sections

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            Text("NTFSQ")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            driverStatus
        }
    }

    @ViewBuilder
    private var driverStatus: some View {
        // Only the first check shows progress here. Re-checks on every window open keep
        // the last answer visible instead of flashing "Checking driver…".
        if model.backendStatus == nil {
            HStack(spacing: 4) {
                ProgressView()
                    .controlSize(.mini)
                Text("Checking driver…")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Checking NTFS driver")
        } else if model.backendStatus?.isReady == true {
            Label("Driver ready", systemImage: "checkmark.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
                .help("The NTFS driver is installed and ready.")
                .accessibilityLabel("NTFS driver ready")
        }
    }

    @ViewBuilder
    private var volumeList: some View {
        if !model.hasLoadedVolumes {
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                Text("Looking for NTFS disks…")
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .accessibilityElement(children: .combine)
        } else if model.volumes.isEmpty {
            VStack(spacing: 6) {
                Image(systemName: "externaldrive")
                    .font(.title)
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
                Text("No NTFS disks connected")
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 16)
        } else {
            // Sized to its content up to `maxVolumeListHeight`, then scrolls, so many
            // partitions cannot make the window taller than the screen. A bare
            // `ScrollView` would take the maximum height even for one disk.
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(Array(model.volumes.enumerated()), id: \.element.id) { index, volume in
                        if index > 0 {
                            Divider()
                        }
                        VolumeRowView(model: model, volume: volume)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.size.height
                } action: { height in
                    volumeListContentHeight = height
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: min(volumeListContentHeight, maxVolumeListHeight))
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle(
                "Enable writing automatically when a disk is connected",
                isOn: $model.enablesWritingAutomatically
            )
            .toggleStyle(.checkbox)
            .help("When a new NTFS disk is connected, NTFSQ tries once to make it writable. "
                + "You are asked for your administrator password each time.")

            if model.hasWritableVolumes {
                // The writable mount belongs to the anylinuxfs VM, not to NTFSQ, so it
                // outlives the app. NTFSQ deliberately does not unmount on quit.
                Text("Writable disks stay writable after NTFSQ quits. Eject them before unplugging.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button("Quit NTFSQ") {
                    NSApplication.shared.terminate(nil)
                }
                .keyboardShortcut("q")
            }
        }
    }
}

/// Confirms a successful eject. Shown only after the eject call returned successfully.
private struct EjectNoticeView: View {
    let volumeName: String
    let dismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
                .accessibilityHidden(true)
            Text("“\(volumeName)” was ejected. You can disconnect it now.")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button(action: dismiss) {
                Label("Dismiss", systemImage: "xmark")
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .help("Dismiss")
        }
        .accessibilityElement(children: .contain)
    }
}
