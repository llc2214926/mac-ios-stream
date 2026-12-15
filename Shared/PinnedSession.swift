import CryptoKit
import Foundation
import Security

class PinnedSessionDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let pin: String
    private let origin: URL
    private let pinsPublicKey: Bool

    init(pin: String, origin: URL, pinsPublicKey: Bool = false) {
        self.pin = pin.lowercased()
        self.origin = origin
        self.pinsPublicKey = pinsPublicKey
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              challenge.protectionSpace.host == origin.host,
              challenge.protectionSpace.port == origin.port,
              let trust = challenge.protectionSpace.serverTrust,
              let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        let pinnedData: Data
        if pinsPublicKey {
            guard let key = SecCertificateCopyKey(leaf),
                  let bytes = SecKeyCopyExternalRepresentation(key, nil) as Data? else {
                completionHandler(.cancelAuthenticationChallenge, nil)
                return
            }
            pinnedData = bytes
        } else {
            pinnedData = SecCertificateCopyData(leaf) as Data
        }
        let digest = SHA256.hash(data: pinnedData).map { String(format: "%02x", $0) }.joined()
        // NV2 固定持久公钥以适应局域网地址变化，仍校验证书有效期和服务器名称。
        guard digest == pin,
              SecTrustSetAnchorCertificates(trust, [leaf] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
              SecTrustEvaluateWithError(trust, nil) else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    // 流式请求通过任务代理接收认证挑战，也必须执行同一套证书固定校验。
    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        urlSession(session, didReceive: challenge, completionHandler: completionHandler)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
