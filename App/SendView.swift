import QuickShareKit
import SwiftUI
import UniformTypeIdentifiers

/// Lists devices that can receive right now. Click one to pick files, or drop files on it.
struct SendView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var browser: NearbyDeviceBrowser
    @State private var dropTarget: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let error = model.sendError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 14)
                    .padding(.top, 10)
            }
            if let problem = browser.problem {
                Label(problem, systemImage: "wifi.exclamationmark")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 14)
                    .padding(.top, 10)
            }
            if browser.devices.isEmpty {
                VStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Looking for devices…")
                        .font(.callout.weight(.medium))
                    Text("On your Android phone, open Quick Share settings and set visibility to Everyone, and keep the screen on. It needs to be on the same network as this Mac.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 24)
                .padding(.vertical, 24)
            } else {
                Text("Click a device to choose files, or drop files on it.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 14)
                    .padding(.top, 10)
                    .padding(.bottom, 4)
                ForEach(browser.devices) { device in
                    deviceRow(device)
                }
                .padding(.bottom, 6)
            }
        }
        .onAppear { model.sendError = nil }
    }

    private func deviceRow(_ device: NearbyDevice) -> some View {
        Button {
            model.chooseFilesAndSend(to: device)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: Self.icon(for: device.deviceType))
                    .font(.system(size: 18))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 24)
                Text(device.name)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(dropTarget == device.id ? Color.accentColor.opacity(0.15) : .clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .dropDestination(for: URL.self) { urls, _ in
            let files = urls.filter(\.isFileURL)
            guard !files.isEmpty else { return false }
            model.send(files, to: device)
            return true
        } isTargeted: { targeted in
            dropTarget = targeted ? device.id : (dropTarget == device.id ? nil : dropTarget)
        }
    }

    static func icon(for type: DeviceType) -> String {
        switch type {
        case .tablet: return "ipad"
        case .laptop: return "laptopcomputer"
        case .car: return "car"
        case .xr: return "visionpro"
        default: return "smartphone"
        }
    }
}

// MARK: - Outgoing row

struct OutgoingRow: View {
    @ObservedObject var transfer: OutgoingTransfer

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 18))
                .foregroundStyle(iconColor)
                .frame(width: 24)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 5) {
                Text(transfer.summary)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                detail
            }
            Spacer(minLength: 4)
            if !transfer.state.isFinished {
                Button {
                    transfer.cancel()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Cancel")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var icon: String {
        switch transfer.state {
        case .connecting, .awaitingAcceptance: return SendView.icon(for: transfer.deviceType)
        case .sending: return "arrow.up.circle"
        case .completed: return "checkmark.circle.fill"
        case .declined, .cancelled: return "xmark.circle"
        case .failed: return "exclamationmark.triangle.fill"
        }
    }

    private var iconColor: Color {
        switch transfer.state {
        case .completed: return .green
        case .failed: return .orange
        case .declined, .cancelled: return .secondary
        default: return .accentColor
        }
    }

    @ViewBuilder
    private var detail: some View {
        switch transfer.state {
        case .connecting:
            Text("Connecting to \(transfer.deviceName)…")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .awaitingAcceptance:
            Text("Waiting for \(transfer.deviceName) to accept")
                .font(.caption)
                .foregroundStyle(.secondary)
            if let pin = transfer.pin {
                HStack(spacing: 6) {
                    Image(systemName: "lock.shield")
                        .foregroundStyle(Color.accentColor)
                    Text("PIN on the other device should be:")
                        .font(.caption)
                    Text(pin)
                        .font(.system(.body, design: .monospaced).weight(.semibold))
                        .tracking(2)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .help("If the other device shows a different PIN, cancel. Someone may be intercepting the transfer.")
                .accessibilityElement(children: .combine)
                .accessibilityLabel("PIN on the other device should be \(pin.map(String.init).joined(separator: " "))")
            }
        case .sending:
            ProgressView(value: transfer.fractionCompleted)
                .progressViewStyle(.linear)
            Text(progressText)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(2)
        case .completed:
            Text(doneText("Sent to \(transfer.deviceName)"))
                .font(.caption)
                .foregroundStyle(.secondary)
        case .declined:
            Text("Declined by \(transfer.deviceName)")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .cancelled(let byReceiver):
            Text(byReceiver ? "Cancelled on \(transfer.deviceName)" : "Cancelled")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .failed(let reason):
            Text(reason)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var progressText: String {
        var parts = ["\(format(transfer.bytesSent)) of \(format(transfer.totalBytes)) to \(transfer.deviceName)"]
        if transfer.bytesPerSecond > 1 {
            parts.append("\(format(Int64(transfer.bytesPerSecond)))/s")
        }
        return parts.joined(separator: " · ")
    }

    private func doneText(_ prefix: String) -> String {
        var parts = [prefix]
        if transfer.totalBytes > 0 { parts.append(format(transfer.totalBytes)) }
        if let finished = transfer.finishedAt {
            parts.append(finished.formatted(date: .omitted, time: .shortened))
        }
        return parts.joined(separator: " · ")
    }

    private func format(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
