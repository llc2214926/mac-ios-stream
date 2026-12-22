import CryptoKit
import Foundation
import Security

final class ServerIdentity: @unchecked Sendable {
    let identity: sec_identity_t
    let publicKeySHA256: String
    private let temporaryKeychain: SecKeychain?

    private init(identity: sec_identity_t, pin: String, keychain: SecKeychain?) {
        self.identity = identity
        publicKeySHA256 = pin
        temporaryKeychain = keychain
    }

    deinit {
        if let temporaryKeychain {
            SecKeychainDelete(temporaryKeychain)
        }
    }

    static func prepare(in directory: URL, addresses: [String]) throws -> ServerIdentity {
        let key = directory.appendingPathComponent("server-key.pem")
        let certificate = directory.appendingPathComponent("server.pem")
        let certificateDER = directory.appendingPathComponent("server.der")
        let bundle = directory.appendingPathComponent("server.p12")
        defer {
            for file in [key, certificate, certificateDER, bundle] {
                try? FileManager.default.removeItem(at: file)
            }
        }
        for file in [key, bundle] {
            guard FileManager.default.createFile(
                atPath: file.path,
                contents: nil,
                attributes: [.posixPermissions: 0o600]
            ) else {
                throw CocoaError(.fileWriteUnknown)
            }
        }
        if let saved = try PairingKeychain.load("mac-server-key-v1") {
            try saved.write(to: key)
        } else {
            try openssl(["ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", key.path])
            try PairingKeychain.save(Data(contentsOf: key), account: "mac-server-key-v1")
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: key.path)

        let uniqueAddresses = Array(Set(addresses)).sorted()
        let san = uniqueAddresses.isEmpty
            ? "DNS:nearview.local"
            : uniqueAddresses.map { "IP:\($0)" }.joined(separator: ",")

        try openssl([
            "req", "-new", "-x509", "-key", key.path, "-out", certificate.path, "-days", "365",
            "-subj", "/CN=nearview",
            "-addext", "subjectAltName=\(san)",
            "-addext", "extendedKeyUsage=serverAuth",
            "-addext", "keyUsage=digitalSignature",
            "-addext", "basicConstraints=critical,CA:TRUE"
        ])
        try openssl(["x509", "-in", certificate.path, "-outform", "DER", "-out", certificateDER.path])
        guard let leaf = SecCertificateCreateWithData(nil, try Data(contentsOf: certificateDER) as CFData),
              let publicKey = SecCertificateCopyKey(leaf),
              let keyData = SecKeyCopyExternalRepresentation(publicKey, nil) as Data? else {
            throw CocoaError(.coderInvalidValue)
        }
        let pin = SHA256.hash(data: keyData).map { String(format: "%02x", $0) }.joined()
        let passphrase = try PairingSecrets.randomHex(bytes: 32)
        try openssl([
            "pkcs12", "-export", "-inkey", key.path, "-in", certificate.path,
            "-out", bundle.path, "-passout", "env:NEARVIEW_PKCS12_SECRET"
        ], passphrase: passphrase)

        var options: [String: Any] = [kSecImportExportPassphrase as String: passphrase]
        var keychain: SecKeychain?
        if #available(macOS 15, *) {
            options[kSecImportToMemoryOnly as String] = true
        } else {
            let secret = try PairingSecrets.randomHex(bytes: 32)
            let path = directory.appendingPathComponent("identity.keychain-db").path
            let status = secret.withCString {
                SecKeychainCreate(path, UInt32(secret.utf8.count), $0, false, nil, &keychain)
            }
            guard status == errSecSuccess, let keychain else {
                throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
            }
            options[kSecImportExportKeychain as String] = keychain
        }
        var items: CFArray?
        let status = SecPKCS12Import(try Data(contentsOf: bundle) as CFData, options as CFDictionary, &items)
        guard status == errSecSuccess,
              let item = (items as? [[String: Any]])?.first,
              let raw = item[kSecImportItemIdentity as String],
              CFGetTypeID(raw as CFTypeRef) == SecIdentityGetTypeID(),
              let identity = sec_identity_create(unsafeBitCast(raw as CFTypeRef, to: SecIdentity.self)) else {
            if let keychain { SecKeychainDelete(keychain) }
            throw NSError(
                domain: NSOSStatusErrorDomain,
                code: Int(status),
                userInfo: [NSLocalizedDescriptionKey: "无法载入本机 TLS 安全身份。"]
            )
        }
        return ServerIdentity(identity: identity, pin: pin, keychain: keychain)
    }

    private static func openssl(_ arguments: [String], passphrase: String? = nil) throws {
        let process = Process()
        if let passphrase {
            process.environment = ProcessInfo.processInfo.environment.merging(
                ["NEARVIEW_PKCS12_SECRET": passphrase]
            ) { _, value in value }
        }
        process.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        process.arguments = arguments
        process.standardInput = FileHandle(forReadingAtPath: "/dev/null")
        process.standardOutput = FileHandle(forWritingAtPath: "/dev/null")
        process.standardError = FileHandle(forWritingAtPath: "/dev/null")
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw CocoaError(.coderInvalidValue)
        }
    }
}
