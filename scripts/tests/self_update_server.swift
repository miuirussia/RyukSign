import Foundation

private final class StubProtocol: URLProtocol {
	static var handler: (URLRequest) throws -> (Int, String) = { _ in fatalError("No handler") }
	override class func canInit(with request: URLRequest) -> Bool { true }
	override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
	override func startLoading() {
		do {
			let (status, json) = try Self.handler(request)
			let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
			client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
			client?.urlProtocol(self, didLoad: Data(json.utf8))
			client?.urlProtocolDidFinishLoading(self)
		} catch { client?.urlProtocol(self, didFailWithError: error) }
	}
	override func stopLoading() {}
}

@main
struct ServerProtocolTests {
	@MainActor
	static func main() async throws {
		let server = URL(string: "https://patch.example.com")!
		let ipa = URL(string: "https://github.com/miuirussia/RyukSign/releases/download/v4.4.0/RyukSign.ipa")!
		let job = UUID().uuidString
		let link = "itms-services://?action=download-manifest&url=https%3A%2F%2Fpatch.example.com%2Fmanifest.plist"
		let suite = "SelfUpdateProtocolTests.\(UUID().uuidString)"
		let defaults = UserDefaults(suiteName: suite)!
		defer { defaults.removePersistentDomain(forName: suite) }
		let config = URLSessionConfiguration.ephemeral
		config.protocolClasses = [StubProtocol.self]
		let session = URLSession(configuration: config)
		defer { session.invalidateAndCancel() }
		func client() -> SelfUpdateServerClient {
			SelfUpdateServerClient(session: session, defaults: defaults, pollInterval: 0, maxPolls: 4)
		}
		func prepare(_ client: SelfUpdateServerClient) async throws -> URL {
			try await client.prepare(server: server, token: "ipe_private-token", ipaURL: ipa,
				version: "4.4.0", bundleID: "ryuk2.anoxclan.com", p12: Data("private-p12".utf8),
				provision: Data("private-provision".utf8), password: "private-password", onStatus: { _ in }).installURL
		}
		for invalid in ["http://patch.example.com", "https://user:pass@patch.example.com", "https://patch.example.com/sign", "https://patch.example.com?token=x", "https://patch.example.com#x", "https://patch.example.com:0"] {
			precondition(SelfUpdateServerClient.baseURL(invalid) == nil, invalid)
		}
		precondition(SelfUpdateServerClient.baseURL(" https://PATCH.example.com:443/ ") == server)
		precondition(SelfUpdateServerClient.installURL("https://example.com") == nil)
		precondition(SelfUpdateServerClient.installURL("itms-services://?action=download-manifest&url=http%3A%2F%2Fexample.com") == nil)
		precondition(SelfUpdateServerClient.installURL(link) != nil)

		// An interrupted poll resumes from a persisted job without uploading credentials again.
		var creates = 0
		var key: String?
		StubProtocol.handler = { request in
			precondition(request.value(forHTTPHeaderField: "Authorization") == "Bearer ipe_private-token")
			if request.httpMethod == "POST", request.url?.path == "/sign" {
				creates += 1
				key = request.value(forHTTPHeaderField: "Idempotency-Key")
				precondition(UUID(uuidString: key!) != nil)
				precondition(request.value(forHTTPHeaderField: "Content-Type")?.hasPrefix("multipart/form-data;") == true)
				return (202, "{\"jobId\":\"\(job)\",\"status\":\"queued\"}")
			}
			throw URLError(.networkConnectionLost)
		}
		do { _ = try await prepare(client()); preconditionFailure("Expected disconnection") }
		catch is URLError {}
		precondition(creates == 1)
		let persisted = String(data: defaults.data(forKey: "RyukSign.selfUpdateServerJob")!, encoding: .utf8)!
		for secret in ["ipe_private-token", "private-p12", "private-provision", "private-password"] {
			precondition(!persisted.contains(secret), "Persisted a credential")
		}
		var polls = 0
		StubProtocol.handler = { request in
			precondition(request.value(forHTTPHeaderField: "Authorization") == "Bearer ipe_private-token")
			if request.httpMethod == "GET", request.url?.path == "/sign/\(job)" {
				polls += 1
				return (200, "{\"jobId\":\"\(job)\",\"status\":\"\(polls == 1 ? "signing" : "ready")\"}")
			}
			precondition(request.httpMethod == "POST" && request.url?.path == "/sign/\(job)/install-links")
			return (201, "{\"install\":\"\(link)\",\"expiresAt\":\"2026-12-06T19:00:00Z\"}")
		}
		let install = try await prepare(client())
		precondition(install == URL(string: link)!)
		precondition(polls == 2 && creates == 1)

		// Failure clears the old job so retry can resubmit using corrected credentials.
		StubProtocol.handler = { _ in (200, "{\"jobId\":\"\(job)\",\"status\":\"failed\",\"error\":\"bad_cert\"}") }
		do { _ = try await prepare(client()); preconditionFailure("Expected bad certificate") }
		catch SelfUpdateServerClient.Failure.server(_, let code) { precondition(code == "bad_cert") }
		precondition(defaults.data(forKey: "RyukSign.selfUpdateServerJob") == nil)

		// A lost acknowledgement retries POST with the same idempotency key.
		var attempts = 0
		key = nil
		StubProtocol.handler = { request in
			if request.url?.path == "/sign" {
				attempts += 1
				let next = request.value(forHTTPHeaderField: "Idempotency-Key")!
				if let key { precondition(key == next) } else { key = next }
				if attempts == 1 { throw URLError(.networkConnectionLost) }
				return (202, "{\"jobId\":\"\(job)\",\"status\":\"queued\"}")
			}
			return (200, "{\"jobId\":\"\(job)\",\"status\":\"cancelled\"}")
		}
		do { _ = try await prepare(client()); preconditionFailure("Expected cancellation") }
		catch SelfUpdateServerClient.Failure.server(_, let code) { precondition(code == "cancelled") }
		precondition(attempts == 2)

		// Invalid credentials must not be retried automatically.
		attempts = 0
		StubProtocol.handler = { _ in attempts += 1; return (401, "{\"error\":\"invalid_token\"}") }
		do { _ = try await prepare(client()); preconditionFailure("Expected authentication error") }
		catch SelfUpdateServerClient.Failure.server(let status, _) { precondition(status == 401) }
		precondition(attempts == 1)
		try await SelfUpdateLifecycleTests.run()
		print("Self-update protocol checks passed")
	}
}
