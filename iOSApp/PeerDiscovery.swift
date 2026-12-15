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
                    try? await Task.sleep(for: .seconds(4))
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
        for service in services { service.stop(); service.delegate = nil }
        services.removeAll()
        continuation.resume(returning: result)
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        guard continuation != nil, service.name.caseInsensitiveCompare(payload?.serviceID ?? "") == .orderedSame else { return }
        services.append(service)
        service.delegate = self
        service.resolve(withTimeout: 3)
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) { finish(nil) }

    func netServiceDidResolveAddress(_ service: NetService) {
        guard let payload, (1...65_535).contains(service.port) else { return }
        guard let record = service.txtRecordData(),
              let bytes = NetService.dictionary(fromTXTRecord: record)["ipv4"],
              let address = String(data: bytes, encoding: .utf8) else { return }
        let candidate = payload.endpoint(host: address, port: service.port)
        guard candidate.baseURL != nil else { return }
        finish(candidate)
    }
}
