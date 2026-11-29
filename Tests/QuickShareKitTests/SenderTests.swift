import Foundation
import Network
import XCTest
@testable import QuickShareKit

/// Drives `QuickShareSender` against the real `InboundConnection` over localhost.
final class SenderTests: XCTestCase {
    private var host: TestHost!
    private var source: URL!

    override func setUpWithError() throws {
        source = FileManager.default.temporaryDirectory
            .appendingPathComponent("qshare-send-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
    }

    override func tearDown() {
        host?.stop()
        host = nil
        try? FileManager.default.removeItem(at: source)
    }

    private func makeFile(_ name: String, _ data: Data) throws -> URL {
        let url = source.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    @MainActor
    private func send(_ urls: [URL], port: NWEndpoint.Port) throws -> OutgoingTransfer {
        let sender = QuickShareSender(identity: .init(deviceName: "Test Mac", endpointID: "MACX"))
        retained.append(sender)
        return try sender.send(urls, deviceName: "Receiver", deviceType: .laptop,
                               endpoint: .hostPort(host: "127.0.0.1", port: port))
    }

    private var retained: [QuickShareSender] = []

    @MainActor
    func testSendsFilesToReceiver() async throws {
        host = try TestHost()
        let port = try await host.start()
        // Several chunks plus a partial one, and an empty file.
        let big = Data.random(count: 3 * OutboundConnection.chunkSize + 4321)
        let small = Data("hello from the Mac".utf8)
        let urls = [try makeFile("movie.mov", big), try makeFile("note.txt", small), try makeFile("empty", Data())]

        let transfer = try send(urls, port: port)
        await waitUntil("sender completion") { transfer.state == .completed }

        let host = host!
        await waitUntil("receiver completion") { host.transfers.first?.state == .completed }
        let received = try XCTUnwrap(host.transfers.first)
        XCTAssertEqual(received.deviceName, "Test Mac")
        XCTAssertEqual(received.deviceType, .laptop)
        XCTAssertEqual(received.pin, transfer.pin)
        XCTAssertEqual(received.files.map(\.mimeType), ["video/quicktime", "text/plain", "application/octet-stream"])
        XCTAssertEqual(host.visibleFiles(), ["empty", "movie.mov", "note.txt"])
        XCTAssertEqual(try Data(contentsOf: host.destination.appendingPathComponent("movie.mov")), big)
        XCTAssertEqual(try Data(contentsOf: host.destination.appendingPathComponent("note.txt")), small)
        XCTAssertEqual(transfer.bytesSent, Int64(big.count + small.count))
        XCTAssertEqual(transfer.fractionCompleted, 1)
    }

    @MainActor
    func testDeclinedByReceiver() async throws {
        host = try TestHost()
        host.autoAccept = false
        let port = try await host.start()
        let transfer = try send([try makeFile("a.txt", Data("a".utf8))], port: port)

        let host = host!
        await waitUntil("request") { host.transfers.first != nil }
        XCTAssertEqual(transfer.state, .awaitingAcceptance)
        XCTAssertEqual(transfer.pin, host.transfers.first?.pin)
        host.transfers.first?.decline()
        await waitUntil("declined") { transfer.state == .declined }
        XCTAssertTrue(host.visibleFiles().isEmpty)
    }

    @MainActor
    func testSenderCancelsWhileWaiting() async throws {
        host = try TestHost()
        host.autoAccept = false
        let port = try await host.start()
        let transfer = try send([try makeFile("a.txt", Data("a".utf8))], port: port)

        let host = host!
        await waitUntil("request") { host.transfers.first != nil }
        transfer.cancel()
        await waitUntil("sender cancelled") { transfer.state == .cancelled(byReceiver: false) }
        await waitUntil("receiver cancelled") { host.transfers.first?.state == .cancelled(bySender: true) }
    }

    @MainActor
    func testResumesFromReceiversPartialFile() async throws {
        host = try TestHost()
        let port = try await host.start()
        let data = Data.random(count: 2 * OutboundConnection.chunkSize + 99)
        let url = try makeFile("resume.bin", data)

        // Plant a partial copy the way an interrupted receive leaves one behind.
        let file = try OutgoingFile(url: url)
        let store = FileStore(destination: host.destination)
        try store.prepare()
        let incoming = IncomingFile(id: 1, name: file.name, size: file.size,
                                    mimeType: file.mimeType, attachmentHash: file.attachmentHash)
        let have = OutboundConnection.chunkSize + 7
        try data.prefix(have).write(to: store.partialURL(for: incoming))

        let transfer = try send([url], port: port)
        await waitUntil("sender completion") { transfer.state == .completed }
        let host = host!
        await waitUntil("receiver completion") { host.transfers.first?.state == .completed }
        XCTAssertEqual(transfer.resumedBytes, Int64(have))
        XCTAssertEqual(try Data(contentsOf: host.destination.appendingPathComponent("resume.bin")), data)
    }

    func testUnreachableDeviceFails() async throws {
        // Grab a free port, then close it so nothing is listening.
        let listener = try NWListener(using: .tcp, on: .any)
        listener.start(queue: .global())
        for _ in 0..<200 where listener.port == nil || listener.port?.rawValue == 0 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let port = try XCTUnwrap(listener.port)
        listener.cancel()

        let transfer = try await MainActor.run {
            try send([try makeFile("a.txt", Data("a".utf8))], port: port)
        }
        await waitUntil(timeout: 10, "failure") {
            if case .failed = transfer.state { return true }
            return false
        }
    }

    func testRejectsFolders() throws {
        XCTAssertThrowsError(try OutgoingFile(url: source))
    }
}
