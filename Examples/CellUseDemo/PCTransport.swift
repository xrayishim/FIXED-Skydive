import CryptoKit
import Foundation
import Security
import UIKit

struct PCPairing: Decodable, Sendable {
    let v: Int
    let host: String
    let port: Int
    let pin: String
    let token: String

    static func parse(_ code: String) throws -> PCPairing {
        let prefix = "skydivepc:"
        guard code.hasPrefix(prefix), code.utf8.count <= 1024 else { throw GlideError("Scan the companion's QR code.") }
        var encoded = String(code.dropFirst(prefix.count)).replacingOccurrences(of:"-",with:"+").replacingOccurrences(of:"_",with:"/")
        encoded += String(repeating:"=",count:(4-encoded.count%4)%4)
        guard let data = Data(base64Encoded:encoded), let pair = try? JSONDecoder().decode(Self.self,from:data),
              pair.v == 1, pair.port == 8765, Self.privateAddress(pair.host),
              pair.pin.count == 64, pair.pin.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              pair.token.count == 43, pair.token.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95 })
        else { throw GlideError("Invalid local PC pairing code.") }
        return pair
    }

    private static func privateAddress(_ value: String) -> Bool {
        let parts = value.split(separator:".",omittingEmptySubsequences:false)
        let ip = parts.compactMap { UInt8($0) }
        guard parts.count == 4, ip.count == 4,
              ip.map({ String($0) }).joined(separator:".") == value else { return false }
        return ip[0] == 10 || (ip[0] == 192 && ip[1] == 168) || (ip[0] == 172 && (16...31).contains(ip[1]))
    }
}

// Only the exact certificate fingerprint obtained from the local QR is trusted.
// No global trust exceptions, redirects, or fallback to cleartext.
final class PCPinnedTLS: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let pairing: PCPairing
    init(_ pairing: PCPairing) { self.pairing = pairing }
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              challenge.protectionSpace.host == pairing.host, challenge.protectionSpace.port == pairing.port,
              let trust = challenge.protectionSpace.serverTrust,
              let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first else {
            completionHandler(.cancelAuthenticationChallenge,nil); return
        }
        let pin = SHA256.hash(data:SecCertificateCopyData(leaf) as Data).map { String(format:"%02x",Int($0)) }.joined()
        guard pin == pairing.pin else { completionHandler(.cancelAuthenticationChallenge,nil); return }
        completionHandler(.useCredential,URLCredential(trust:trust))
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct PCFrame {
    let id: String
    let image: CGImage
}

@MainActor final class PCTransport {
    private let pairing: PCPairing
    private let http: URLSession
    private var lease: String?
    private var stopped = false
    init(_ pairing: PCPairing) {
        self.pairing = pairing
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 5
        config.timeoutIntervalForResource = 7
        config.httpShouldSetCookies = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        http = URLSession(configuration:config,delegate:PCPinnedTLS(pairing),delegateQueue:nil)
    }

    private func request(_ path: String, values: [String:Any]? = nil) async throws -> (Data, HTTPURLResponse) {
        var components = URLComponents()
        components.scheme = "https"; components.host = pairing.host; components.port = pairing.port; components.path = "/v1/" + path
        guard let url = components.url else { throw GlideError("Local PC address invalid.") }
        var r = URLRequest(url:url)
        r.httpMethod = values == nil ? "GET" : "POST"
        r.setValue("Bearer " + pairing.token,forHTTPHeaderField:"Authorization")
        if let lease { r.setValue(lease,forHTTPHeaderField:"X-Skydive-Session") }
        if let values {
            r.httpBody = try JSONSerialization.data(withJSONObject:values)
            r.setValue("application/json",forHTTPHeaderField:"Content-Type")
        }
        let (data,response) = try await http.data(for:r)
        guard let h = response as? HTTPURLResponse else { throw GlideError("PC is unavailable.") }
        return (data,h)
    }
    func start() async throws {
        let (data,h) = try await request("start",values:[:])
        guard h.statusCode == 200, let json = try JSONSerialization.jsonObject(with:data) as? [String:Any],
              let id = json["session"] as? String, id.count == 32 else { throw GlideError("PC not armed or already in use. Check the companion.") }
        guard !stopped else { throw CancellationError() }
        lease = id
    }
    func frame() async throws -> PCFrame? {
        let (data,h) = try await request("frame")
        if h.statusCode == 425 { return nil }
        guard h.statusCode == 200, data.count <= 3_000_000, let id = h.value(forHTTPHeaderField:"X-Frame-ID"),
              id.count == 32, let image = UIImage(data:data)?.cgImage,
              (2...1280).contains(image.width), (2...1280).contains(image.height) else {
            throw GlideError("PC screen unavailable. Re-arm the companion if it stopped.")
        }
        return PCFrame(id:id,image:image)
    }
    func send(_ action: [String:Any], frame: String) async throws {
        var values = action; values["frame"] = frame
        let (_,h) = try await request("input",values:values)
        guard h.statusCode == 200 else { throw GlideError("PC action rejected. Check the latest screen.") }
    }
    func stop() async {
        stopped = true
        // The companion accepts an authenticated stop even before the lease arrives.
        _ = try? await request("stop",values:[:])
        lease = nil
        http.invalidateAndCancel()
    }
}
