import Darwin
import Foundation

@MainActor
final class PeerDiscovery: NSObject, @preconcurrency NetServiceBrowserDelegate, @preconcurrency NetServiceDelegate {
    private let browser = NetServiceBrowser()
    private var services: [NetService] = []
    private var continuation: CheckedContinuation<PairingPayload?, Never>?
    private var timeout: Task<Void, Never>?
    private var payload: PairingPayload?

    func resolve(_ payload: PairingPayload) async -> PairingPayload? {
        guard payload.version == 2, payload.baseURL != nil else { return nil }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(returning: nil); return }
                self.payload = payload
                self.continuation = continuation
                browser.delegate = self
                browser.searchForServices(ofType: "_nearview._tcp.", inDomain: "local.")
                timeout = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(2_500))
                    guard !Task.isCancelled else { return }
                    self?.finish(nil)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.finish(nil) }
        }
    }

    private func finish(_ result: PairingPayload?) {
        guard let continuation else { return }
        self.continuation = nil
        timeout?.cancel()
        timeout = nil
        browser.stop()
        browser.delegate = nil
        for service in services {
            service.stopMonitoring()
            service.stop()
            service.delegate = nil
        }
        services.removeAll()
        continuation.resume(returning: result)
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        guard continuation != nil, service.name.caseInsensitiveCompare(payload?.serviceID ?? "") == .orderedSame else { return }
        services.append(service)
        service.delegate = self
        service.startMonitoring()
        service.resolve(withTimeout: 2.2)
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) { finish(nil) }

    func netServiceDidResolveAddress(_ service: NetService) {
        tryComplete(with: service, txtData: service.txtRecordData())
    }

    func netService(_ sender: NetService, didUpdateTXTRecord data: Data) {
        tryComplete(with: sender, txtData: data)
    }

    private func tryComplete(with service: NetService, txtData: Data?) {
        guard continuation != nil, let payload, (1...65_535).contains(service.port) else { return }
        let address = Self.extractTXTRecordIPv4(txtData) ?? Self.extractResolvedIPv4(from: service.addresses)
        guard let address else { return }
        let candidate = payload.endpoint(host: address, port: service.port)
        guard candidate.baseURL != nil else { return }
        finish(candidate)
    }

    private static func extractTXTRecordIPv4(_ data: Data?) -> String? {
        guard let data,
              let bytes = NetService.dictionary(fromTXTRecord: data)["ipv4"],
              let address = String(data: bytes, encoding: .utf8),
              PairingPayload.isPrivateIPv4(address) else { return nil }
        return address
    }

    private static func extractResolvedIPv4(from addresses: [Data]?) -> String? {
        guard let addresses else { return nil }
        for raw in addresses where raw.count >= MemoryLayout<sockaddr_in>.size {
            let ip: String? = raw.withUnsafeBytes { buffer in
                guard let base = buffer.baseAddress else { return nil }
                let family = base.assumingMemoryBound(to: sockaddr.self).pointee.sa_family
                guard family == sa_family_t(AF_INET) else { return nil }
                var addr = base.assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr
                var chars = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                guard inet_ntop(AF_INET, &addr, &chars, socklen_t(INET_ADDRSTRLEN)) != nil else { return nil }
                let len = chars.firstIndex(of: 0) ?? chars.endIndex
                return String(decoding: chars[..<len].map { UInt8(bitPattern: $0) }, as: UTF8.self)
            }
            if let ip, PairingPayload.isPrivateIPv4(ip) {
                return ip
            }
        }
        return nil
    }
}
