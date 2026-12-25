//
//  SelfUpdateManager.swift
//  RyukSign
//
//  Created by Ryuk
//

import Foundation
import Combine
import CoreData
import UIKit
import IDeviceSwift
import OSLog

enum SelfUpdateMethod: Int {
	case server = 0
	case idevice = 1
}

struct SelfUpdateRelease: Identifiable, Equatable {
	let id: Int
	let tag: String
	let version: String
	let title: String
	let notes: String
	let publishedAt: Date?
	let downloadURL: URL?
	let isPrerelease: Bool
	let isSemver: Bool

	var isInstalled: Bool { SelfUpdateManager.compare(version, Bundle.main.ryukSignVersion) == .orderedSame }
	enum Change {
		case update, reinstall, downgrade
	}

	var change: Change {
		switch SelfUpdateManager.compare(version, Bundle.main.ryukSignVersion) {
		case .orderedDescending: .update
		case .orderedSame: .reinstall
		case .orderedAscending: .downgrade
		}
	}
}

enum SelfUpdatePhase: Equatable {
	case idle
	case queued
	case serverDownloading
	case uploading
	case downloading(Double)
	case importing
	case signing
	case installing
	case done
	case failed(String)
}

final class SelfUpdateManager: NSObject, ObservableObject {
	static let shared = SelfUpdateManager()

	@Published private(set) var latest: SelfUpdateRelease?
	@Published private(set) var latestSemver: SelfUpdateRelease?
	@Published private(set) var available: SelfUpdateRelease?
	@Published private(set) var isChecking = false
	@Published var phase: SelfUpdatePhase = .idle
	@Published var installProgress: Double = 0
	@Published var prompted: SelfUpdateRelease?
	@Published private(set) var isCancellingServerUpdate = false
	@Published private(set) var didFailServerCancellation = false

	private let _repo = "miuirussia/RyukSign"
	private let _perPage = 30

	private enum Keys {
		static let autoCheck = "Feather.selfUpdateAutoCheck"
		static let ignored = "Feather.selfUpdateIgnored"
		static let lastCheck = "Feather.selfUpdateLastCheck"
		static let method = "Feather.selfUpdateMethod"
	}

	private var _downloadContinuation: CheckedContinuation<URL, Error>?
	private var _progressHandler: ((Double) -> Void)?
	private var _flow: Task<Void, Never>?
	@MainActor private lazy var _serverClient = SelfUpdateServerClient()
	private var _isShown = false

	private override init() {
		super.init()
		UserDefaults.standard.register(defaults: [Keys.autoCheck: true])
	}

	// MARK: - Settings

	var isAutoCheckEnabled: Bool {
		get { UserDefaults.standard.bool(forKey: Keys.autoCheck) }
		set { UserDefaults.standard.set(newValue, forKey: Keys.autoCheck) }
	}

	var ignoredVersions: Set<String> {
		Set(UserDefaults.standard.stringArray(forKey: Keys.ignored) ?? [])
	}

	func resolvedCertificate() -> CertificatePair? {
		Storage.shared.certificate(for: UserDefaults.standard.string(forKey: Storage.selfUpdateCertificateKey))
			?? Storage.shared.selectedCertificate
	}

	var method: SelfUpdateMethod {
		get { SelfUpdateMethod(rawValue: UserDefaults.standard.integer(forKey: Keys.method)) ?? .server }
		set { UserDefaults.standard.set(newValue.rawValue, forKey: Keys.method); objectWillChange.send() }
	}

	var serverBaseURL: URL? {
		guard
			let url = Bundle.main.url(forResource: "SelfUpdateConfig", withExtension: "plist"),
			let dict = NSDictionary(contentsOf: url),
			let base = (dict["ServerBaseURL"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
			!base.isEmpty
		else { return nil }
		return SelfUpdateServerClient.baseURL(base)
	}

	var isServerConfigured: Bool { serverBaseURL != nil }
	var serverToken: String { serverBaseURL.flatMap { SelfUpdateTokenStore.read(server: $0) } ?? "" }

	func saveServerToken(_ value: String) throws {
		guard let server = serverBaseURL else { return }
		let token = value.trimmingCharacters(in: .whitespacesAndNewlines)
		guard token.utf8.count <= 512, token.unicodeScalars.allSatisfy({ (33...126).contains($0.value) }) else {
			throw NSError(domain: "SelfUpdate", code: -7,
				userInfo: [NSLocalizedDescriptionKey: String.localized("Enter a valid iOS Patch Engine token.")])
		}
		try SelfUpdateTokenStore.write(token, server: server)
		objectWillChange.send()
	}

	var hasPairing: Bool {
		InstallConnection.current.isPaired
	}

	var canSelfInstall: Bool {
		switch method {
		case .server: return isServerConfigured && !serverToken.isEmpty
		case .idevice: return hasPairing
		}
	}

	func ignore(_ version: String) {
		var set = ignoredVersions
		set.insert(version)
		UserDefaults.standard.set(Array(set), forKey: Keys.ignored)
		recomputeAvailable()
	}

	func unignore(_ version: String) {
		var set = ignoredVersions
		set.remove(version)
		UserDefaults.standard.set(Array(set), forKey: Keys.ignored)
		recomputeAvailable()
	}

	// MARK: - Check

	@MainActor
	func checkOnLaunch() async {
		guard isAutoCheckEnabled else { return }
		await check()
		prompted = available
	}

	@MainActor
	func check() async {
		guard !isChecking else { return }
		isChecking = true
		defer { isChecking = false }

		do {
			let releases = try await fetchReleases(page: 1)
			latestSemver = releases.filter { $0.isSemver && !$0.isPrerelease }.max {
				Self.compare($0.version, $1.version) == .orderedAscending
			}
			latest = latestSemver ?? releases.first { !$0.isPrerelease } ?? releases.first
			UserDefaults.standard.set(Date(), forKey: Keys.lastCheck)
			recomputeAvailable()
		} catch {
			Logger.misc.error("Self-update check failed: \(error.localizedDescription)")
		}
	}

	private func recomputeAvailable() {
		guard let candidate = latestSemver, Self.isSemver(Bundle.main.ryukSignVersion) else { available = nil; return }
		let isNewer = SelfUpdateManager.compare(candidate.version, Bundle.main.ryukSignVersion) == .orderedDescending
		available = (isNewer && !ignoredVersions.contains(candidate.version)) ? candidate : nil
	}

	// MARK: - Releases fetch (paginated)

	func fetchReleases(page: Int) async throws -> [SelfUpdateRelease] {
		var comps = URLComponents(string: "https://api.github.com/repos/\(_repo)/releases")!
		comps.queryItems = [
			URLQueryItem(name: "per_page", value: String(_perPage)),
			URLQueryItem(name: "page", value: String(page))
		]
		var request = URLRequest(url: comps.url!)
		request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")

		let (data, response) = try await URLSession.shared.data(for: request)
		guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
			throw NSError(domain: "SelfUpdate", code: (response as? HTTPURLResponse)?.statusCode ?? -1,
						  userInfo: [NSLocalizedDescriptionKey: String.localized("Couldn't reach GitHub releases.")])
		}

		let raw = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] ?? []
		return raw.compactMap(Self.parse)
	}

	private static func parse(_ json: [String: Any]) -> SelfUpdateRelease? {
		guard
			let id = json["id"] as? Int,
			let tag = json["tag_name"] as? String
		else { return nil }

		let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
		guard version.first?.isNumber == true else { return nil }

		let assets = json["assets"] as? [[String: Any]] ?? []
		let ipa = assets.first { ($0["name"] as? String)?.lowercased().hasSuffix(".ipa") == true }
		let downloadURL = (ipa?["browser_download_url"] as? String).flatMap(URL.init)

		var published: Date?
		if let str = json["published_at"] as? String {
			published = ISO8601DateFormatter().date(from: str)
		}

		return SelfUpdateRelease(
			id: id,
			tag: tag,
			version: version,
			title: (json["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? tag,
			notes: (json["body"] as? String) ?? "",
			publishedAt: published,
			downloadURL: downloadURL,
			isPrerelease: (json["prerelease"] as? Bool) ?? false,
			isSemver: Self.isSemver(version)
		)
	}

	static func isSemver(_ version: String) -> Bool {
		RyukSignVersion(version) != nil
	}

	// MARK: - Version compare

	static func compare(_ a: String, _ b: String) -> ComparisonResult {
		guard let lhs = RyukSignVersion(a), let rhs = RyukSignVersion(b) else {
			return a.compare(b, options: .numeric)
		}
		return lhs == rhs ? .orderedSame : (lhs < rhs ? .orderedAscending : .orderedDescending)
	}

	// MARK: - Install

	/// One cancellable task per run; a new run waits for the previous one to stop.
	@MainActor
	func beginUpdate(to release: SelfUpdateRelease) {
		guard !isCancellingServerUpdate else { return }
		didFailServerCancellation = false
		let previous = _flow
		previous?.cancel()
		_flow = Task {
			await previous?.value
			guard !Task.isCancelled else { return }
			await performUpdate(to: release)
		}
	}

	/// Whether the sheet is up. Hiding it lets a running install finish
	@MainActor
	func setShown(_ isShown: Bool) {
		_isShown = isShown
		if !isShown, phase != .installing { endFlow() }
	}

	@MainActor
	private func _finish(_ result: SelfUpdatePhase) {
		if case .failed(let message) = result, !_isShown { Toast.error(message) }
		phase = _isShown ? result : .idle
	}

	@MainActor
	func endFlow() {
		guard !isCancellingServerUpdate else { return }
		_flow?.cancel()
		if case .failed = phase {} else {
			phase = .idle
			installProgress = 0
		}
	}

	@MainActor
	func cancelServerUpdate() async {
		guard !isCancellingServerUpdate, let server = serverBaseURL else { return }
		isCancellingServerUpdate = true
		defer { isCancellingServerUpdate = false }
		let token = serverToken
		_flow?.cancel()
		if let flow = _flow { await flow.value }
		_flow = nil
		do {
			try await _serverClient.cancel(server: server, token: token)
			didFailServerCancellation = false
			phase = .idle
		} catch {
			didFailServerCancellation = true
			phase = .failed(.localized("Couldn't cancel the server update. Try again."))
		}
	}

	@MainActor
	func performUpdate(to release: SelfUpdateRelease) async {
		guard canSelfInstall else {
			let message: String = method == .server
				? (isServerConfigured
					? .localized("Add your iOS Patch Engine token in Update settings.")
					: .localized("The updater server isn't available in this build."))
				: .localized("IDevice updates need a pairing file. Set it up in Installation settings, or switch to Server.")
			_finish(.failed(message))
			return
		}
		guard let certificate = resolvedCertificate() else {
			phase = .failed(.localized("No signing certificate selected. Choose one in Update settings."))
			return
		}

		installProgress = 0
		FileLogger.log("Update \(release.version) [\(method == .server ? "server" : "idevice")] cert=\(certificate.nickname ?? Storage.shared.getProvisionFileDecoded(for: certificate)?.Name ?? "?")", category: "update")

		let keepAlive = BackgroundTaskManager(
			taskName: "SelfUpdate",
			expirationTitle: .localized("Update continuing"),
			expirationBody: .localized("The update will continue when you reopen the app")
		)
		keepAlive.start()
		defer { keepAlive.stop() }

		do {
			switch method {
			case .server:
				let installed = try await installViaServer(release: release, certificate: certificate)
				guard !Task.isCancelled else { return }
				_finish(installed ? .done : .idle)
			case .idevice:
				try await installViaIDevice(release: release, certificate: certificate)
				guard !Task.isCancelled else { return }
				_finish(.done)
			}
		} catch is CancellationError {
			phase = .idle
		} catch let error as URLError where error.code == .cancelled {
			phase = .idle
		} catch let error as SelfUpdateServerClient.Failure {
			let message: String
			switch error {
			case .server(let status, let code): message = Self.serverErrorMessage(status: status, code: code)
			case .invalidResponse: message = .localized("The updater server returned an invalid response.")
			case .timedOut: message = .localized("The server update is still running. Try again to resume waiting.")
			}
			phase = .failed(message)
		} catch {
			// Whoever cancelled already reset the phase, maybe for the next run
			guard !Task.isCancelled else { return }
			let isBlocked = method == .idevice ? await LoopbackVPN.isBlockedOnMobileData() : false
			let reason = isBlocked ? LoopbackVPN.mobileDataMessage : Self.describe(error)
			Logger.misc.error("Self-update failed: \(reason)")
			FileLogger.error("Failed: version=\(release.version) — \(reason)", category: "update")
			_finish(.failed(reason))
		}
	}

	/// IDeviceSwift errors hide their text behind no LocalizedError, so reflect out the real message.
	static func describe(_ error: Error) -> String {
		var message: String?
		var code: Int?
		for child in Mirror(reflecting: error).children {
			if child.label == "_message", let value = child.value as? String, !value.isEmpty { message = value }
			if child.label == "_code", let value = child.value as? Int32 { code = Int(value) }
		}
		guard let message else { return error.localizedDescription }
		if let code, code != 0, code != -7001 { return "\(message) (\(code))" }
		return message
	}

	@MainActor
	private func installViaServer(release: SelfUpdateRelease, certificate: CertificatePair) async throws -> Bool {
		phase = .signing
		let update = try await requestServerSign(release: release, certificate: certificate)
		try Task.checkCancellation()
		guard let bundleID = Bundle.main.bundleIdentifier else { return false }
		let before = InstalledAppState.current(for: bundleID)
		let expectedBase = RyukSignVersion(release.version)?.base ?? release.version
		phase = .installing
		guard await UIApplication.shared.open(update.installURL) else { return false }
		let installed = try await SelfUpdateInstallWait.wait(
			progress: { UIApplication.installProgress(for: bundleID) },
			isInstalled: {
				guard let before, let current = InstalledAppState.current(for: bundleID) else { return false }
				return current.version == expectedBase && current != before
			},
			onProgress: { self._setInstallProgress($0) }
		)
		try Task.checkCancellation()
		if installed { _serverClient.complete(update) }
		return installed
	}

	private func _setInstallProgress(_ value: Double) {
		if installProgress != value { installProgress = value }
	}

	@MainActor
	private func installViaIDevice(release: SelfUpdateRelease, certificate: CertificatePair) async throws {
		guard let version = RyukSignVersion(release.version) else {
			throw SelfUpdateServerClient.Failure.server(400, "bad_version")
		}
		guard let url = release.downloadURL else {
			throw NSError(domain: "SelfUpdate", code: -1,
						  userInfo: [NSLocalizedDescriptionKey: String.localized("This release has no downloadable IPA.")])
		}

		phase = .downloading(0)
		let ipa = try await download(from: url)

		phase = .importing
		let imported = try await withCheckedThrowingContinuation { (c: CheckedContinuation<AppInfoPresentable, Error>) in
			FR.handlePackageFile(ipa) { c.resume(with: $0) }
		}
		try? FileManager.default.removeItem(at: ipa)

		// A self-update must not leave its temp import/signed entries in the Library, whatever the outcome.
		var scratch: [AppInfoPresentable] = [imported]
		defer { scratch.forEach { Storage.shared.deleteApp(for: $0) } }
		guard let app = Storage.shared.getAppDirectory(for: imported) else {
			throw SelfUpdateServerClient.Failure.server(400, "invalid_ipa_url")
		}
		try version.writeMetadata(to: app)
		if let server = serverBaseURL {
			let config = try PropertyListSerialization.data(fromPropertyList: [
				"ConfigVersion": 1, "ServerBaseURL": server.absoluteString
			], format: .xml, options: 0)
			try config.write(to: app.appendingPathComponent("SelfUpdateConfig.plist"), options: .atomic)
		}
		try Task.checkCancellation()

		phase = .signing
		var options = OptionsManager.shared.options
		options.appIdentifier = Bundle.main.bundleIdentifier
		options.appVersion = version.base
		// Self-update metadata must survive user signing presets, including plist overrides/removals.
		var overrides = options.infoPlistOverrideDict
		overrides["CFBundleShortVersionString"] = version.base
		overrides["IPESelfUpdateRevision"] = version.revision
		overrides["IPESelfUpdate"] = true
		if let build = Bundle(url: app)?.object(forInfoDictionaryKey: "CFBundleVersion") as? String {
			overrides["CFBundleVersion"] = build
		}
		options.infoPlistOverrideDict = overrides
		options.infoPlistRemovals = options.infoPlistRemovals?.filter {
			!["CFBundleShortVersionString", "CFBundleVersion", "IPESelfUpdateRevision", "IPESelfUpdate"].contains($0)
		}
		options.escapeScan = false
		options.removeExtensions = false
		let signed = try await withCheckedThrowingContinuation { (c: CheckedContinuation<Signed, Error>) in
			FR.signPackageFile(imported, using: options, icon: nil, certificate: certificate) { result in
				c.resume(with: result)
			}
		}
		scratch.append(signed)
		try Task.checkCancellation()

		phase = .installing
		let viewModel = InstallerStatusViewModel(isIdevice: true)
		let progress = viewModel.objectWillChange
			.receive(on: DispatchQueue.main)
			.sink { [weak self] _ in self?._setInstallProgress(viewModel.overallProgress) }
		defer { progress.cancel() }
		let handler = ArchiveHandler(app: signed, viewModel: viewModel)
		try await handler.move()
		let package = try await handler.archive()

		scratch.forEach { Storage.shared.deleteApp(for: $0) }
		scratch.removeAll()

		if InstallConnection.current == .direct {
			try await InstallConnection.connectDirectly()
		} else if LoopbackVPN.shouldAutoConnect, !(await LoopbackVPN.ensureConnected()) {
			throw NSError(domain: "SelfUpdate", code: -7, userInfo: [NSLocalizedDescriptionKey: LoopbackVPN.notConnectedMessage])
		}

		try await BuiltInTunnel.shared.keepingAwake {
			try await InstallationProxy(viewModel: viewModel).install(at: package, suspend: true)
		}
	}

	// MARK: - Server signing

	@MainActor
	private func requestServerSign(release: SelfUpdateRelease, certificate: CertificatePair) async throws -> SelfUpdateServerClient.PreparedUpdate {
		guard let server = serverBaseURL else {
			throw SelfUpdateServerClient.Failure.server(400, "server_not_configured")
		}
		guard let ipaURL = release.downloadURL, ipaURL.scheme?.lowercased() == "https" else {
			throw SelfUpdateServerClient.Failure.server(400, "invalid_ipa_url")
		}
		guard
			let p12URL = Storage.shared.getFile(.certificate, from: certificate),
			let provisionURL = Storage.shared.getFile(.provision, from: certificate),
			var p12 = try? Data(contentsOf: p12URL),
			var provision = try? Data(contentsOf: provisionURL)
		else { throw SelfUpdateServerClient.Failure.server(400, "missing_p12") }
		defer {
			p12.resetBytes(in: 0..<p12.count)
			provision.resetBytes(in: 0..<provision.count)
		}
		return try await _serverClient.prepare(server: server, token: serverToken, ipaURL: ipaURL,
			version: release.version, bundleID: Bundle.main.bundleIdentifier ?? "",
			p12: p12, provision: provision, password: certificate.password ?? "") { [weak self] status in
			switch status {
			case "queued": self?.phase = .queued
			case "downloading": self?.phase = .serverDownloading
			case "uploading": self?.phase = .uploading
			default: self?.phase = .signing
			}
		}
	}

	private static func serverErrorMessage(status: Int, code: String?) -> String {
		switch code {
		case "invalid_token", "token_revoked", "token_expired": return .localized("Your updater token is invalid or expired. Replace it in Update settings.")
		case "invalid_ipa_url": return .localized("This release has no downloadable IPA.")
		case "interrupted": return .localized("The server restarted during the update. Try again.")
		case "artifact_expired": return .localized("The prepared update has expired. Try again.")
		case "cancelled": return .localized("The server update was cancelled.")
		case "unknown_version", "bad_version", "version_mismatch": return .localized("That version isn't a published release.")
		case "bad_cert": return .localized("Couldn't read your certificate. Check the certificate and its password.")
		case "bad_provision", "missing_provision": return .localized("Couldn't read your provisioning profile.")
		case "missing_p12": return .localized("Selected certificate files are missing.")
		case "bundle_not_allowed": return .localized("This build isn't permitted by the updater server.")
		case "rate_limited": return .localized("The updater is busy. Try again in a moment.")
		default:
			if status == 401 { return .localized("Your updater token is invalid or expired. Replace it in Update settings.") }
			if status == 429 { return .localized("The updater is busy. Try again in a moment.") }
			return .localized("The update couldn't be prepared. Please try again.")
		}
	}

	// MARK: - Download

	private func download(from url: URL) async throws -> URL {
		let session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
		_progressHandler = { [weak self] progress in
			Task { @MainActor in
				if case .downloading = self?.phase { self?.phase = .downloading(progress) }
			}
		}
		// Created first, a session that was already cancelled can't make tasks
		let task = session.downloadTask(with: url)
		return try await withTaskCancellationHandler {
			try await withCheckedThrowingContinuation { continuation in
				_downloadContinuation = continuation
				task.resume()
			}
		} onCancel: {
			task.cancel()
		}
	}
}

extension SelfUpdateManager: URLSessionDownloadDelegate {
	func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
					didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
		guard totalBytesExpectedToWrite > 0 else { return }
		_progressHandler?(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
	}

	func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
		let dest = FileManager.default.temporaryDirectory
			.appendingPathComponent("SelfUpdate-\(downloadTask.taskIdentifier).ipa")
		try? FileManager.default.removeItem(at: dest)
		do {
			try FileManager.default.moveItem(at: location, to: dest)
			_downloadContinuation?.resume(returning: dest)
		} catch {
			_downloadContinuation?.resume(throwing: error)
		}
		_downloadContinuation = nil
		session.invalidateAndCancel()
	}

	func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
		guard let error else { return }
		_downloadContinuation?.resume(throwing: error)
		_downloadContinuation = nil
		session.invalidateAndCancel()
	}
}
