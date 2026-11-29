import Combine
import CryptoKit
import Foundation
import UniformTypeIdentifiers

public struct OutgoingFile: Identifiable, Sendable, Equatable {
    /// Payload identifier within the connection.
    public let id: Int64
    public let url: URL
    public let name: String
    public let size: Int64
    public let mimeType: String
    /// Stable for the same file, so a receiver that kept a partial copy can offer to continue it.
    let attachmentHash: Int64
    let kind: Sharing_Nearby_FileMetadata.TypeEnum

    /// Reads the file's size and type. Folders and unreadable files throw.
    init(url: URL) throws {
        let values = try url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey, .isReadableKey])
        guard values.isDirectory != true else {
            throw QSError.io("“\(url.lastPathComponent)” is a folder. Only files can be sent.")
        }
        guard values.isReadable != false, let size = values.fileSize else {
            throw QSError.io("“\(url.lastPathComponent)” can't be read.")
        }
        self.url = url
        self.id = Int64.random(in: 1...Int64.max)
        self.name = url.lastPathComponent
        self.size = Int64(size)

        let type = UTType(filenameExtension: url.pathExtension)
        self.mimeType = type?.preferredMIMEType ?? "application/octet-stream"
        if type?.conforms(to: .image) == true {
            kind = .image
        } else if type?.conforms(to: .movie) == true {
            kind = .video
        } else if type?.conforms(to: .audio) == true {
            kind = .audio
        } else if type?.conforms(to: .pdf) == true || type?.conforms(to: .text) == true
                    || type?.conforms(to: .presentation) == true || type?.conforms(to: .spreadsheet) == true {
            kind = .document
        } else {
            kind = .unknown
        }

        let modified = values.contentModificationDate?.timeIntervalSince1970 ?? 0
        let digest = SHA256.hash(data: Data("\(url.standardizedFileURL.path)|\(size)|\(modified)".utf8))
        attachmentHash = digest.withUnsafeBytes { $0.loadUnaligned(as: Int64.self) }
    }
}

public enum OutgoingState: Equatable, Sendable {
    case connecting
    /// Connected; the other device is showing the request and the PIN.
    case awaitingAcceptance
    case sending
    case completed
    case declined
    /// Cancelled by either side. `byReceiver` is true if the other device cancelled.
    case cancelled(byReceiver: Bool)
    case failed(String)

    public var isFinished: Bool {
        switch self {
        case .connecting, .awaitingAcceptance, .sending: return false
        default: return true
        }
    }
}

/// One share from this Mac to another device. Properties change on the main queue.
public final class OutgoingTransfer: ObservableObject, Identifiable, @unchecked Sendable {
    public let id = UUID()
    public let deviceName: String
    public let deviceType: DeviceType
    public let files: [OutgoingFile]
    public let totalBytes: Int64
    public let startedAt = Date()

    /// 4-digit code that should match the one shown on the receiving device. Set once connected.
    @Published public internal(set) var pin: String?
    @Published public internal(set) var state: OutgoingState = .connecting
    @Published public internal(set) var bytesSent: Int64 = 0
    @Published public internal(set) var bytesPerSecond: Double = 0
    /// Bytes the receiver already had from an earlier attempt and did not need again.
    @Published public internal(set) var resumedBytes: Int64 = 0
    @Published public internal(set) var finishedAt: Date?

    var cancelHandler: (() -> Void)?

    init(deviceName: String, deviceType: DeviceType, files: [OutgoingFile]) {
        self.deviceName = deviceName
        self.deviceType = deviceType
        self.files = files
        self.totalBytes = files.reduce(0) { $0 + $1.size }
    }

    public var fractionCompleted: Double {
        guard totalBytes > 0 else { return state == .completed ? 1 : 0 }
        return min(1, Double(bytesSent) / Double(totalBytes))
    }

    /// e.g. "IMG_1234.jpg" or "3 files".
    public var summary: String {
        files.count == 1 ? files[0].name : "\(files.count) files"
    }

    /// Stops the transfer at any point before it finishes.
    public func cancel() {
        guard !state.isFinished else { return }
        cancelHandler?()
    }
}
