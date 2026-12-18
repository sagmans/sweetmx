// Privacy-preserving, size-bounded HTTPS HEAD client and Location parser for GitHub releases.
//
// Sends one unauthenticated HEAD request to a fixed HTTPS URL using a transient ephemeral session,
// refuses following redirects, discards cookies, enforces system default TLS trust evaluation, and
// validates only a bounded `Location` redirect target pointing to this repository's tag prefix.

import Foundation

/// Structured failure reasons for release update checks, kept free of user data and response text.
nonisolated enum UpdateCheckError: Error, Equatable, Sendable {
    /// Endpoint failed HTTPS/host validation or fetcher was configured with non-positive limits/timeout.
    case invalidEndpoint
    /// Server replied with a non-redirect status (such as `200`, `404`, or `5xx`).
    case unexpectedHTTPStatus(Int)
    /// Redirect status lacked a `Location` header.
    case missingLocation
    /// Response was not HTTP or `Location` did not start with the fixed repository tag URL prefix.
    case invalidLocation
    /// Declared content length or `Location` UTF-8 length exceeded the configured ceiling.
    case responseTooLarge(limitBytes: Int)
    /// Tag suffix after the fixed prefix failed strict `ReleaseVersion` parsing.
    case invalidVersionString
    /// Network cancellation or URLSession transport error carrying only domain and numeric code.
    case transportFailed(domain: String, code: Int)

    /// Low-cardinality non-PII reason string safe to emit in public OSLog fields.
    var logKey: String {
        switch self {
        case .invalidEndpoint:
            "invalid-endpoint"
        case let .unexpectedHTTPStatus(code):
            "http-\(code)"
        case .missingLocation:
            "missing-location"
        case .invalidLocation:
            "invalid-location"
        case .responseTooLarge:
            "response-too-large"
        case .invalidVersionString:
            "invalid-version"
        case let .transportFailed(domain, code):
            "transport-\(domain)-\(code)"
        }
    }
}

/// Validates redirect responses from GitHub's `/releases/latest` endpoint against a strict prefix
/// and `major.minor.patch` version allowlist without decoding any untrusted body payload.
nonisolated enum UpdateLocationParser {
    /// Caps `Location` header length before decoding into a Swift `String`.
    static let maxLocationUTF8Bytes = 128
    /// Rejects unexpectedly large responses even though a HEAD redirect carries zero body bytes.
    static let maxResponseBytes = 4096
    /// Only standard HTTP redirect statuses are accepted from GitHub's `/releases/latest` endpoint.
    static let expectedRedirectStatuses: Set<Int> = [301, 302, 307, 308]

    /// Parses redirect metadata into a validated `ReleaseVersion`.
    static func parse(
        statusCode: Int,
        locationHeader: String?,
        expectedContentLength: Int64 = 0,
        maxLocationBytes: Int = maxLocationUTF8Bytes,
        maxBodyBytes: Int = maxResponseBytes
    ) -> Result<ReleaseVersion, UpdateCheckError> {
        guard maxLocationBytes > 0, maxBodyBytes > 0 else {
            return .failure(.responseTooLarge(limitBytes: max(0, min(maxLocationBytes, maxBodyBytes))))
        }
        if expectedContentLength > Int64(maxBodyBytes) {
            return .failure(.responseTooLarge(limitBytes: maxBodyBytes))
        }
        guard expectedRedirectStatuses.contains(statusCode) else {
            return .failure(.unexpectedHTTPStatus(statusCode))
        }
        guard let location = locationHeader, !location.isEmpty else {
            return .failure(.missingLocation)
        }
        guard location.utf8.count <= maxLocationBytes else {
            return .failure(.responseTooLarge(limitBytes: maxLocationBytes))
        }
        let prefixUTF8 = ReleaseEndpoint.releaseTagBaseURLString.utf8
        guard location.utf8.starts(with: prefixUTF8) else {
            return .failure(.invalidLocation)
        }
        guard let versionPart = String(
                  bytes: location.utf8.dropFirst(prefixUTF8.count),
                  encoding: .utf8
              ),
              let version = ReleaseVersion(parsing: versionPart)
        else {
            return .failure(.invalidVersionString)
        }
        return .success(version)
    }
}

/// Seam allowing `UpdateController` tests and dogfood drivers to inject scripted responses.
nonisolated protocol UpdateReleaseFetching: Sendable {
    func fetchLatestRelease() async -> Result<ReleaseVersion, UpdateCheckError>
}

/// Performs an isolated, stateless HTTPS HEAD check against GitHub's latest release redirect URL.
final nonisolated class GitHubReleaseFetcher: UpdateReleaseFetching, Sendable {
    private let endpointURL: URL
    private let maxLocationBytes: Int
    private let maxResponseBytes: Int
    private let timeoutSeconds: TimeInterval
    /// Test-only `URLProtocol` injection hook; `nil` in production so system networking handles TLS.
    private let protocolClasses: [AnyClass]?

    init(
        endpointURL: URL = ReleaseEndpoint.latestReleaseURL,
        maxLocationBytes: Int = UpdateLocationParser.maxLocationUTF8Bytes,
        maxResponseBytes: Int = UpdateLocationParser.maxResponseBytes,
        timeoutSeconds: TimeInterval = ReleaseFetchPolicy.defaultTimeoutSeconds,
        protocolClasses: [AnyClass]? = nil
    ) {
        self.endpointURL = endpointURL
        self.maxLocationBytes = maxLocationBytes
        self.maxResponseBytes = maxResponseBytes
        self.timeoutSeconds = timeoutSeconds
        self.protocolClasses = protocolClasses
    }

    func fetchLatestRelease() async -> Result<ReleaseVersion, UpdateCheckError> {
        guard maxLocationBytes > 0,
              maxResponseBytes > 0,
              timeoutSeconds.isFinite,
              timeoutSeconds > 0,
              endpointURL.scheme?.lowercased() == ReleaseFetchPolicy.httpsScheme,
              endpointURL.host != nil
        else {
            return .failure(.invalidEndpoint)
        }

        let session = URLSession(configuration: makeSessionConfiguration())
        // Release ephemeral session resources and delegate references on every exit path.
        defer { session.invalidateAndCancel() }

        do {
            // Inspect response headers immediately without consuming body bytes; `RedirectBlocker` prevents following to HTML.
            let (_, response) = try await session.bytes(for: makeRequest(), delegate: RedirectBlocker())
            guard let http = response as? HTTPURLResponse else {
                return .failure(.invalidLocation)
            }
            return UpdateLocationParser.parse(
                statusCode: http.statusCode,
                locationHeader: http.value(forHTTPHeaderField: ReleaseFetchPolicy.locationHeaderField),
                expectedContentLength: http.expectedContentLength,
                maxLocationBytes: maxLocationBytes,
                maxBodyBytes: maxResponseBytes
            )
        } catch is CancellationError {
            return .failure(.transportFailed(domain: NSURLErrorDomain, code: NSURLErrorCancelled))
        } catch {
            let nsError = error as NSError
            return .failure(.transportFailed(domain: nsError.domain, code: nsError.code))
        }
    }

    /// Builds a stateless, fail-fast session with no caches, cookies, or credential storage and TLS 1.2+.
    private func makeSessionConfiguration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = timeoutSeconds
        config.timeoutIntervalForResource = timeoutSeconds
        config.httpMaximumConnectionsPerHost = ReleaseFetchPolicy.maxConnectionsPerHost
        config.tlsMinimumSupportedProtocolVersion = .TLSv12
        if let protocolClasses {
            config.protocolClasses = protocolClasses
        }
        return config
    }

    private func makeRequest() -> URLRequest {
        var request = URLRequest(
            url: endpointURL,
            cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
            timeoutInterval: timeoutSeconds
        )
        request.httpMethod = ReleaseFetchPolicy.httpMethod
        request.httpShouldHandleCookies = false
        for (header, value) in ReleaseFetchPolicy.fixedHeaders {
            request.setValue(value, forHTTPHeaderField: header)
        }
        return request
    }
}

private nonisolated enum ReleaseFetchPolicy {
    static let defaultTimeoutSeconds: TimeInterval = 10
    static let httpMethod = "HEAD"
    static let httpsScheme = "https"
    static let locationHeaderField = "Location"
    static let maxConnectionsPerHost = 1
    /// Minimal fixed headers so CFNetwork does not advertise host OS, locale, or app version.
    static let fixedHeaders: [String: String] = [
        "User-Agent": "SweetMX",
        "Accept": "*/*",
        "Accept-Language": "*",
        "Accept-Encoding": "identity",
    ]
}

/// Refuses HTTP redirects so the raw `3xx` response and `Location` header are returned directly.
private final nonisolated class RedirectBlocker: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _: URLSession,
        task _: URLSessionTask,
        willPerformHTTPRedirection _: HTTPURLResponse,
        newRequest _: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
