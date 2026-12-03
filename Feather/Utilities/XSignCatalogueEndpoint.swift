import Foundation
import CryptoKit
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum XSignCatalogueEndpoint {
    nonisolated static let ownerURL = URL(string: "xsign-catalog://owner")!
    nonisolated static let ownerID = "xsign.core.owned"
    nonisolated static let primaryID = "xsign.core.primary"
    nonisolated static let iosBoomID = "xsign.iosboom.public"

    nonisolated static let publicCatalogue = publicFile(repository: "repo", path: ["repo.json"])
    nonisolated static let soonSnapshot = publicFile(repository: "repo", path: ["public", "sources", "ipasoon.json"])
    // Keep the existing Studio source URL as the identifier for device-side aggregation.
    nonisolated static let iosBoomCatalogue = publicFile(repository: "repo", path: ["sources", "iosboom-public.json"])
    nonisolated static let iosBoomFeeds = [
        https(host: "repository.apptesters.org", path: "/"),
        https(host: "raw.githubusercontent.com", path: "/drphe/KhoIPA/main/upload/ipaomtk.json"),
        https(host: "raw.githubusercontent.com", path: "/M1noa/Sideload-Tools/main/merged-apps-original-links-no-pal.json")
    ]

    private nonisolated static func publicFile(repository: String, path: [String]) -> URL {
        https(host: "raw.githubusercontent.com", path: (["", "ipablack", repository, "main"] + path).joined(separator: "/"))
    }

    private nonisolated static func https(host: String, path: String) -> URL {
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.path = path
        return components.url!
    }
    private nonisolated static let gatewayHostObf = "" // __XSIGN_GATEWAY_HOST__
    private nonisolated static let gatewaySecretObf = "" // __XSIGN_GATEWAY_SECRET__

    private nonisolated static func decodeObf(_ b64: String, mask: [UInt8]) -> String? {
        guard !b64.isEmpty, let raw = Data(base64Encoded: b64), !raw.isEmpty else { return nil }
        let bytes = raw.enumerated().map { $0.element ^ mask[$0.offset & 3] }
        return String(bytes: bytes, encoding: .utf8)
    }

    private nonisolated static var gatewayHost: String? {
        #if os(iOS) && !targetEnvironment(simulator) && !targetEnvironment(macCatalyst)
        return decodeObf(gatewayHostObf, mask: [0x4B, 0x2E, 0x81, 0xD7])
        #else
        return nil
        #endif
    }

    private nonisolated static var gatewaySecretData: Data? {
        #if os(iOS) && !targetEnvironment(simulator) && !targetEnvironment(macCatalyst)
        guard let text = decodeObf(gatewaySecretObf, mask: [0x3D, 0x91, 0x7A, 0xE4]) else { return nil }
        return Data(text.utf8)
        #else
        return nil
        #endif
    }

    nonisolated static func signGatewayRequest(_ request: inout URLRequest, expectedSHA256: String = "") {
        guard let url = request.url,
              let host = gatewayHost,
              url.host?.lowercased() == host.lowercased(),
              (url.path.hasPrefix("/v1/") || url.path.hasPrefix("/u/ipa/")),
              let keyData = gatewaySecretData else { return }
        let ts = String(Int(Date().timeIntervalSince1970))
        let nonce = (UUID().uuidString + UUID().uuidString)
            .replacingOccurrences(of: "-", with: "")
            .lowercased()
            .prefix(32)
        let sha = expectedSHA256.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let message = "GET:\(url.path):\(ts):\(nonce):\(sha)"
        let mac = HMAC<SHA256>.authenticationCode(for: Data(message.utf8), using: SymmetricKey(data: keyData))
        let sig = mac.map { String(format: "%02x", $0) }.joined()
        request.setValue(ts, forHTTPHeaderField: "X-XSign-TS")
        request.setValue(String(nonce), forHTTPHeaderField: "X-XSign-Nonce")
        request.setValue(sha, forHTTPHeaderField: "X-XSign-SHA256")
        request.setValue(sig, forHTTPHeaderField: "X-XSign-Sig")
    }

    nonisolated static func ownerRequest(settings: Bool) -> URLRequest {
        if let host = gatewayHost, gatewaySecretData != nil {
            let path = settings ? "/v1/config" : "/v1/repo"
            var req = URLRequest(url: https(host: host, path: path), cachePolicy: .reloadIgnoringLocalCacheData)
            signGatewayRequest(&req)
            return req
        }
        let url = settings ? publicFile(repository: "repo", path: ["xsign-config.json"]) : publicCatalogue
        return URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
    }

    nonisolated static func alternatePublicRequest(for url: URL) -> URLRequest? {
        let settings = ownerRequest(settings: true).url
        guard url == publicCatalogue || url == soonSnapshot || url == settings else { return nil }
        let file = url.pathComponents.dropFirst(4).joined(separator: "/")
        var parts = URLComponents()
        parts.scheme = "https"
        parts.host = "api.github.com"
        parts.path = "/repos/ipablack/repo/contents/" + file
        parts.queryItems = [URLQueryItem(name: "ref", value: "main")]
        guard let target = parts.url else { return nil }
        var request = URLRequest(url: target, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        request.setValue("application/vnd.github.raw+json", forHTTPHeaderField: "Accept")
        return request
    }

    nonisolated static func packageRequest(_ request: URLRequest) throws -> URLRequest {
        guard let url = request.url, XSignManagedSource.httpsURL(url.absoluteString) != nil else {
            throw URLError(.unsupportedURL)
        }
        var signed = request
        signGatewayRequest(&signed)
        return signed
    }

    nonisolated static func isOriginalSoon(_ url: URL) -> Bool {
        url.scheme == "https" && url.host?.lowercased() == "appiraq.com" && url.path == "/source.php" &&
            URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains(
                URLQueryItem(name: "action", value: "getAll")) == true
    }

    nonisolated static func archivedSoon(for url: URL, sourceID: String?) -> URL? {
        guard isOriginalSoon(url), sourceID == nil || sourceID == primaryID else { return nil }
        return soonSnapshot
    }

    nonisolated static func mayRedirect(_ task: URLSessionTask, to request: URLRequest) -> Bool {
        task.originalRequest?.value(forHTTPHeaderField: "Authorization") == nil &&
            task.originalRequest?.httpMethod != "POST" &&
            request.url.flatMap { XSignManagedSource.httpsURL($0.absoluteString) } != nil
    }
}

final class XSignCatalogRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(XSignCatalogueEndpoint.mayRedirect(task, to: request) ? request : nil)
    }
}
