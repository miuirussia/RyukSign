import Foundation

// Production Download, startDownload, source-app lookup, history and navigation run with inert
// sessions. No network or global preferences; staging is in the harness's temp dir.
typealias URLSessionDownloadTask = TestTask
typealias URLSessionTask = TestTask
final class TestTask {
	var priority: Float = 0
	var taskDescription: String?
	var originalRequest: URLRequest?
	enum State { case running, suspended, canceling, completed }
	var state: State = .running
	var resumeCount = 0
	func resume() { resumeCount += 1 }
}
final class TestSession {
	var requests: [URLRequest] = []
	func downloadTask(with request: URLRequest) -> TestTask {
		requests.append(request)
		return TestTask()
	}
	func downloadTask(withResumeData data: Data) -> TestTask { TestTask() }
	func getAllTasks(completionHandler: @escaping ([TestTask]) -> Void) { completionHandler([]) }
}
extension FileManager {
	var downloadStaging: URL { URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true) }
}
enum DownloadPhase { case queued, downloading, paused, importing, signing, installing, completed }
enum AutoSignManager { enum Action: String, Codable { case keep, install } }
enum ASRepository {
	struct App {
		struct Version { let version: String; let downloadURL: URL? }
		let currentUniqueId: String
		let sourceURL: URL?
		let currentDownloadUrl: URL?
		var currentVersion: String? = "2"
		var currentName: String { "Test app" }
		var localizedDescription: String? { "Description" }
		var iconURL: URL? { URL(string: "https://example.com/icon.png") }
	}
}
struct SourcesViewModel { static let shared = Self(); func sourceID(for source: String?) -> String? { source } }
struct AppUpdate { struct Candidate { let app: ASRepository.App }; let candidates: [Candidate] }
struct AppUpdateChecker {
	static let shared = Self()
	static var omitsOrigins = false
	func origin(for app: ASRepository.App, source sourceID: String? = nil, version: String?) -> AppOrigin? {
		guard !Self.omitsOrigins, let source = app.sourceURL else { return nil }
		return AppOrigin(source: sourceID ?? source.absoluteString, appID: nil, name: nil, version: version ?? app.currentVersion)
	}
}
final class AppNavigationManager {
	static let shared = AppNavigationManager()
	struct Target: Equatable {
		let appId: String
		let appName: String
		let sourceIdentifier: String?
	}
	var target: Target?
	func navigateToApp(appId: String, appName: String, sourceIdentifier: String?) {
		target = Target(appId: appId, appName: appName, sourceIdentifier: sourceIdentifier)
	}
}
enum SourceUserAgent {
	static var values: [URL: String] = [:]
	static var custom: String?
	static func defaultValue() -> String? { custom }
	static func value(for url: URL) -> String? { values[url] ?? custom }
}
enum GitHubToken {
	static func covers(_ url: URL?) -> Bool { url?.scheme == "https" && url?.host == "api.github.com" }
	static func authorize(_ request: inout URLRequest) {
		guard covers(request.url) else { return }
		request.setValue("Bearer fixture-token", forHTTPHeaderField: "Authorization")
	}
}
final class UIApplication {
	static let shared = UIApplication()
	var delegate: AnyObject?
}
final class AppDelegate { func submitContinuedProcessingTask() {} }
struct TestPublisher { func send() {} }
final class DownloadManager {
	static let shared = DownloadManager()
	var downloads: [Download] = []
	var recent: [DownloadRecord] = []
	var objectWillChange = TestPublisher()
	var hasDeliveredBackgroundEvents = false
	var backgroundCompletionHandler: (() -> Void)?
	var processingDownloads: [Download] { downloads.filter { $0.isImporting || $0.isSigning } }
	var isAppInBackground = false
	var _backgroundSession: TestSession! = TestSession()
	var _foregroundSession: TestSession! = TestSession()
	var resumed: [Download] = []
	func resumeDownload(_ download: Download) {
		resumed.append(download)
		download.isPaused = false
	}
	func pauseDownload(_ download: Download) { download.isPaused = true }
	@discardableResult
	func startArchive(from url: URL, id: String, appName: String?) -> Download {
		Download(id: id, url: url, onlyArchiving: true, appName: appName)
	}
	func getDownloadIndex(by id: String) -> Int? { downloads.firstIndex { $0.id == id } }
	func startProgressTimer() {}
	func resumeAllDownloads() {}
	func ensureKeepAlive() {}
	func startLiveActivityIfNeeded() {}
	func loadResumeData(for download: Download) -> Data? { nil }
	func removeResumeData(for download: Download) {}
	static func resumeDataURL(for id: String, userAgent: String? = nil, url: URL? = nil, sourceURL: URL? = nil) -> URL {
		FileManager.default.downloadStaging.appendingPathComponent(id)
	}
}

struct AppInfoPresentable { let uuid: String?; let name: String? }
struct TestSource { let identifier: String?; let name: String? }
struct Storage {
	static let shared = Storage()
	func getAppDirectory(for app: AppInfoPresentable) -> URL? { nil }
	func getSources() -> [TestSource] { [] }
}
final class DownloadHistory {
	static let shared = DownloadHistory()
	var records: [DownloadRecord] = []
	var interrupted: [DownloadRecord] = []
	func settle(_ downloadID: String) { records.removeAll { $0.failed && $0.downloadID == downloadID } }
	func add(_ record: DownloadRecord, icon: URL?) { records.insert(record, at: 0) }
	func remove(_ removed: [DownloadRecord]) {
		let ids = Set(removed.map(\.id))
		records.removeAll { ids.contains($0.id) }
	}
	func saveUnfinished(_ unfinished: [DownloadRecord]) {}
}

@main
struct SourceDownloadTests {
	@MainActor
	static func testHistoryIDCollisions() {
		let manager = DownloadManager()
		let url = URL(string: "https://example.com/history.ipa")!
		let source = URL(string: "https://example.com/history-source")!
		let app = ASRepository.App(currentUniqueId: "history-app", sourceURL: source, currentDownloadUrl: url)
		defer { SourceUserAgent.values = [:] }
		SourceUserAgent.values[source] = "Feather/1.0"
		let first = manager.startDownload(for: app, then: .keep)!
		manager.record(first, outcome: .failed, error: NSError(domain: "SourceDownloadTests", code: 1))
		manager.downloads.removeAll()
		let failed = manager.recent[0]

		SourceUserAgent.values[source] = "AltStore/2.0"
		let second = manager.startDownload(for: app)!
		assert(second.id != first.id && manager.recent[0].canRetry)
		manager.record(second, outcome: .imported)
		manager.downloads.removeAll()
		assert(manager.recent.map(\.downloadID) == [second.id, first.id])

		SourceUserAgent.values[source] = "FixtureClient/1.0"
		let third = manager.startDownload(for: app)!
		manager.record(third, outcome: .failed, error: NSError(domain: "SourceDownloadTests", code: 2))
		manager.downloads.removeAll()
		assert(manager.recent.count == 3 && Set(manager.recent.map(\.id)).count == 3)
		assert(manager.failedDownloads.map(\.downloadID) == [third.id, first.id])
		manager.restart(failed)
		let retried = manager.downloads[0]
		assert(retried.userAgent == first.userAgent && retried.origin == first.origin)
		assert(retried.requestedVersion == first.requestedVersion && retried.action == .keep)
		assert(retried.hasSourceAppOwner && retried.sourceAppID == app.currentUniqueId)
		assert(manager.recent.map(\.downloadID) == [third.id, second.id])
	}

	@MainActor
	static func testSharedURLVersions() {
		let manager = DownloadManager()
		let url = URL(string: "https://example.com/shared.ipa")!
		let source = URL(string: "https://example.com/version-source")!
		let app = ASRepository.App(currentUniqueId: "version-app", sourceURL: source, currentDownloadUrl: url)
		let first = manager.startDownload(for: app, then: .keep)!
		let oldVersion = ASRepository.App.Version(version: "1", downloadURL: url)
		let old = manager.startDownload(for: app, version: oldVersion, then: .install)!
		assert(old !== first && old.id != first.id && manager.downloads.count == 2)
		assert(first.requestedVersion == "2" && old.requestedVersion == "1")
		assert(first.origin?.version == "2" && old.origin?.version == "1")
		assert(manager.startDownload(for: app, version: oldVersion, then: .keep) === old)
		assert(first.action == .keep && old.action == .install)

		// Origin can be unavailable while the update checker is still computing.
		AppUpdateChecker.omitsOrigins = true
		defer { AppUpdateChecker.omitsOrigins = false }
		let withoutOrigin = DownloadManager()
		let latest = withoutOrigin.startDownload(for: app)!
		let previous = withoutOrigin.startDownload(for: app, version: oldVersion)!
		assert(latest.origin == nil && previous.origin == nil && latest !== previous)
		withoutOrigin.record(previous, outcome: .failed, error: NSError(domain: "SourceDownloadTests", code: 1))
		withoutOrigin.downloads.removeAll { $0 === previous }
		withoutOrigin.restart(withoutOrigin.recent[0])
		let retried = withoutOrigin.downloads.first { $0 !== latest }!
		assert(retried.requestedVersion == "1" && retried.origin == nil)
		assert(withoutOrigin.startDownload(for: app, version: oldVersion) === retried)

		let differentOrigin = AppOrigin(source: "another-captured-source", appID: nil, name: nil, version: "2")
		let distinct = manager.startDownload(from: url, id: app.currentUniqueId,
			sourceAppID: app.currentUniqueId, sourceURL: source, requestedVersion: "2", origin: differentOrigin)
		assert(distinct !== first && distinct.origin == differentOrigin)
	}

	@MainActor
	static func testDefaultCallerDedup() {
		let manager = DownloadManager()
		let url = URL(string: "https://example.com/manual.ipa")!
		let source = URL(string: "https://example.com/manual-source")!
		let first = manager.startDownload(from: url)
		assert(manager.startDownload(from: url) === first)
		assert(manager.startDownload(from: url, id: "FeatherManualDownload_\(UUID().uuidString)") === first)
		let changed = manager.startDownload(from: url, userAgent: "Feather/1.0")
		changed.isPaused = true
		assert(manager.startDownload(from: url, userAgent: "Feather/1.0") === changed)
		assert(manager.resumed.count == 1 && manager._foregroundSession.requests.count == 2)

		// Explicit source owners stay isolated from generic requests and one another.
		let owned = manager.startDownload(from: url, sourceAppID: "owner-a", sourceURL: source)
		assert(owned !== first)
		assert(manager.startDownload(from: url, sourceAppID: "owner-a", sourceURL: source) === owned)
		assert(manager.startDownload(from: url, sourceAppID: "owner-b", sourceURL: source) !== owned)
		let unlocatedOwner = manager.startDownload(from: url, sourceAppID: "owner-a")
		assert(unlocatedOwner !== first && manager.startDownload(from: url) === first)
		let sourceFirst = DownloadManager()
		let sourceDownload = sourceFirst.startDownload(from: url, sourceAppID: "owner-a")
		assert(sourceFirst.startDownload(from: url) !== sourceDownload)

		manager.record(first, outcome: .failed, error: NSError(domain: "SourceDownloadTests", code: 1))
		manager.downloads.removeAll { $0 === first }
		manager.restart(manager.recent[0])
		let retried = manager.downloads.last!
		assert(!retried.hasSourceAppOwner && manager.startDownload(from: url) === retried)
	}

	@MainActor
	static func testStableNavigation() {
		let manager = DownloadManager()
		let url = URL(string: "https://example.com/navigation.ipa")!
		let source = URL(string: "https://example.com/navigation-source")!
		let origin = AppOrigin(source: "captured-catalog-id", appID: "navigation-app", name: "Fixture", version: "2")
		let first = manager.startDownload(from: url, id: "navigation-app", sourceAppID: "navigation-app",
			sourceURL: source, requestedVersion: "2", origin: origin)
		let changed = manager.startDownload(from: url, id: first.id, userAgent: "Feather/1.0",
			sourceAppID: first.sourceAppID, sourceURL: source, requestedVersion: "2", origin: origin)
		assert(changed.id != first.id && changed.sourceAppID == first.sourceAppID)
		DownloadNavigationHelper.handleAppNameTap(for: changed)
		assert(AppNavigationManager.shared.target == .init(appId: "navigation-app",
			appName: changed.fileName, sourceIdentifier: "captured-catalog-id"))

		let otherOrigin = AppOrigin(source: "other-catalog-id", appID: "navigation-app", name: "Fixture", version: "2")
		let otherSource = URL(string: "https://example.com/other-navigation-source")!
		let other = manager.startDownload(from: url, id: first.id, sourceAppID: first.sourceAppID,
			sourceURL: otherSource, requestedVersion: "2", origin: otherOrigin)
		DownloadNavigationHelper.handleAppNameTap(for: other)
		assert(AppNavigationManager.shared.target?.sourceIdentifier == otherOrigin.source)
		assert(AppNavigationManager.shared.target?.appId == first.sourceAppID)

		manager.record(changed, outcome: .failed, error: NSError(domain: "SourceDownloadTests", code: 1))
		manager.downloads.removeAll { $0 === changed }
		manager.restart(manager.recent[0])
		let retried = manager.downloads.last!
		assert(retried.id != first.sourceAppID && retried.origin == origin)
		DownloadNavigationHelper.handleAppNameTap(for: retried)
		assert(AppNavigationManager.shared.target == .init(appId: first.sourceAppID,
			appName: retried.fileName, sourceIdentifier: origin.source))
	}

	@MainActor
	static func testGlobalUserAgentAndExplicitSource() {
		let manager = DownloadManager()
		let url = URL(string: "https://example.com/global.ipa")!
		let source = URL(string: "https://example.com/global-source")!
		let app = ASRepository.App(currentUniqueId: "global-app", sourceURL: source, currentDownloadUrl: url)
		defer { SourceUserAgent.custom = nil; SourceUserAgent.values = [:] }

		let original = manager.startDownload(from: url)
		SourceUserAgent.custom = "Feather/2.9 FixtureNetwork"
		let direct = manager.startDownload(from: url)
		assert(direct !== original && direct.userAgent == SourceUserAgent.custom)
		let sourced = manager.startDownload(for: app, from: "catalog-id")!
		assert(sourced.origin?.source == "catalog-id")
		assert(sourced.userAgent == SourceUserAgent.custom)
		assert(manager._foregroundSession.requests.last?.value(forHTTPHeaderField: "User-Agent") == SourceUserAgent.custom)

		SourceUserAgent.values[source] = "AltStore/2.0"
		let overridden = manager.startDownload(for: app, from: "catalog-id")!
		assert(overridden !== sourced && overridden.userAgent == "AltStore/2.0")

		manager.record(original, outcome: .failed, error: NSError(domain: "SourceDownloadTests", code: 1))
		manager.downloads.removeAll { $0 === original }
		manager.restart(manager.recent[0])
		let retried = manager.downloads.last!
		assert(retried.userAgent == nil && !retried.hasSourceAppOwner)
		assert(manager._foregroundSession.requests.last?.value(forHTTPHeaderField: "User-Agent") == nil)
	}

	@MainActor
	static func testPersistentRequestContext() throws {
		let manager = DownloadManager()
		let url = URL(string: "https://example.com/persisted.ipa")!
		let source = URL(string: "https://example.com/persisted-source")!
		let app = ASRepository.App(currentUniqueId: "persisted-app", sourceURL: source, currentDownloadUrl: url)
		SourceUserAgent.values[source] = "Feather/1.0"
		defer { SourceUserAgent.values = [:] }
		let download = manager.startDownload(for: app, then: .install)!
		manager.record(download, outcome: .failed, error: NSError(domain: "SourceDownloadTests", code: 1))
		let data = try JSONEncoder().encode(manager.recent[0])
		let record = try JSONDecoder().decode(DownloadRecord.self, from: data)
		assert(record.sourceAppID == app.currentUniqueId && record.sourceURL == source)
		assert(record.userAgent == "Feather/1.0" && record.requestedVersion == "2")
		assert(record.iconURL == app.iconURL && record.action == .install)
		let reopened = DownloadManager()
		reopened.restart(record)
		assert(reopened.downloads[0].sourceAppID == download.sourceAppID)
		assert(reopened.downloads[0].userAgent == download.userAgent)
		assert(reopened.downloads[0].requestedVersion == download.requestedVersion)
		assert(reopened.downloads[0].iconURL == download.iconURL)

		// Upstream histories have no fork request metadata.
		var legacy = try JSONSerialization.jsonObject(with: data) as! [String: Any]
		for key in ["sourceAppID", "sourceURL", "userAgent", "requestedVersion"] { legacy.removeValue(forKey: key) }
		let old = try JSONDecoder().decode(DownloadRecord.self, from: JSONSerialization.data(withJSONObject: legacy))
		assert(old.sourceAppID == nil && old.sourceURL == nil && old.userAgent == nil && old.requestedVersion == nil)
	}

	@MainActor
	static func testBackgroundRecovery() {
		let source = URL(string: "https://github.com/example/apps")!
		let url = URL(string: "https://api.github.com/repos/example/apps/releases/assets/123")!
		let app = ASRepository.App(currentUniqueId: "github-app", sourceURL: source, currentDownloadUrl: url)
		SourceUserAgent.values[source] = "FixtureClient/2.0"
		defer {
			SourceUserAgent.values = [:]
			DownloadHistory.shared.records = []
			DownloadHistory.shared.interrupted = []
		}
		let manager = DownloadManager()
		let first = manager.startDownload(for: app, then: .install)!
		let changed = manager.startDownload(from: url, id: first.id, userAgent: "OtherClient/1.0")
		assert(first.task?.taskDescription == first.id && changed.task?.taskDescription == changed.id)
		assert(changed.id != first.id)
		let request = manager._foregroundSession.requests[0]
		assert(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-token")
		assert(request.value(forHTTPHeaderField: "User-Agent") == "FixtureClient/2.0")
		manager.record(first, outcome: .failed)
		let record = manager.recent[0]
		DownloadHistory.shared.interrupted = [record]

		let reopened = DownloadManager()
		reopened.recent = [record]
		let task = TestTask()
		task.taskDescription = record.downloadID
		let restored = reopened.adopt(task)!
		assert(restored.task === task && restored.isActive && reopened.recent.isEmpty)
		assert(restored.sourceAppID == first.sourceAppID && restored.hasSourceAppOwner)
		assert(restored.sourceURL == source && restored.userAgent == first.userAgent)
		assert(restored.requestedVersion == first.requestedVersion && restored.origin == first.origin)
		assert(restored.action == .install && restored.iconURL == first.iconURL)
		assert(reopened.download(of: app) === restored && reopened.adopt(task) == nil)

		var completed = false
		reopened.hasDeliveredBackgroundEvents = true
		reopened.backgroundCompletionHandler = { completed = true }
		restored.beginImport()
		reopened.finishBackgroundEvents()
		assert(!completed && reopened.hasDeliveredBackgroundEvents)
		restored.endImport()
		reopened.finishBackgroundEvents()
		assert(completed && !reopened.hasDeliveredBackgroundEvents && reopened.backgroundCompletionHandler == nil)
	}

	@MainActor
	static func testVersionRequestLookup() {
		let manager = DownloadManager()
		let url = URL(string: "https://example.com/shared.ipa")!
		let source = URL(string: "https://example.com/source")!
		let app = ASRepository.App(currentUniqueId: "owner", sourceURL: source, currentDownloadUrl: url)
		let version = ASRepository.App.Version(version: "1", downloadURL: url)
		_ = manager.startDownload(from: url)
		_ = manager.startDownload(for: ASRepository.App(currentUniqueId: "other", sourceURL: source, currentDownloadUrl: url), version: version)
		_ = manager.startDownload(for: app)
		let expected = manager.startDownload(for: app, version: version)!
		assert(manager.getDownload(for: app, version: version) === expected)
		assert(manager.versionHistoryLookup(app, version) === expected)
		SourceUserAgent.values[source] = "Changed/1"
		defer { SourceUserAgent.values = [:] }
		assert(manager.getDownload(for: app, version: version) == nil)
		let changed = manager.startDownload(for: app, version: version)!
		assert(manager.getDownload(for: app, version: version) === changed)
		assert(manager.getDownload(for: app, version: .init(version: "missing", downloadURL: url)) == nil)
		assert(manager.getDownload(for: app, version: .init(version: "1", downloadURL: nil)) == nil)
	}

	@MainActor
	static func main() async throws {
		UserDefaults.standard.register(defaults: [DownloadManager.keepRecentKey: true])
		try testPersistentRequestContext()
		testGlobalUserAgentAndExplicitSource()
		testHistoryIDCollisions()
		testSharedURLVersions()
		testVersionRequestLookup()
		testDefaultCallerDedup()
		testStableNavigation()
		testBackgroundRecovery()
		let manager = DownloadManager()
		let url = URL(string: "https://example.com/app.ipa")!
		let oldURL = URL(string: "https://example.com/old.ipa")!
		let source = URL(string: "https://example.com/source")!
		let otherSource = URL(string: "https://example.com/other-source")!
		let app = ASRepository.App(currentUniqueId: "app", sourceURL: source, currentDownloadUrl: url)
		SourceUserAgent.values[source] = "Feather/1.0"
		let first = manager.startDownload(for: app, then: .keep)!
		assert(first.origin == AppOrigin(source: source.absoluteString, appID: nil, name: nil, version: "2"))
		assert(first.action == .keep && first.sourceAppID == app.currentUniqueId)

		// Matching requests reuse the task without replacing its initial metadata.
		let repeated = manager.startDownload(for: app, then: .install)!
		assert(repeated === first && first.action == .keep && manager.downloads.count == 1)
		let old = manager.startDownload(for: app, version: .init(version: "1", downloadURL: oldURL), then: .install)!
		assert(old !== first && old.url == oldURL && old.action == .install)
		assert(old.origin?.version == "1" && first.origin?.version == "2")
		assert(old.sourceAppID == first.sourceAppID && old.id != first.id)

		SourceUserAgent.values[source] = "AltStore/2.0"
		let changed = manager.startDownload(for: app, then: .install)!
		assert(changed !== first && changed.userAgent == "AltStore/2.0")
		changed.isPaused = true
		assert(manager.startDownload(for: app, then: .keep) === changed)
		assert(manager.resumed.count == 1 && changed.action == .install)
		assert(first.userAgent == "Feather/1.0" && first.action == .keep)

		// Identical URL, headers and app ID from a different source have a different owner.
		SourceUserAgent.values[otherSource] = "AltStore/2.0"
		let otherApp = ASRepository.App(currentUniqueId: "app", sourceURL: otherSource, currentDownloadUrl: url)
		let other = manager.startDownload(for: otherApp)!
		assert(other !== changed && manager.getDownload(for: otherApp) === other)
		assert(manager.getDownload(for: app) === first)
		assert(manager.download(for: .init(candidates: [.init(app: otherApp)])) === other)
		assert(Set(manager.downloads.map(\.id)).count == manager.downloads.count)
		assert(manager._foregroundSession.requests.map(\.url) == [url, oldURL, url, url])
		assert(manager._foregroundSession.requests.map { $0.value(forHTTPHeaderField: "User-Agent") } ==
			["Feather/1.0", "Feather/1.0", "AltStore/2.0", "AltStore/2.0"])

		// Retry retains owner, URL, UA and metadata, including when its old ID is occupied.
		manager.record(old, outcome: .failed, error: NSError(domain: "SourceDownloadTests", code: 1))
		let record = manager.recent[0]
		manager.downloads.removeAll { $0 === old }
		manager.removeRecord(record)
		let occupied = manager.startDownload(from: url, id: record.downloadID)
		manager.restart(record)
		let retried = manager.downloads.first { $0.url == oldURL }!
		assert(retried.id != occupied.id && retried.sourceAppID == old.sourceAppID)
		assert(retried.sourceURL == source && retried.userAgent == "Feather/1.0")
		assert(retried.origin == old.origin && retried.action == old.action && manager.recent.isEmpty)
		manager.downloads.removeAll { $0 === first || $0 === changed }
		assert(manager.getDownload(for: app) === retried)
		manager.record(retried, outcome: .failed, error: NSError(domain: "SourceDownloadTests", code: 2))
		manager.restart(manager.recent[0])
		assert(manager.downloads.filter { $0.url == oldURL }.count == 1)

		// Generic task IDs do not turn identical URL/header requests into different owners.
		let direct = manager.startDownload(from: url, id: "manual")
		let directChanged = manager.startDownload(from: url, id: "manual", userAgent: "Feather/1.0")
		assert(directChanged !== direct && directChanged.id != direct.id)
		assert(manager.startDownload(from: url, id: "manual", userAgent: "Feather/1.0") === directChanged)
		assert(manager.startDownload(from: url, id: "another-task") === direct)

		// Identical filenames remain readable until each download's own async import ends.
		let root = FileManager.default.downloadStaging
		try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
		let inputA = root.appendingPathComponent("input-a")
		let inputB = root.appendingPathComponent("input-b")
		try Data("feather-binary".utf8).write(to: inputA)
		try Data("altstore-binary".utf8).write(to: inputB)
		first.beginImport()
		changed.beginImport()
		let stagedA = try first.stageFile(at: inputA, suggestedFileName: "App.ipa")
		let stagedB = try changed.stageFile(at: inputB, suggestedFileName: "App.ipa")
		assert(stagedA != stagedB && stagedA.lastPathComponent == "App.ipa" && stagedB.lastPathComponent == "App.ipa")
		let bytes = try await Task.detached { try (Data(contentsOf: stagedA), Data(contentsOf: stagedB)) }.value
		assert(bytes.0 == Data("feather-binary".utf8) && bytes.1 == Data("altstore-binary".utf8))
		first.endImport()
		assert(!FileManager.default.fileExists(atPath: first.stagingDirectory.path))
		let remaining = try Data(contentsOf: stagedB)
		assert(remaining == Data("altstore-binary".utf8))
		changed.endImport()
		assert(!FileManager.default.fileExists(atPath: changed.stagingDirectory.path))

		await withCheckedContinuation { continuation in
			DispatchQueue.main.async { continuation.resume() }
		}
		assert(first.task?.resumeCount == 1 && changed.task?.resumeCount == 1)
		print("Source download identity, metadata, retry, headers and staging checks passed")
	}
}
