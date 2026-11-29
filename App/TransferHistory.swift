import Foundation
import QuickShareKit

/// One row in the menu bar transfer list: an in-flight/session transfer or a persisted history entry.
enum MenuTransferItem: Identifiable {
    case live(IncomingTransfer)
    case historic(TransferHistoryRecord)

    var id: UUID {
        switch self {
        case .live(let transfer): return transfer.id
        case .historic(let record): return record.id
        }
    }
}

/// A finished receive kept so the menu can reopen it after Clear or relaunch.
struct TransferHistoryRecord: Codable, Identifiable, Equatable {
    enum Outcome: Codable, Equatable {
        case completed
        case failed(String)
    }

    enum StoredTextKind: String, Codable {
        case text, url, address, phoneNumber

        init(_ kind: TextKind) {
            switch kind {
            case .text: self = .text
            case .url: self = .url
            case .address: self = .address
            case .phoneNumber: self = .phoneNumber
            }
        }

        var textKind: TextKind {
            switch self {
            case .text: return .text
            case .url: return .url
            case .address: return .address
            case .phoneNumber: return .phoneNumber
            }
        }
    }

    let id: UUID
    let deviceName: String
    let deviceTypeRaw: Int
    let summary: String
    let totalBytes: Int64
    let fileCount: Int
    let finishedAt: Date
    let savedPaths: [String]
    let text: String?
    let textKind: StoredTextKind?
    let outcome: Outcome

    var deviceType: DeviceType { DeviceType(rawValue: deviceTypeRaw) ?? .unknown }
    var savedFiles: [URL] { savedPaths.map { URL(fileURLWithPath: $0) } }
    var isTextOnly: Bool { fileCount == 0 }

    static func from(_ transfer: IncomingTransfer, outcome: Outcome) -> TransferHistoryRecord {
        TransferHistoryRecord(
            id: transfer.id,
            deviceName: transfer.deviceName,
            deviceTypeRaw: transfer.deviceType.rawValue,
            summary: transfer.summary,
            totalBytes: transfer.totalBytes,
            fileCount: transfer.files.count,
            finishedAt: transfer.finishedAt ?? Date(),
            savedPaths: transfer.savedFiles.map(\.path),
            text: transfer.text,
            textKind: transfer.textKind.map(StoredTextKind.init),
            outcome: outcome)
    }
}

/// JSON file under Application Support, newest-first, capped.
final class TransferHistoryStore {
    static let maxRecords = 50

    private let fileURL: URL
    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }()
    private let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
            let dir = root.appendingPathComponent("QShare", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            self.fileURL = dir.appendingPathComponent("transfer-history.json")
        }
    }

    func load() -> [TransferHistoryRecord] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        return (try? decoder.decode([TransferHistoryRecord].self, from: data)) ?? []
    }

    func save(_ records: [TransferHistoryRecord]) {
        let trimmed = Array(records.prefix(Self.maxRecords))
        guard let data = try? encoder.encode(trimmed) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }
}
