import CryptoKit
import Foundation
import Network
import os

/// One connection from this Mac to a receiving device: the client side of the handshake,
/// the introduction, and streaming the files once the other side accepts.
/// Everything here runs on the connection's own serial queue; UI-facing state is
/// published on the main queue.
final class OutboundConnection {
    struct Identity {
        var deviceName: String
        var endpointID: String
    }

    private enum Phase {
        case awaitingServerInit, awaitingConnectionResponse, established, closed
    }

    private final class FileSlot {
        let file: OutgoingFile
        var handle: FileHandle?
        /// Next byte to read and send.
        var offset: Int64 = 0

        init(file: OutgoingFile) { self.file = file }
    }

    static let chunkSize = 512 * 1024
    /// Chunks handed to the network but not yet written out. Bounds memory for large files.
    static let sendWindow = 4
    static let keepAliveInterval: TimeInterval = 10
    static let connectTimeout: TimeInterval = 30
    /// How long the person on the other device has to accept.
    static let acceptanceTimeout: TimeInterval = 120
    static let stallTimeout: TimeInterval = 30
    /// After the last byte is out, how long to wait for the receiver to hang up.
    static let finishGrace: TimeInterval = 15

    /// Called on the connection queue once the connection is gone.
    var onClosed: (() -> Void)?
    /// Called on the main queue after the transfer's state changed.
    var onTransferChanged: ((OutgoingTransfer) -> Void)?

    private let log = Logger(subsystem: "app.qshare.mac", category: "outbound")
    private let tag = String(UUID().uuidString.prefix(4))
    private let queue = DispatchQueue(label: "qshare.outbound")
    private let framed: FramedConnection
    private let identity: Identity
    private let transfer: OutgoingTransfer
    private let slots: [FileSlot]
    private let openedAt = Date()

    private var phase = Phase.awaitingServerInit

    // Handshake
    private var privateKey = P256.KeyAgreement.PrivateKey()
    private var clientInitMessage = Data()
    private var clientFinishMessage = Data()
    private var channel: SecureChannel?

    // Transfer
    private var bytesPayloads: [Int64: Data] = [:]
    private var introducedAt: Date?
    private var accepted = false
    private var finished = false
    private var currentSlot = 0
    private var inFlight = 0
    private var allSentAt: Date?

    // Liveness and progress
    private var timer: DispatchSourceTimer?
    private var lastKeepAliveSent = Date()
    private var lastProgressAt = Date()
    private var sentBytes: Int64 = 0
    private var lastSpeedAt = Date()
    private var lastSpeedBytes: Int64 = 0
    private var speed: Double = 0

    init(endpoint: NWEndpoint, identity: Identity, transfer: OutgoingTransfer) {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 10
        tcp.keepaliveInterval = 5
        tcp.keepaliveCount = 3
        tcp.connectionTimeout = Int(Self.connectTimeout)
        self.framed = FramedConnection(connection: NWConnection(to: endpoint, using: NWParameters(tls: nil, tcp: tcp)))
        self.identity = identity
        self.transfer = transfer
        self.slots = transfer.files.map(FileSlot.init)
    }

    func start() {
        transfer.cancelHandler = { [weak self] in self?.queue.async { self?.cancelByUser() } }
        framed.failWhenWaiting = true
        framed.onFrame = { [weak self] data in self?.receive(data) }
        framed.onClose = { [weak self] error in self?.connectionClosed(error) }
        framed.start(queue: queue)

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 2, repeating: 2)
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        self.timer = timer

        queue.async {
            do {
                try self.sendHello()
            } catch {
                self.fail(error.localizedDescription)
            }
        }
    }

    func abort() {
        queue.async { self.cancelByUser() }
    }

    // MARK: - Handshake

    /// Connection request and UKEY2 client init. Network queues them until the socket is up.
    private func sendHello() throws {
        var request = OfflineFrame()
        request.version = .v1
        request.v1.type = .connectionRequest
        request.v1.connectionRequest.endpointID = identity.endpointID
        request.v1.connectionRequest.endpointName = identity.deviceName
        request.v1.connectionRequest.endpointInfo = EndpointInfo(deviceType: .laptop, name: identity.deviceName).serialized()
        request.v1.connectionRequest.mediums = [.wifiLan]
        framed.send(try request.serializedData())

        var finished = Securegcm_Ukey2ClientFinished()
        finished.publicKey = try Ukey2.serializedPublicKey(privateKey.publicKey)
        var finishMessage = Securegcm_Ukey2Message()
        finishMessage.messageType = .clientFinish
        finishMessage.messageData = try finished.serializedData()
        clientFinishMessage = try finishMessage.serializedData()

        var commitment = Securegcm_Ukey2ClientInit.CipherCommitment()
        commitment.handshakeCipher = .p256Sha512
        commitment.commitment = Data(SHA512.hash(data: clientFinishMessage))
        var clientInit = Securegcm_Ukey2ClientInit()
        clientInit.version = 1
        clientInit.random = Data.random(count: 32)
        clientInit.cipherCommitments = [commitment]
        clientInit.nextProtocol = Ukey2.nextProtocol
        var initMessage = Securegcm_Ukey2Message()
        initMessage.messageType = .clientInit
        initMessage.messageData = try clientInit.serializedData()
        clientInitMessage = try initMessage.serializedData()
        framed.send(clientInitMessage)
        log.notice("[\(self.tag, privacy: .public)] connecting to '\(self.transfer.deviceName, privacy: .public)'")
    }

    private func receive(_ data: Data) {
        do {
            switch phase {
            case .awaitingServerInit: try handleServerInit(data)
            case .awaitingConnectionResponse: try handleConnectionResponse(data)
            case .established: try handleEncrypted(data)
            case .closed: break
            }
        } catch {
            log.error("[\(self.tag, privacy: .public)] error in phase \(String(describing: self.phase), privacy: .public): \(String(describing: error), privacy: .public)")
            fail(error.localizedDescription)
        }
    }

    private func handleServerInit(_ data: Data) throws {
        let message = try Securegcm_Ukey2Message(serializedBytes: data)
        guard message.messageType == .serverInit else {
            throw QSError.protocolViolation("\(transfer.deviceName) refused the secure connection")
        }
        let serverInit = try Securegcm_Ukey2ServerInit(serializedBytes: message.messageData)
        guard serverInit.version == 1, serverInit.handshakeCipher == .p256Sha512 else {
            throw QSError.protocolViolation("Unsupported key exchange from \(transfer.deviceName)")
        }
        let peerKey = try Ukey2.parsePublicKey(serverInit.publicKey)
        framed.send(clientFinishMessage)

        let keys = try Ukey2.deriveKeys(
            privateKey: privateKey, peerKey: peerKey,
            clientInitMessage: clientInitMessage, serverInitMessage: data, role: .client)
        channel = SecureChannel(keys: keys)

        var response = OfflineFrame()
        response.version = .v1
        response.v1.type = .connectionResponse
        response.v1.connectionResponse.response = .accept
        response.v1.connectionResponse.status = 0
        response.v1.connectionResponse.osInfo.type = .apple
        framed.send(try response.serializedData())
        log.notice("[\(self.tag, privacy: .public)] key exchange finished")
        phase = .awaitingConnectionResponse
    }

    private func handleConnectionResponse(_ data: Data) throws {
        let frame = try OfflineFrame(serializedBytes: data)
        guard frame.v1.type == .connectionResponse else {
            throw QSError.protocolViolation("Expected a connection response")
        }
        guard frame.v1.connectionResponse.response != .reject else {
            finish(.declined)
            return close()
        }
        phase = .established
        log.notice("[\(self.tag, privacy: .public)] encrypted channel established")
        let pin = channel?.pin
        publish { $0.pin = pin; $0.state = .awaitingAcceptance }
        try sendSharing { frame in
            frame.type = .pairedKeyEncryption
            frame.pairedKeyEncryption.secretIDHash = Data.random(count: 6)
            frame.pairedKeyEncryption.signedData = Data.random(count: 72)
        }
    }

    // MARK: - Encrypted frames

    private func handleEncrypted(_ data: Data) throws {
        guard let channel else { throw QSError.crypto("No encryption keys") }
        let frame = try OfflineFrame(serializedBytes: try channel.open(data))
        switch frame.v1.type {
        case .payloadTransfer:
            try handlePayloadTransfer(frame.v1.payloadTransfer)
        case .keepAlive:
            if !frame.v1.keepAlive.ack { sendKeepAlive(ack: true) }
        case .disconnection:
            log.notice("[\(self.tag, privacy: .public)] receiver sent disconnection")
            settleOnHangUp()
            close()
        default:
            log.notice("[\(self.tag, privacy: .public)] ignoring offline frame type \(frame.v1.type.rawValue, privacy: .public)")
        }
    }

    private func handlePayloadTransfer(_ payload: Location_Nearby_Connections_PayloadTransferFrame) throws {
        switch payload.packetType {
        case .control:
            let event = payload.controlMessage.event
            if event == .payloadCanceled || event == .payloadError, !finished {
                finish(.cancelled(byReceiver: true))
                close()
            }
        case .data:
            guard payload.payloadHeader.type == .bytes else { return }
            let id = payload.payloadHeader.id
            var buffer = bytesPayloads[id] ?? Data()
            guard buffer.count + payload.payloadChunk.body.count <= InboundConnection.maxBytesPayload else {
                throw QSError.protocolViolation("Control message is too large")
            }
            buffer.append(payload.payloadChunk.body)
            if payload.payloadChunk.flags & 1 != 0 {
                bytesPayloads[id] = nil
                try handleSharingFrame(try SharingFrame(serializedBytes: buffer).v1)
            } else {
                bytesPayloads[id] = buffer
            }
        default:
            break
        }
    }

    private func handleSharingFrame(_ frame: Sharing_Nearby_V1Frame) throws {
        log.notice("[\(self.tag, privacy: .public)] sharing frame type \(frame.type.rawValue, privacy: .public)")
        switch frame.type {
        case .pairedKeyEncryption:
            try sendSharing { reply in
                reply.type = .pairedKeyResult
                reply.pairedKeyResult.status = .unable
            }
        case .pairedKeyResult:
            try sendIntroduction()
        case .response:
            try handleResponse(frame.connectionResponse)
        case .cancel:
            if !finished { finish(.cancelled(byReceiver: true)) }
            close()
        default:
            break
        }
    }

    private func sendIntroduction() throws {
        guard introducedAt == nil else { return }
        introducedAt = Date()
        try sendSharing { frame in
            frame.type = .introduction
            frame.introduction.fileMetadata = transfer.files.map { file in
                var meta = Sharing_Nearby_FileMetadata()
                meta.name = file.name
                meta.type = file.kind
                meta.payloadID = file.id
                meta.size = file.size
                meta.mimeType = file.mimeType
                meta.id = Int64.random(in: 1...Int64.max)
                meta.attachmentHash = file.attachmentHash
                return meta
            }
        }
        log.notice("[\(self.tag, privacy: .public)] introduced \(self.slots.count, privacy: .public) file(s)")
    }

    private func handleResponse(_ response: Sharing_Nearby_ConnectionResponseFrame) throws {
        guard introducedAt != nil, !accepted, !finished else { return }
        let name = transfer.deviceName
        switch response.status {
        case .accept:
            accepted = true
            var resumed: Int64 = 0
            for slot in slots {
                let existing = response.attachmentDetails[slot.file.attachmentHash]?.fileAttachmentDetails.receiverExistingFileSize ?? 0
                if existing > 0, existing <= slot.file.size {
                    slot.offset = existing
                    resumed += existing
                }
            }
            sentBytes = resumed
            lastSpeedBytes = resumed
            lastProgressAt = Date()
            lastSpeedAt = Date()
            log.notice("[\(self.tag, privacy: .public)] accepted; resuming \(resumed, privacy: .public) bytes")
            publish { $0.resumedBytes = resumed; $0.bytesSent = resumed; $0.state = .sending }
            pump()
        case .reject:
            finish(.declined)
            sendDisconnectionAndClose()
        case .notEnoughSpace:
            finish(.failed("\(name) doesn't have enough free space"))
            sendDisconnectionAndClose()
        case .unsupportedAttachmentType:
            finish(.failed("\(name) can't receive this kind of file"))
            sendDisconnectionAndClose()
        case .timedOut:
            finish(.failed("\(name) didn't answer in time"))
            sendDisconnectionAndClose()
        default:
            finish(.failed("\(name) refused the transfer"))
            sendDisconnectionAndClose()
        }
    }

    // MARK: - Files

    /// Keeps up to `sendWindow` chunks in flight, reading the files sequentially.
    private func pump() {
        guard accepted, !finished, phase == .established else { return }
        do {
            while inFlight < Self.sendWindow, currentSlot < slots.count {
                let slot = slots[currentSlot]
                let file = slot.file
                if slot.handle == nil {
                    let handle = try FileHandle(forReadingFrom: file.url)
                    try handle.seek(toOffset: UInt64(slot.offset))
                    slot.handle = handle
                }
                let remaining = file.size - slot.offset
                if remaining > 0 {
                    let wanted = Int(min(Int64(Self.chunkSize), remaining))
                    guard let body = try slot.handle?.read(upToCount: wanted), !body.isEmpty else {
                        throw QSError.io("“\(file.name)” changed while it was being sent")
                    }
                    let offset = slot.offset
                    slot.offset += Int64(body.count)
                    try sendFileChunk(file, offset: offset, body: body, last: false)
                } else {
                    try sendFileChunk(file, offset: file.size, body: Data(), last: true)
                    try? slot.handle?.close()
                    slot.handle = nil
                    currentSlot += 1
                }
            }
        } catch {
            fail(error.localizedDescription)
            return
        }
        if currentSlot == slots.count, inFlight == 0, allSentAt == nil {
            allSentAt = Date()
            log.notice("[\(self.tag, privacy: .public)] all data sent; waiting for receiver")
            publishProgress(force: true)
        }
    }

    private func sendFileChunk(_ file: OutgoingFile, offset: Int64, body: Data, last: Bool) throws {
        guard let channel else { throw QSError.crypto("No encryption keys") }
        var frame = OfflineFrame()
        frame.version = .v1
        frame.v1.type = .payloadTransfer
        frame.v1.payloadTransfer.packetType = .data
        frame.v1.payloadTransfer.payloadHeader.id = file.id
        frame.v1.payloadTransfer.payloadHeader.type = .file
        frame.v1.payloadTransfer.payloadHeader.totalSize = file.size
        frame.v1.payloadTransfer.payloadHeader.isSensitive = false
        frame.v1.payloadTransfer.payloadHeader.fileName = file.name
        frame.v1.payloadTransfer.payloadChunk.offset = offset
        frame.v1.payloadTransfer.payloadChunk.flags = last ? 1 : 0
        frame.v1.payloadTransfer.payloadChunk.body = body
        let sealed = try channel.seal(try frame.serializedData())
        inFlight += 1
        let count = Int64(body.count)
        framed.send(sealed) { [weak self] in
            guard let self else { return }
            self.inFlight -= 1
            self.sentBytes += count
            self.lastProgressAt = Date()
            self.publishProgress(force: false)
            self.pump()
        }
    }

    private func publishProgress(force: Bool) {
        let now = Date()
        let elapsed = now.timeIntervalSince(lastSpeedAt)
        guard force || elapsed >= 0.2 else { return }
        if elapsed > 0.05 {
            let instantaneous = Double(sentBytes - lastSpeedBytes) / elapsed
            speed = speed == 0 ? instantaneous : speed * 0.7 + instantaneous * 0.3
            lastSpeedAt = now
            lastSpeedBytes = sentBytes
        }
        let bytes = sentBytes
        let currentSpeed = allSentAt == nil ? speed : 0
        DispatchQueue.main.async {
            self.transfer.bytesSent = bytes
            self.transfer.bytesPerSecond = currentSpeed
        }
    }

    // MARK: - Ending

    /// The receiver hung up. That's success once every byte went out.
    private func settleOnHangUp() {
        guard !finished else { return }
        if allSentAt != nil {
            finish(.completed)
        } else if accepted {
            finish(.failed("\(transfer.deviceName) stopped receiving before the transfer finished"))
        } else if introducedAt != nil {
            finish(.cancelled(byReceiver: true))
        } else {
            finish(.failed("\(transfer.deviceName) closed the connection"))
        }
    }

    private func finish(_ state: OutgoingState) {
        guard !finished else { return }
        finished = true
        log.notice("[\(self.tag, privacy: .public)] transfer finished: \(String(describing: state), privacy: .public) after \(self.sentBytes, privacy: .public) bytes")
        for slot in slots {
            try? slot.handle?.close()
            slot.handle = nil
        }
        let bytes = sentBytes
        publish {
            $0.bytesSent = state == .completed ? max(bytes, $0.totalBytes) : bytes
            $0.bytesPerSecond = 0
            $0.finishedAt = Date()
            $0.state = state
        }
    }

    private func fail(_ message: String) {
        log.error("[\(self.tag, privacy: .public)] failing: \(message, privacy: .public)")
        finish(.failed(message))
        sendDisconnectionAndClose()
    }

    private func cancelByUser() {
        guard !finished else { return }
        if phase == .established {
            try? sendSharing { $0.type = .cancel }
        }
        finish(.cancelled(byReceiver: false))
        sendDisconnectionAndClose()
    }

    private func sendDisconnectionAndClose() {
        guard phase == .established, let channel else { return close() }
        var frame = OfflineFrame()
        frame.version = .v1
        frame.v1.type = .disconnection
        if let data = try? frame.serializedData(), let sealed = try? channel.seal(data) {
            framed.send(sealed) { [weak self] in self?.close() }
            queue.asyncAfter(deadline: .now() + 2) { [weak self] in self?.close() }
        } else {
            close()
        }
    }

    private func close() {
        guard phase != .closed else { return }
        framed.close()
    }

    private func connectionClosed(_ error: Error?) {
        log.notice("[\(self.tag, privacy: .public)] connection closed in phase \(String(describing: self.phase), privacy: .public): \(error.map { String(describing: $0) } ?? "clean", privacy: .public)")
        let wasEstablished = phase == .established
        phase = .closed
        timer?.cancel()
        timer = nil
        if !finished {
            if wasEstablished {
                settleOnHangUp()
            } else {
                finish(.failed("Couldn't connect to \(transfer.deviceName)"))
            }
        }
        onClosed?()
        onClosed = nil
    }

    private func tick() {
        let now = Date()
        switch phase {
        case .closed:
            return
        case .established:
            if now.timeIntervalSince(lastKeepAliveSent) >= Self.keepAliveInterval {
                sendKeepAlive(ack: false)
            }
            if let allSentAt {
                if now.timeIntervalSince(allSentAt) > Self.finishGrace {
                    finish(.completed)
                    sendDisconnectionAndClose()
                }
            } else if accepted {
                publishProgress(force: true)
                if now.timeIntervalSince(lastProgressAt) > Self.stallTimeout {
                    fail("The transfer to \(transfer.deviceName) stalled")
                }
            } else if let introducedAt, now.timeIntervalSince(introducedAt) > Self.acceptanceTimeout {
                try? sendSharing { $0.type = .cancel }
                finish(.failed("\(transfer.deviceName) didn't answer in time"))
                sendDisconnectionAndClose()
            }
        default:
            if now.timeIntervalSince(openedAt) > Self.connectTimeout {
                fail("Couldn't connect to \(transfer.deviceName)")
            }
        }
    }

    // MARK: - Sending

    private func sendKeepAlive(ack: Bool) {
        lastKeepAliveSent = Date()
        var frame = OfflineFrame()
        frame.version = .v1
        frame.v1.type = .keepAlive
        frame.v1.keepAlive.ack = ack
        try? sendEncrypted(frame)
    }

    private func sendEncrypted(_ frame: OfflineFrame) throws {
        guard let channel, phase == .established else { return }
        framed.send(try channel.seal(try frame.serializedData()))
    }

    /// Sends a sharing-layer frame as a "bytes" payload: the data, then an empty last chunk.
    private func sendSharing(_ build: (inout Sharing_Nearby_V1Frame) -> Void) throws {
        var sharing = SharingFrame()
        sharing.version = .v1
        build(&sharing.v1)
        let data = try sharing.serializedData()

        var frame = OfflineFrame()
        frame.version = .v1
        frame.v1.type = .payloadTransfer
        frame.v1.payloadTransfer.packetType = .data
        frame.v1.payloadTransfer.payloadHeader.id = Int64.random(in: 1...Int64.max)
        frame.v1.payloadTransfer.payloadHeader.type = .bytes
        frame.v1.payloadTransfer.payloadHeader.totalSize = Int64(data.count)
        frame.v1.payloadTransfer.payloadHeader.isSensitive = false
        frame.v1.payloadTransfer.payloadChunk.offset = 0
        frame.v1.payloadTransfer.payloadChunk.flags = 0
        frame.v1.payloadTransfer.payloadChunk.body = data
        try sendEncrypted(frame)

        frame.v1.payloadTransfer.payloadChunk.offset = Int64(data.count)
        frame.v1.payloadTransfer.payloadChunk.flags = 1
        frame.v1.payloadTransfer.payloadChunk.body = Data()
        try sendEncrypted(frame)
    }

    private func publish(_ change: @escaping (OutgoingTransfer) -> Void) {
        let transfer = self.transfer
        let changed = onTransferChanged
        DispatchQueue.main.async {
            change(transfer)
            changed?(transfer)
        }
    }
}
