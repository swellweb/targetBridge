import CFNetwork
import Foundation

struct TBDiscoveredReceiver: Identifiable, Equatable {
    let serviceName: String
    let receiverName: String
    let receiverID: String
    let preferredIP: String
    let thunderboltIP: String
    let usbIP: String
    let networkIP: String
    let ethernetIP: String
    let wifiIP: String
    let resolvedIPv4Addresses: [String]
    let panelSummary: String
    let version: String
    let supportsHEVCDecode: Bool
    let hostName: String?
    let supportsHEVCSoftwareDecode: Bool?

    init(
        serviceName: String,
        receiverName: String,
        receiverID: String = "",
        preferredIP: String,
        thunderboltIP: String,
        usbIP: String = "",
        networkIP: String,
        ethernetIP: String = "",
        wifiIP: String = "",
        resolvedIPv4Addresses: [String] = [],
        panelSummary: String,
        version: String,
        supportsHEVCDecode: Bool,
        hostName: String?,
        supportsHEVCSoftwareDecode: Bool? = nil
    ) {
        self.serviceName = serviceName
        self.receiverName = receiverName
        self.receiverID = UUID(uuidString: receiverID)?.uuidString ?? ""
        self.preferredIP = preferredIP
        self.thunderboltIP = thunderboltIP
        self.usbIP = usbIP
        self.networkIP = networkIP
        self.ethernetIP = ethernetIP
        self.wifiIP = wifiIP
        self.resolvedIPv4Addresses = resolvedIPv4Addresses
        self.panelSummary = panelSummary
        self.version = version
        self.supportsHEVCDecode = supportsHEVCDecode
        self.hostName = hostName
        self.supportsHEVCSoftwareDecode = supportsHEVCSoftwareDecode
    }

    /// SwiftUI selection and persisted sessions both use this stable identity.
    /// New receivers advertise a UUID; older receivers fall back to their
    /// Bonjour service name so existing installations remain selectable.
    var id: String { stableIdentity }

    var legacyID: String { "\(serviceName)|\(preferredIP)" }

    /// Stable across network changes, and across renaming for UUID receivers.
    var stableIdentity: String {
        receiverID.isEmpty ? "service:\(serviceName)" : "receiver:\(receiverID)"
    }

    /// Accept the stable UUID, the previous service-name identity, and the
    /// oldest `service|ip` picker value. This migrates saved sessions without
    /// ever treating a changed IP as a different physical display.
    func matchesPersistedIdentity(_ value: String) -> Bool {
        let needle = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return false }

        if needle == id.lowercased() ||
            needle == stableIdentity.lowercased() ||
            needle == legacyID.lowercased() ||
            needle == receiverID.lowercased() ||
            needle == serviceName.lowercased() ||
            needle == "service:\(serviceName)".lowercased() {
            return true
        }

        let legacyServiceName = needle.split(separator: "|", maxSplits: 1).first.map(String.init) ?? ""
        return !legacyServiceName.isEmpty && legacyServiceName == serviceName.lowercased()
    }

    var shortHostName: String? {
        guard let host = hostName, !host.isEmpty else { return nil }
        let stripped = host.hasSuffix(".") ? String(host.dropLast()) : host
        let components = stripped.split(separator: ".")
        guard let first = components.first, !first.isEmpty else { return nil }
        return String(first)
    }

    func ip(for transportKind: TBTransportKind, localInterfaceIP: String = "") -> String {
        switch transportKind {
        case .thunderboltBridge:
            // Only a Thunderbolt Bridge address answers on the bridge. While the
            // receiver's bridge has no address (just after a replug or a receiver
            // restart) it advertises its Wi-Fi or LAN address as `ip`; dialing
            // that from bridge0 can only time out. Return nothing and let the
            // caller wait for `tbIP`. Receivers older than 3.0 send no `tbIP`
            // and advertise the bridge's link-local address as `ip`: keep that.
            if !thunderboltIP.isEmpty { return thunderboltIP }
            if preferredIP.hasPrefix("169.254."),
               ![usbIP, networkIP, ethernetIP, wifiIP].contains(preferredIP) {
                return preferredIP
            }
            return ""
        case .networkLink:
            if localInterfaceIP.hasPrefix("169.254."), !usbIP.isEmpty {
                return usbIP
            }
            return !networkIP.isEmpty ? networkIP : preferredIP
        }
    }

    var displayText: String {
        var addresses: [(label: String, ip: String)] = []
        var seenIPs = Set<String>()
        func appendAddress(_ label: String, _ ip: String) {
            guard !ip.isEmpty, seenIPs.insert(ip).inserted else { return }
            addresses.append((label, ip))
        }
        appendAddress("TB", thunderboltIP)
        appendAddress("USB", usbIP)
        appendAddress("ETH", ethernetIP)
        appendAddress("Wi-Fi", wifiIP)
        appendAddress("NET", networkIP)

        let addressSummary: String
        if addresses.isEmpty {
            addressSummary = preferredIP
        } else if addresses.count == 1 {
            addressSummary = addresses[0].ip
        } else {
            addressSummary = addresses
                .map { "\($0.label) \($0.ip)" }
                .joined(separator: " · ")
        }

        let name: String
        if let host = shortHostName {
            name = "\(host) (\(addressSummary))"
        } else {
            name = addressSummary
        }

        if panelSummary.isEmpty {
            return name
        }
        return "\(name) · \(panelSummary)"
    }
}

final class TBReceiverDiscovery: NSObject, ObservableObject {
    @Published private(set) var receivers: [TBDiscoveredReceiver] = []

    private let browser = NetServiceBrowser()
    private var services: [String: NetService] = [:]

    override init() {
        super.init()
        browser.delegate = self
        start()
    }

    func refresh() {
        stop()
        start()
    }

    private func runOnMain(_ block: @escaping () -> Void) {
        if Thread.isMainThread {
            block()
        } else {
            DispatchQueue.main.async(execute: block)
        }
    }

    private func start() {
        browser.searchForServices(ofType: "_targetbridge._tcp.", inDomain: "local.")
    }

    private func stop() {
        browser.stop()
        services.values.forEach { service in
            service.stopMonitoring()
            service.stop()
            service.delegate = nil
        }
        services.removeAll()
        receivers = []
    }

    private func upsertReceiver(from service: NetService, update: Data? = nil) {
        guard let txtData = update ?? service.txtRecordData() else { return }
        guard let record = CFNetServiceCreateDictionaryWithTXTData(nil, txtData as CFData)?.takeRetainedValue()
        else { return }
        // Key-only TXT entries are NSNull, not Data; avoid Foundation's forced typed bridge.
        let txt = record as NSDictionary

        func stringValue(_ key: String) -> String {
            guard let data = txt[key] as? Data, !data.isEmpty else { return "" }
            return String(decoding: data, as: UTF8.self)
        }

        let receiverName = stringValue("name").isEmpty ? service.name : stringValue("name")
        let receiverID = stringValue("receiverID")
        let receiverIP = stringValue("ip")
        let thunderboltIP = stringValue("tbIP")
        let usbIP = stringValue("usbIP")
        let networkIP = stringValue("netIP")
        let ethernetIP = stringValue("ethernetIP")
        let wifiIP = stringValue("wifiIP")
        let resolvedIPv4Addresses = resolvedIPv4Addresses(from: service)
        let preferredIP = !receiverIP.isEmpty
            ? receiverIP
            : (!thunderboltIP.isEmpty
                ? thunderboltIP
                : (!usbIP.isEmpty
                    ? usbIP
                    : (!networkIP.isEmpty ? networkIP : (resolvedIPv4Addresses.first ?? ""))))
        guard !preferredIP.isEmpty else { return }

        let panelName = stringValue("panel")
        let panelWidth = stringValue("panelWidth")
        let panelHeight = stringValue("panelHeight")
        let version = stringValue("version")
        let supportsHEVCDecode = stringValue("supportsHEVCDecode") == "1"
        let softwareHEVC = stringValue("supportsHEVCSoftwareDecode")

        let panelSummary: String
        if !panelWidth.isEmpty, !panelHeight.isEmpty, !panelName.isEmpty {
            panelSummary = "\(panelName) (\(panelWidth)x\(panelHeight))"
        } else if !panelName.isEmpty {
            panelSummary = panelName
        } else if !panelWidth.isEmpty, !panelHeight.isEmpty {
            panelSummary = "\(panelWidth)x\(panelHeight)"
        } else {
            panelSummary = ""
        }

        let receiver = TBDiscoveredReceiver(
            serviceName: service.name,
            receiverName: receiverName,
            receiverID: receiverID,
            preferredIP: preferredIP,
            thunderboltIP: thunderboltIP,
            usbIP: usbIP,
            networkIP: networkIP,
            ethernetIP: ethernetIP,
            wifiIP: wifiIP,
            resolvedIPv4Addresses: resolvedIPv4Addresses,
            panelSummary: panelSummary,
            version: version,
            supportsHEVCDecode: supportsHEVCDecode,
            hostName: service.hostName,
            supportsHEVCSoftwareDecode: softwareHEVC == "1" ? true : (softwareHEVC == "0" ? false : nil)
        )

        if let index = receivers.firstIndex(where: {
            if !receiver.receiverID.isEmpty && !$0.receiverID.isEmpty {
                return $0.receiverID == receiver.receiverID
            }
            return $0.serviceName == receiver.serviceName
        }) {
            receivers[index] = receiver
        } else {
            receivers.append(receiver)
        }
        receivers.sort { lhs, rhs in
            if lhs.receiverName == rhs.receiverName {
                return lhs.preferredIP < rhs.preferredIP
            }
            return lhs.receiverName.localizedCaseInsensitiveCompare(rhs.receiverName) == .orderedAscending
        }
    }

    private func resolvedIPv4Addresses(from service: NetService) -> [String] {
        guard let addresses = service.addresses else { return [] }
        var result: [String] = []
        var seen = Set<String>()

        for addressData in addresses {
            let address: String? = addressData.withUnsafeBytes { rawBuffer in
                guard let baseAddress = rawBuffer.baseAddress,
                      rawBuffer.count >= MemoryLayout<sockaddr>.size
                else { return nil }
                let socketAddress = baseAddress.assumingMemoryBound(to: sockaddr.self)
                guard socketAddress.pointee.sa_family == UInt8(AF_INET) else { return nil }
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                let length = socklen_t(min(rawBuffer.count, Int(socketAddress.pointee.sa_len)))
                guard getnameinfo(
                    socketAddress,
                    length,
                    &host,
                    socklen_t(host.count),
                    nil,
                    0,
                    NI_NUMERICHOST
                ) == 0 else { return nil }
                return String(cString: host)
            }
            if let address, seen.insert(address).inserted {
                result.append(address)
            }
        }

        return result.sorted()
    }

    private func removeService(_ service: NetService) {
        services[service.name]?.stopMonitoring()
        services.removeValue(forKey: service.name)
        receivers.removeAll { $0.serviceName == service.name }
    }

    deinit {
        stop()
    }
}

extension TBReceiverDiscovery: NetServiceBrowserDelegate {
    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        runOnMain { [weak self] in
            guard let self else { return }
            service.delegate = self
            services[service.name]?.stopMonitoring()
            services[service.name] = service
            service.resolve(withTimeout: 5)
            if !moreComing {
                objectWillChange.send()
            }
        }
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        runOnMain { [weak self] in
            guard let self else { return }
            removeService(service)
            if !moreComing {
                objectWillChange.send()
            }
        }
    }
}

extension TBReceiverDiscovery: NetServiceDelegate {
    func netServiceDidResolveAddress(_ sender: NetService) {
        runOnMain { [weak self] in
            guard self?.services[sender.name] === sender else { return }
            sender.startMonitoring()
            self?.upsertReceiver(from: sender)
        }
    }

    func netService(_ sender: NetService, didUpdateTXTRecord data: Data) {
        runOnMain { [weak self] in
            guard self?.services[sender.name] === sender else { return }
            self?.upsertReceiver(from: sender, update: data)
        }
    }

    func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        runOnMain { [weak self] in
            guard self?.services[sender.name] === sender else { return }
            sender.startMonitoring()
            self?.upsertReceiver(from: sender)
        }
    }
}
