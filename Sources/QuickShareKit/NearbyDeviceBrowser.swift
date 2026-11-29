import Combine
import Foundation
import Network
import os

/// A device on the local network that is currently accepting Quick Share transfers.
public struct NearbyDevice: Identifiable, Hashable, @unchecked Sendable {
    /// The mDNS service instance name; stable while the device stays visible.
    public let id: String
    public let name: String
    public let deviceType: DeviceType
    let endpoint: NWEndpoint

    public static func == (lhs: NearbyDevice, rhs: NearbyDevice) -> Bool {
        lhs.id == rhs.id && lhs.name == rhs.name && lhs.deviceType == rhs.deviceType
    }

    public func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

/// Finds Quick Share receivers (Android phones in receive mode, other QShare Macs) over Bonjour.
///
/// Android only advertises while it can receive: Quick Share visibility must allow this Mac
/// (usually "Everyone"), and the phone's screen should be on.
public final class NearbyDeviceBrowser: ObservableObject, @unchecked Sendable {
    /// Sorted by name. Changes on the main queue.
    @Published public private(set) var devices: [NearbyDevice] = []
    @Published public private(set) var isBrowsing = false
    /// Set when browsing cannot run, e.g. local network access is denied.
    @Published public private(set) var problem: String?

    private let log = Logger(subsystem: "app.qshare.mac", category: "browser")
    private let queue = DispatchQueue(label: "qshare.browser")
    private let ownServiceName: String?
    private var browser: NWBrowser?

    /// - Parameter ownEndpointID: this Mac's endpoint ID, so its own advertisement is hidden.
    public init(ownEndpointID: String? = nil) {
        ownServiceName = ownEndpointID.map(EndpointID.serviceName(for:))
    }

    public func start() {
        queue.async {
            guard self.browser == nil else { return }
            let browser = NWBrowser(
                for: .bonjourWithTXTRecord(type: QuickShareReceiver.serviceType, domain: nil),
                using: .tcp)
            browser.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    self.setProblem(nil)
                case .waiting(let error), .failed(let error):
                    self.log.error("browser: \(String(describing: error), privacy: .public)")
                    self.setProblem(Self.describe(error))
                default:
                    break
                }
            }
            browser.browseResultsChangedHandler = { [weak self] results, _ in
                self?.update(results)
            }
            browser.start(queue: self.queue)
            self.browser = browser
            DispatchQueue.main.async { self.isBrowsing = true }
        }
    }

    public func stop() {
        queue.async {
            self.browser?.cancel()
            self.browser = nil
            DispatchQueue.main.async {
                self.isBrowsing = false
                self.devices = []
            }
        }
    }

    private func update(_ results: Set<NWBrowser.Result>) {
        var found: [String: NearbyDevice] = [:]
        for result in results {
            guard case .service(let serviceName, _, _, _) = result.endpoint,
                  serviceName != ownServiceName,
                  case .bonjour(let txt) = result.metadata
            else { continue }
            var name = "Unknown device"
            var type = DeviceType.unknown
            if let encoded = txt["n"], let data = Data(urlSafeBase64: encoded),
               let info = EndpointInfo(data: data) {
                type = info.deviceType
                if let infoName = info.name, !infoName.isEmpty { name = infoName }
            }
            // The same service can be reported once per network interface.
            if found[serviceName] == nil {
                found[serviceName] = NearbyDevice(id: serviceName, name: name, deviceType: type, endpoint: result.endpoint)
            }
        }
        let sorted = found.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        DispatchQueue.main.async {
            if self.devices != sorted { self.devices = sorted }
        }
    }

    private func setProblem(_ problem: String?) {
        DispatchQueue.main.async {
            if self.problem != problem { self.problem = problem }
        }
    }

    private static func describe(_ error: NWError) -> String {
        if case .dns(let code) = error, code == -65570 {
            return "Local network access is turned off for this app. Allow it in System Settings › Privacy & Security › Local Network."
        }
        return error.localizedDescription
    }
}

extension Data {
    init?(urlSafeBase64 string: String) {
        var base64 = string
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while base64.count % 4 != 0 { base64 += "=" }
        self.init(base64Encoded: base64)
    }
}
