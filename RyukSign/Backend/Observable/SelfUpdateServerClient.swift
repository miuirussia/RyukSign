import Foundation
import CryptoKit

/// No credential-bearing request may follow an HTTP redirect.
private final class SelfUpdateRedirectPolicy: NSObject, URLSessionTaskDelegate {
	func urlSession(_ session: URLSession, task: URLSessionTask,
					willPerformHTTPRedirection response: HTTPURLResponse,
					newRequest request: URLRequest,
					completionHandler: @escaping (URLRequest?) -> Void) {
		completionHandler(nil)
	}
}

@MainActor
final class SelfUpdateServerClient {
	enum Failure: Error {
		case server(Int, String?)
		case invalidResponse
		case timedOut
	}

	struct Reply: Decodable {
		let jobId: String?
		let status: String?
		let install: String?
		let error: String?
	}

	struct PreparedUpdate {
		let installURL: URL
		fileprivate let idempotencyKey: String
	}

	private struct Pending: Codable {
		let server: URL
		let tokenDigest: String
		let ipaURL: URL
		let version: String
		let bundleID: String
		let certificateDigest: String
		let idempotencyKey: String
		var jobID: String?
	}

	private static let pendingKey = "RyukSign.selfUpdateServerJob"
	private let session: URLSession
	private let defaults: UserDefaults
	private let pollInterval: UInt64
	private let maxPolls: Int

	init(session: URLSession? = nil, defaults: UserDefaults = .standard,
		 pollInterval: UInt64 = 2_000_000_000, maxPolls: Int = 1050) {
		let config = URLSessionConfiguration.ephemeral
		config.timeoutIntervalForRequest = 60
		config.timeoutIntervalForResource = 90
		self.session = session ?? URLSession(configuration: config, delegate: SelfUpdateRedirectPolicy(), delegateQueue: nil)
		self.defaults = defaults
		self.pollInterval = pollInterval
		self.maxPolls = maxPolls
	}

	nonisolated static func baseURL(_ value: String) -> URL? {
		guard var parts = URLComponents(string: value.trimmingCharacters(in: .whitespacesAndNewlines)),
			parts.scheme?.lowercased() == "https", let host = parts.host, !host.isEmpty,
			parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
			parts.path.isEmpty || parts.path == "/", parts.port.map({ (1...65535).contains($0) }) ?? true
		else { return nil }
		parts.scheme = "https"
		parts.host = host.lowercased()
		parts.path = ""
		if parts.port == 443 { parts.port = nil }
		return parts.url
	}

	private var pending: Pending? {
		defaults.data(forKey: Self.pendingKey).flatMap { try? JSONDecoder().decode(Pending.self, from: $0) }
	}

	func complete(_ update: PreparedUpdate) {
		clearPending(matching: update.idempotencyKey)
	}

	private func clearPending(matching idempotencyKey: String) {
		guard pending?.idempotencyKey == idempotencyKey else { return }
		defaults.removeObject(forKey: Self.pendingKey)
	}

	func prepare(server: URL, token: String, ipaURL: URL, version: String, bundleID: String,
				 p12: Data, provision: Data, password: String,
				 onStatus: (String) -> Void) async throws -> PreparedUpdate {
		let tokenDigest = Self.digest(Data(token.utf8))
		let certificateDigest = Self.digest(p12) + Self.digest(provision)
		var pending = self.pending
		if pending?.server != server || pending?.tokenDigest != tokenDigest || pending?.ipaURL != ipaURL
			|| pending?.version != version || pending?.bundleID != bundleID || pending?.certificateDigest != certificateDigest {
			pending = Pending(server: server, tokenDigest: tokenDigest, ipaURL: ipaURL, version: version,
				bundleID: bundleID, certificateDigest: certificateDigest, idempotencyKey: UUID().uuidString)
		}
		guard var current = pending else { throw Failure.invalidResponse }
		try save(current)
		if current.jobID == nil {
			let boundary = "RyukSign-\(UUID().uuidString)"
			var body = Self.multipart(boundary: boundary, fields: [
				("ipaUrl", ipaURL.absoluteString), ("version", version), ("bundleId", bundleID), ("p12password", password)
			], p12: p12, provision: provision)
			defer { body.resetBytes(in: 0..<body.count) }
			var request = authorized(server.appendingPathComponent("sign"), token: token, method: "POST")
			request.setValue(current.idempotencyKey, forHTTPHeaderField: "Idempotency-Key")
			request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
			let reply = try await send(request, body: body)
			guard let jobID = reply.jobId, UUID(uuidString: jobID) != nil else { throw Failure.invalidResponse }
			current.jobID = jobID
			if self.pending?.idempotencyKey == current.idempotencyKey { try save(current) }
		}
		guard let jobID = current.jobID else { throw Failure.invalidResponse }
		let jobURL = server.appendingPathComponent("sign").appendingPathComponent(jobID)
		for _ in 0..<maxPolls {
			try Task.checkCancellation()
			let reply: Reply
			do {
				reply = try await send(authorized(jobURL, token: token))
			} catch Failure.server(let status, let code) {
				if status == 404 || status == 410 { clearPending(matching: current.idempotencyKey) }
				throw Failure.server(status, code)
			}
			guard reply.jobId == jobID else { throw Failure.invalidResponse }
			switch reply.status {
			case "ready":
				// Issue a fresh short-lived OTA link even when resuming an old job.
				let link: Reply
				do {
					link = try await send(authorized(jobURL.appendingPathComponent("install-links"), token: token, method: "POST"))
				} catch Failure.server(let status, let code) {
					if status == 404 || status == 410 || code == "artifact_expired" {
						clearPending(matching: current.idempotencyKey)
					}
					throw Failure.server(status, code)
				}
				guard let raw = link.install, let url = Self.installURL(raw) else { throw Failure.invalidResponse }
				return PreparedUpdate(installURL: url, idempotencyKey: current.idempotencyKey)
			case "failed", "cancelled":
				clearPending(matching: current.idempotencyKey)
				throw Failure.server(422, reply.error ?? (reply.status == "cancelled" ? "cancelled" : nil))
			case "queued", "downloading", "signing", "uploading":
				onStatus(reply.status!)
			default: throw Failure.invalidResponse
			}
			try await Task.sleep(nanoseconds: pollInterval)
		}
		throw Failure.timedOut
	}

	func cancel(server: URL, token: String) async throws {
		guard let pending, pending.server == server,
			pending.tokenDigest == Self.digest(Data(token.utf8)) else { return }
		var url = server.appendingPathComponent("sign")
		if let jobID = pending.jobID {
			url.appendPathComponent(jobID)
		}
		var request = authorized(url, token: token, method: "DELETE")
		if pending.jobID == nil { request.setValue(pending.idempotencyKey, forHTTPHeaderField: "Idempotency-Key") }
		_ = try await send(request)
		clearPending(matching: pending.idempotencyKey)
	}

	private func authorized(_ url: URL, token: String, method: String = "GET") -> URLRequest {
		var request = URLRequest(url: url)
		request.httpMethod = method
		request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
		request.setValue("application/json", forHTTPHeaderField: "Accept")
		return request
	}

	private func send(_ request: URLRequest, body: Data? = nil) async throws -> Reply {
		for attempt in 0..<2 {
			try Task.checkCancellation()
			let result: (Data, URLResponse)
			do {
				if let body { result = try await session.upload(for: request, from: body) }
				else { result = try await session.data(for: request) }
			} catch {
				try Task.checkCancellation()
				if attempt == 0, (error as? URLError)?.code != .cancelled {
					try await Task.sleep(nanoseconds: pollInterval)
					continue
				}
				throw error
			}
			try Task.checkCancellation()
			guard let response = result.1 as? HTTPURLResponse else { throw Failure.invalidResponse }
			let reply = try? JSONDecoder().decode(Reply.self, from: result.0)
			if (200..<300).contains(response.statusCode) {
				if request.httpMethod == "DELETE", result.0.isEmpty { return Reply(jobId: nil, status: nil, install: nil, error: nil) }
				guard let reply else { throw Failure.invalidResponse }
				return reply
			}
			if attempt == 0, [500, 502, 503, 504].contains(response.statusCode) {
				try await Task.sleep(nanoseconds: pollInterval)
				continue
			}
			throw Failure.server(response.statusCode, reply?.error)
		}
		throw Failure.invalidResponse
	}

	private func save(_ pending: Pending) throws {
		defaults.set(try JSONEncoder().encode(pending), forKey: Self.pendingKey)
	}

	private static func digest(_ data: Data) -> String {
		SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
	}

	static func installURL(_ raw: String) -> URL? {
		guard let parts = URLComponents(string: raw), parts.scheme == "itms-services",
			parts.queryItems?.filter({ $0.name == "action" }).map(\.value) == ["download-manifest"],
			let manifests = parts.queryItems?.filter({ $0.name == "url" }), manifests.count == 1,
			let value = manifests.first?.value, let manifest = URLComponents(string: value),
			manifest.scheme == "https", manifest.host?.isEmpty == false,
			manifest.user == nil, manifest.password == nil else { return nil }
		return parts.url
	}

	private static func multipart(boundary: String, fields: [(String, String)], p12: Data, provision: Data) -> Data {
		var body = Data()
		for (name, value) in fields {
			body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
		}
		for (name, filename, data) in [("p12", "certificate.p12", p12), ("provision", "profile.mobileprovision", provision)] {
			body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"; filename=\"\(filename)\"\r\nContent-Type: application/octet-stream\r\n\r\n".utf8))
			body.append(data)
			body.append(Data("\r\n".utf8))
		}
		body.append(Data("--\(boundary)--\r\n".utf8))
		return body
	}
}
