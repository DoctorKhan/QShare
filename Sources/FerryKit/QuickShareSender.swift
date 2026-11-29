import Combine
import Foundation
import Network

/// Sends files from this Mac to nearby Quick Share receivers found by `NearbyDeviceBrowser`.
public final class QuickShareSender: ObservableObject, @unchecked Sendable {
    public struct Identity: Equatable, Sendable {
        /// The name the receiving device shows.
        public var deviceName: String
        /// 4 alphanumeric characters; use the receiver's so both sides of this Mac match.
        public var endpointID: String

        public init(deviceName: String, endpointID: String) {
            self.deviceName = deviceName
            self.endpointID = EndpointID.isValid(endpointID) ? endpointID : EndpointID.generate()
        }
    }

    /// Newest first. Changes on the main queue.
    @Published public private(set) var transfers: [OutgoingTransfer] = []

    /// Called on the main queue when a transfer reaches a final state.
    public var onFinished: ((OutgoingTransfer) -> Void)?

    public var identity: Identity

    private let queue = DispatchQueue(label: "ferry.sender")
    private var connections: [UUID: OutboundConnection] = [:]
    private var activity: NSObjectProtocol?

    public init(identity: Identity) {
        self.identity = identity
    }

    /// Starts sending `urls` to `device`. Throws (before connecting) if a file can't be sent.
    /// Call on the main queue.
    @discardableResult
    public func send(_ urls: [URL], to device: NearbyDevice) throws -> OutgoingTransfer {
        try send(urls, deviceName: device.name, deviceType: device.deviceType, endpoint: device.endpoint)
    }

    @discardableResult
    func send(_ urls: [URL], deviceName: String, deviceType: DeviceType, endpoint: NWEndpoint) throws -> OutgoingTransfer {
        guard !urls.isEmpty else { throw QSError.io("Choose at least one file to send.") }
        // Under the App Sandbox, picked and dropped files are security-scoped. Hold access
        // open until the connection is gone; it's a no-op for URLs that aren't scoped.
        let scoped = urls.filter { $0.startAccessingSecurityScopedResource() }
        let release = { scoped.forEach { $0.stopAccessingSecurityScopedResource() } }
        let files: [OutgoingFile]
        do {
            files = try urls.map(OutgoingFile.init(url:))
        } catch {
            release()
            throw error
        }
        let transfer = OutgoingTransfer(deviceName: deviceName, deviceType: deviceType, files: files)
        let connection = OutboundConnection(
            endpoint: endpoint,
            identity: .init(deviceName: identity.deviceName, endpointID: identity.endpointID),
            transfer: transfer)
        let id = transfer.id
        connection.onClosed = { [weak self] in
            release()
            self?.queue.async { self?.connections[id] = nil }
        }
        connection.onTransferChanged = { [weak self] transfer in
            guard let self else { return }
            self.updateActivity()
            if transfer.state.isFinished { self.onFinished?(transfer) }
        }
        queue.sync { connections[id] = connection }
        transfers.insert(transfer, at: 0)
        updateActivity()
        connection.start()
        return transfer
    }

    /// Cancels every transfer still in progress.
    public func cancelAll() {
        queue.async { self.connections.values.forEach { $0.abort() } }
    }

    public func clearFinished() {
        DispatchQueue.main.async {
            self.transfers.removeAll { $0.state.isFinished }
        }
    }

    public func remove(_ transfer: OutgoingTransfer) {
        DispatchQueue.main.async {
            guard transfer.state.isFinished else { return }
            self.transfers.removeAll { $0.id == transfer.id }
        }
    }

    /// Keeps the Mac from idle-sleeping while sending.
    private func updateActivity() {
        let busy = transfers.contains { !$0.state.isFinished }
        if busy, activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .idleSystemSleepDisabled],
                reason: "Sending files over Quick Share")
        } else if !busy, let token = activity {
            ProcessInfo.processInfo.endActivity(token)
            activity = nil
        }
    }
}
