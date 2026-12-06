import Foundation

private struct CheckFailure: Error, CustomStringConvertible {
	let description: String
}

private func check(_ condition: Bool, _ message: String) throws {
	if !condition { throw CheckFailure(description: message) }
}

@MainActor
private final class Gate {
	private var released = false
	private var continuation: CheckedContinuation<Void, Never>?

	func wait() async {
		if !released { await withCheckedContinuation { continuation = $0 } }
	}

	func release() {
		released = true
		continuation?.resume()
		continuation = nil
	}
}

private final class LifecycleProtocol: URLProtocol {
	@MainActor static var handler: (URLRequest) async throws -> (Int, String) = { _ in
		throw CheckFailure(description: "Unexpected request")
	}
	private var loading: Task<Void, Never>?

	override class func canInit(with request: URLRequest) -> Bool { true }
	override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
	override func startLoading() {
		loading = Task { @MainActor in
			do {
				let (status, json) = try await Self.handler(request)
				try Task.checkCancellation()
				let response = HTTPURLResponse(url: request.url!, statusCode: status,
					httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
				client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
				client?.urlProtocol(self, didLoad: Data(json.utf8))
				client?.urlProtocolDidFinishLoading(self)
			} catch { client?.urlProtocol(self, didFailWithError: error) }
		}
	}
	override func stopLoading() { loading?.cancel() }
}

@MainActor
private final class Fixture {
	let server = URL(string: "https://patch.example.com")!
	let job = UUID().uuidString
	let link = "itms-services://?action=download-manifest&url=https%3A%2F%2Fpatch.example.com%2Fmanifest.plist"
	let suite = "SelfUpdateLifecycleTests.\(UUID().uuidString)"
	let defaults: UserDefaults
	let session: URLSession
	let client: SelfUpdateServerClient
	var data: Data? { defaults.data(forKey: "RyukSign.selfUpdateServerJob") }
	var pending: [String: Any]? {
		data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
	}

	init(maxPolls: Int = 4) {
		defaults = UserDefaults(suiteName: suite)!
		let configuration = URLSessionConfiguration.ephemeral
		configuration.protocolClasses = [LifecycleProtocol.self]
		session = URLSession(configuration: configuration)
		client = SelfUpdateServerClient(session: session, defaults: defaults, pollInterval: 0, maxPolls: maxPolls)
	}

	deinit {
		session.invalidateAndCancel()
		defaults.removePersistentDomain(forName: suite)
	}

	func prepare(version: String = "4.4.0") async throws -> URL {
		try await prepareUpdate(version: version).installURL
	}

	func prepareUpdate(version: String = "4.4.0") async throws -> SelfUpdateServerClient.PreparedUpdate {
		try await client.prepare(server: server, token: "token", ipaURL: URL(string: "https://example.com/update.ipa")!,
			version: version, bundleID: "ryuk2.anoxclan.com", p12: Data([1]), provision: Data([2]),
			password: "password", onStatus: { _ in })
	}

	func disconnect(acknowledged: Bool) async throws {
		LifecycleProtocol.handler = { [job] request in
			if acknowledged, request.httpMethod == "POST" { return (202, Self.reply(job, "queued")) }
			throw URLError(.networkConnectionLost)
		}
		do { _ = try await prepare(); throw CheckFailure(description: "Expected disconnection") }
		catch is URLError {}
		try check(data != nil, "Disconnection lost pending state")
	}

	static func reply(_ job: String, _ status: String) -> String {
		"{\"jobId\":\"\(job)\",\"status\":\"\(status)\"}"
	}
}

@MainActor
enum SelfUpdateLifecycleTests {
	static func run() async throws {
		defer {
			LifecycleProtocol.handler = { _ in throw CheckFailure(description: "Unexpected request after tests") }
		}
		var failures: [String] = []
		func run(_ name: String, _ test: () async throws -> Void) async {
			let watchdog = Task {
				try await Task.sleep(nanoseconds: 20_000_000_000)
				fatalError("Lifecycle test timed out: \(name)")
			}
			defer { watchdog.cancel() }
			do { try await test(); print("PASS: \(name)") }
			catch { failures.append("\(name): \(error)"); print("FAIL: \(name): \(error)") }
		}
		await run("lost acknowledgement cancellation uses its signing key", cancelLostAcknowledgement)
		await run("failed cancellation preserves resumable state", failedCancellation)
		await run("known job cancellation uses the job endpoint", cancelKnownJob)
		await run("delayed DELETE preserves a newer job", delayedCancellation)
		await run("old terminal responses preserve a newer job", delayedTerminalResponse)
		await run("expired install links permit a new signing key", expiredLinks)
		await run("task cancellation preserves state and resumes the same job", cancelledTasks)
		await run("poll timeout preserves the job", pollTimeout)
		await run("transient refresh failures preserve the job", failedRefresh)
		await run("cancelling DELETE preserves resumable state", cancelledDelete)
		await run("late signing acknowledgement preserves a newer job", delayedAcknowledgement)
		await run("OTA cancellation and timeout preserve the prepared job", incompleteInstallation)
		await run("confirmed OTA completion clears only its own job", completedInstallation)
		if !failures.isEmpty { throw CheckFailure(description: failures.joined(separator: "\n")) }
	}

	private static func cancelLostAcknowledgement() async throws {
		let fixture = Fixture()
		try await fixture.disconnect(acknowledged: false)
		let key = fixture.pending?["idempotencyKey"] as? String
		var deletes = 0
		LifecycleProtocol.handler = { request in
			try check(request.httpMethod == "DELETE" && request.url?.path == "/sign", "Expected DELETE /sign")
			try check(request.value(forHTTPHeaderField: "Authorization") == "Bearer token", "Missing token")
			try check(request.value(forHTTPHeaderField: "Idempotency-Key") == key, "Cancellation changed signing key")
			deletes += 1
			return (204, "")
		}
		try await fixture.client.cancel(server: fixture.server, token: "token")
		try check(deletes == 1, "Unacknowledged job was not cancelled remotely")
		try check(fixture.data == nil, "Confirmed cancellation retained pending state")
	}

	private static func failedCancellation() async throws {
		for acknowledged in [false, true] {
			for status in [401, 404, 410, 500, -1] {
				let fixture = Fixture()
				try await fixture.disconnect(acknowledged: acknowledged)
				let before = fixture.data
				LifecycleProtocol.handler = { _ in
					if status == -1 { throw URLError(.networkConnectionLost) }
					return (status, "{\"error\":\"cancel_failed\"}")
				}
				var failed = false
				do { try await fixture.client.cancel(server: fixture.server, token: "token") }
				catch { failed = true }
				try check(failed, "Cancellation without confirmation succeeded (ack=\(acknowledged), status=\(status))")
				try check(fixture.data == before, "Failed cancellation erased resumable state")
			}
		}
	}

	private static func cancelKnownJob() async throws {
		let fixture = Fixture()
		try await fixture.disconnect(acknowledged: true)
		var deletes = 0
		LifecycleProtocol.handler = { request in
			try check(request.httpMethod == "DELETE" && request.url?.path == "/sign/\(fixture.job)", "Wrong job cancellation endpoint")
			deletes += 1
			return (200, Fixture.reply(fixture.job, "cancelled"))
		}
		try await fixture.client.cancel(server: fixture.server, token: "token")
		try check(deletes == 1 && fixture.data == nil, "Known job cancellation did not finish")
	}

	private static func delayedCancellation() async throws {
		let fixture = Fixture()
		try await fixture.disconnect(acknowledged: true)
		let started = Gate(), finish = Gate()
		defer { finish.release() }
		let nextJob = UUID().uuidString
		var creates = 0
		LifecycleProtocol.handler = { request in
			if request.httpMethod == "DELETE" {
				started.release()
				await finish.wait()
				return (204, "")
			}
			if request.httpMethod == "POST" { creates += 1; return (202, Fixture.reply(nextJob, "queued")) }
			throw URLError(.networkConnectionLost)
		}
		let cancellation = Task { try await fixture.client.cancel(server: fixture.server, token: "token") }
		await started.wait()
		do { _ = try await fixture.prepare(version: "4.3.1") }
		catch is URLError {}
		let newer = fixture.data
		finish.release()
		try await cancellation.value
		try check(fixture.data == newer && newer != nil, "Old DELETE erased the newer job")
		LifecycleProtocol.handler = { request in
			try check(request.url?.path != "/sign", "Resume created duplicate signing")
			if request.httpMethod == "GET" { return (200, Fixture.reply(nextJob, "ready")) }
			return (200, "{\"install\":\"\(fixture.link)\"}")
		}
		_ = try await fixture.prepare(version: "4.3.1")
		try check(creates == 1, "Expected one newer signing job")
	}

	private static func delayedTerminalResponse() async throws {
		for terminal in ["failed", "cancelled", "404", "410", "refresh"] {
			let fixture = Fixture()
			let started = Gate(), finish = Gate()
			defer { finish.release() }
			let nextJob = UUID().uuidString
			var creates = 0
			LifecycleProtocol.handler = { request in
				if request.url?.path == "/sign" {
					creates += 1
					return (202, Fixture.reply(creates == 1 ? fixture.job : nextJob, "queued"))
				}
				if request.url?.path == "/sign/\(nextJob)" { throw URLError(.networkConnectionLost) }
				if terminal == "refresh", request.httpMethod == "GET" { return (200, Fixture.reply(fixture.job, "ready")) }
				started.release()
				await finish.wait()
				if terminal == "refresh" { return (410, "{\"error\":\"artifact_expired\"}") }
				if let status = Int(terminal) { return (status, "{}") }
				return (200, Fixture.reply(fixture.job, terminal))
			}
			let old = Task { try await fixture.prepare() }
			await started.wait()
			do { _ = try await fixture.prepare(version: "4.3.1") }
			catch is URLError {}
			let newer = fixture.data
			finish.release()
			_ = await old.result
			try check(fixture.data == newer && newer != nil, "Old \(terminal) response erased a newer job")
		}
	}

	private static func expiredLinks() async throws {
		for (status, code) in [(404, "not_found"), (410, "gone"), (422, "artifact_expired")] {
			let fixture = Fixture()
			var keys: [String] = []
			var expired = true
			LifecycleProtocol.handler = { request in
				if request.url?.path == "/sign" {
					keys.append(request.value(forHTTPHeaderField: "Idempotency-Key")!)
					return (202, Fixture.reply(fixture.job, "queued"))
				}
				if request.httpMethod == "GET" { return (200, Fixture.reply(fixture.job, "ready")) }
				if expired { return (status, "{\"error\":\"\(code)\"}") }
				return (200, "{\"install\":\"\(fixture.link)\"}")
			}
			do { _ = try await fixture.prepare(); throw CheckFailure(description: "Expected expired link") }
			catch SelfUpdateServerClient.Failure.server {}
			try check(fixture.data == nil, "Expired refresh retained an unusable job (\(status)/\(code))")
			expired = false
			_ = try await fixture.prepare()
			try check(keys.count == 2 && keys[0] != keys[1], "Expired job retry reused the signing key")
		}
	}

	private static func cancelledTasks() async throws {
		for acknowledged in [false, true] {
			let fixture = Fixture()
			let started = Gate()
			var creates = 0
			var key: String?
			LifecycleProtocol.handler = { request in
				if request.url?.path == "/sign" {
					creates += 1
					key = request.value(forHTTPHeaderField: "Idempotency-Key")
					if acknowledged { return (202, Fixture.reply(fixture.job, "queued")) }
				}
				started.release()
				try await Task.sleep(nanoseconds: 60_000_000_000)
				throw URLError(.networkConnectionLost)
			}
			let waiting = Task { try await fixture.prepare() }
			await started.wait()
			waiting.cancel()
			_ = await waiting.result
			try check(fixture.pending?["idempotencyKey"] as? String == key && key != nil, "Task cancellation lost the signing key")
			LifecycleProtocol.handler = { request in
				if request.url?.path == "/sign" {
					try check(!acknowledged, "Acknowledged job was uploaded again")
					try check(request.value(forHTTPHeaderField: "Idempotency-Key") == key, "Resumed POST changed its key")
					return (202, Fixture.reply(fixture.job, "queued"))
				}
				if request.httpMethod == "GET" { return (200, Fixture.reply(fixture.job, "ready")) }
				return (200, "{\"install\":\"\(fixture.link)\"}")
			}
			_ = try await fixture.prepare()
			try check(creates == 1, "Cancellation created duplicate signing")
		}
	}

	private static func pollTimeout() async throws {
		let fixture = Fixture(maxPolls: 1)
		LifecycleProtocol.handler = { request in
			(202, Fixture.reply(fixture.job, request.httpMethod == "POST" ? "queued" : "signing"))
		}
		do { _ = try await fixture.prepare(); throw CheckFailure(description: "Expected poll timeout") }
		catch SelfUpdateServerClient.Failure.timedOut {}
		try check(fixture.pending?["jobID"] as? String == fixture.job, "Poll timeout erased the job")
		LifecycleProtocol.handler = { request in
			try check(request.url?.path != "/sign", "Timeout resume uploaded credentials again")
			if request.httpMethod == "GET" { return (200, Fixture.reply(fixture.job, "ready")) }
			return (200, "{\"install\":\"\(fixture.link)\"}")
		}
		_ = try await fixture.prepare()
	}

	private static func failedRefresh() async throws {
		for status in [401, 503] {
			let fixture = Fixture()
			var creates = 0
			var failing = true
			LifecycleProtocol.handler = { request in
				if request.url?.path == "/sign" {
					creates += 1
					return (202, Fixture.reply(fixture.job, "queued"))
				}
				if request.httpMethod == "GET" { return (200, Fixture.reply(fixture.job, "ready")) }
				if failing { return (status, "{}") }
				return (200, "{\"install\":\"\(fixture.link)\"}")
			}
			do { _ = try await fixture.prepare(); throw CheckFailure(description: "Expected failed refresh") }
			catch SelfUpdateServerClient.Failure.server {}
			try check(fixture.pending?["jobID"] as? String == fixture.job, "Recoverable refresh lost the job")
			failing = false
			_ = try await fixture.prepare()
			try check(creates == 1, "Refresh retry created a duplicate job")
		}
	}

	private static func cancelledDelete() async throws {
		for acknowledged in [false, true] {
			let fixture = Fixture()
			try await fixture.disconnect(acknowledged: acknowledged)
			let before = fixture.data
			let started = Gate()
			LifecycleProtocol.handler = { _ in
				started.release()
				try await Task.sleep(nanoseconds: 60_000_000_000)
				return (204, "")
			}
			let cancellation = Task { try await fixture.client.cancel(server: fixture.server, token: "token") }
			await started.wait()
			cancellation.cancel()
			do { try await cancellation.value; throw CheckFailure(description: "Expected cancellation") }
			catch is CancellationError {}
			try check(fixture.data == before, "Interrupted DELETE lost the signing key")
		}
	}

	private static func delayedAcknowledgement() async throws {
		let fixture = Fixture()
		let started = Gate(), finish = Gate()
		defer { finish.release() }
		let nextJob = UUID().uuidString
		var creates = 0
		LifecycleProtocol.handler = { request in
			if request.url?.path == "/sign" {
				creates += 1
				if creates == 1 {
					started.release()
					await finish.wait()
					return (202, Fixture.reply(fixture.job, "queued"))
				}
				return (202, Fixture.reply(nextJob, "queued"))
			}
			throw URLError(.networkConnectionLost)
		}
		let old = Task { try await fixture.prepare() }
		await started.wait()
		do { _ = try await fixture.prepare(version: "4.3.1") }
		catch is URLError {}
		let newer = fixture.data
		finish.release()
		_ = await old.result
		try check(fixture.data == newer && newer != nil, "Late POST acknowledgement overwrote a newer job")
	}

	private static func readyFixture() async throws -> (Fixture, SelfUpdateServerClient.PreparedUpdate) {
		let fixture = Fixture()
		var creates = 0
		LifecycleProtocol.handler = { request in
			if request.url?.path == "/sign" {
				creates += 1
				try check(creates == 1, "OTA retry created duplicate signing")
				return (202, Fixture.reply(fixture.job, "queued"))
			}
			if request.httpMethod == "GET" { return (200, Fixture.reply(fixture.job, "ready")) }
			return (200, "{\"install\":\"\(fixture.link)\"}")
		}
		return (fixture, try await fixture.prepareUpdate())
	}

	private static func incompleteInstallation() async throws {
		let (fixture, update) = try await readyFixture()
		let before = fixture.data
		let started = Gate()
		let waiting = Task {
			let installed = try await SelfUpdateInstallWait.wait(pollInterval: 60_000_000_000,
				progress: { started.release(); return 0.7 }, isInstalled: { false }, onProgress: { _ in })
			if installed { fixture.client.complete(update) }
		}
		await started.wait()
		waiting.cancel()
		do { try await waiting.value; throw CheckFailure(description: "Expected OTA wait cancellation") }
		catch is CancellationError {}
		try check(fixture.data == before, "OTA cancellation lost the prepared job")
		for progress in [0.0, 0.7] {
			let installed = try await SelfUpdateInstallWait.wait(pollInterval: 0, maxPolls: 2, startTimeoutPolls: 0,
				progress: { progress }, isInstalled: { false }, onProgress: { _ in })
			if installed { fixture.client.complete(update) }
			try check(!installed && fixture.data == before, "OTA timeout was treated as successful installation")
		}
		var samples = [0.7, 0.0]
		let ended = try await SelfUpdateInstallWait.wait(pollInterval: 0,
			progress: { samples.removeFirst() }, isInstalled: { false }, onProgress: { _ in })
		try check(!ended && fixture.data == before, "Progress disappearing was treated as confirmed installation")
		_ = try await fixture.prepareUpdate()
	}

	private static func completedInstallation() async throws {
		let (fixture, oldUpdate) = try await readyFixture()
		var checks = 0
		var progress = 0.0
		let installed = try await SelfUpdateInstallWait.wait(pollInterval: 0,
			progress: { 0.7 }, isInstalled: { checks += 1; return checks == 2 }, onProgress: { progress = $0 })
		try check(installed && progress == 1, "Confirmed install was not recognized")
		if installed { fixture.client.complete(oldUpdate) }
		try check(fixture.data == nil, "Confirmed install retained its pending job")
		let nextJob = UUID().uuidString
		LifecycleProtocol.handler = { request in
			if request.url?.path == "/sign" { return (202, Fixture.reply(nextJob, "queued")) }
			if request.httpMethod == "GET" { return (200, Fixture.reply(nextJob, "ready")) }
			return (200, "{\"install\":\"\(fixture.link)\"}")
		}
		let current = try await fixture.prepareUpdate(version: "4.3.1")
		let before = fixture.data
		fixture.client.complete(oldUpdate)
		try check(fixture.data == before && before != nil, "Old OTA completion erased a newer job")
		fixture.client.complete(current)
		try check(fixture.data == nil, "Matching OTA completion did not clear pending state")
	}
}
