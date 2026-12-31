//
//  GitHubBuild.swift
//  RyukSign
//
//  Created by Ryuk
//

import Foundation

struct GitHubBuild {
	struct File {
		let name: String
		let url: String
		let size: Int64
	}

	let version: String
	let date: Date
	let notes: String
	let files: [File]
	private let _versionPatterns: [String]

	init(version: String, date: Date, notes: String, files: [File], versionPatterns: [String]) {
		self.version = version
		self.date = date
		self.notes = notes
		self.files = files
		_versionPatterns = versionPatterns
	}

	// MARK: Names

	private static let _date = #"(?<!\d)20\d{2}[-_.]?\d{2}[-_.]?\d{2}(?!\d)"#
	private static let _version = #"(?i)(?<![a-z0-9])v?\d+([._]\d+)+([-_.]?(alpha|beta|rc|build|b)?[-_.]?\d+)*"#

	private func _normalizedTitle(of file: File) -> String {
		let name = file.name as NSString
		let stem = ["ipa", "tipa", "zip"].contains(name.pathExtension.lowercased()) ? name.deletingPathExtension : file.name
		let title = (_versionPatterns + [Self._date, Self._version])
			.reduce(stem) { $0.replacingOccurrences(of: $1, with: " ", options: .regularExpression) }
			.replacingOccurrences(of: #"[\s_.]+"#, with: " ", options: .regularExpression)
			.replacingOccurrences(of: #"\s*-[\s-]*"#, with: "-", options: .regularExpression)
			.trimmingCharacters(in: CharacterSet(charactersIn: "- "))
		return title
	}

	fileprivate func _title(of file: File) -> String {
		let title = _normalizedTitle(of: file)
		let name = file.name as NSString
		let stem = ["ipa", "tipa", "zip"].contains(name.pathExtension.lowercased()) ? name.deletingPathExtension : file.name
		return title.isEmpty ? stem : title
	}

	static func identityKey(_ title: String) -> String {
		title.lowercased().replacingOccurrences(of: " ", with: "-")
	}

	func identityKey(for file: File) -> String { Self.identityKey(_normalizedTitle(of: file)) }

	fileprivate static func _version(in file: File) -> String? {
		file.name.range(of: _version, options: .regularExpression).map {
			file.name[$0].trimmingCharacters(in: CharacterSet(charactersIn: "vV"))
		}
	}

	fileprivate static func _key(_ title: String) -> String {
		let platforms: Set = ["ios", "iphone", "iphoneos", "ipad", "ipados", "arm64", "universal", "release", "unsigned", "ipa"]
		let words = title.lowercased().split { !$0.isLetter && !$0.isNumber && $0 != "+" }.map(String.init)
		let key = words.filter { !platforms.contains($0) }.joined(separator: "-")
		return key.isEmpty ? words.joined(separator: "-") : key
	}
}

// MARK: - Apps
extension [GitHubBuild] {
	struct App {
		struct Version {
			let name: String
			let build: GitHubBuild
			let file: GitHubBuild.File
		}

		let key: String
		fileprivate(set) var name: String
		fileprivate(set) var versions: [Version]

		fileprivate var hasGenericName: Bool {
			let generic: Set = ["trollstore", "jailbroken", "jailbreak", "non", "no", "sideload", "sideloaded", "jit", "debug", "app", "build", "rootless", "rootful", "standard"]
			return !key.isEmpty && key.split(separator: "-").allSatisfy { generic.contains(String($0)) }
		}

		/// Older branches can get a fix right after the newest version
		fileprivate mutating func preferHighestVersion() {
			guard let newest = versions.first?.build.date else { return }
			let recent = versions.prefix { newest.timeIntervalSince($0.build.date) < 7 * 86_400 }
			guard let best = recent.indices.max(by: { AppUpdateChecker.isNewerVersion(recent[$1].name, than: recent[$0].name) }) else { return }
			versions.insert(versions.remove(at: best), at: 0)
		}
	}

	/// Expects the newest build first
	func apps(in repo: String) -> [App] {
		let titles = map { build in build.files.map(build._title) }
		let keys = titles.map { $0.map(GitHubBuild._key) }
		let distinct = Set(keys.joined()).count
		let total = keys.joined().count
		// Projects ship the same few files every time, collections different apps under dates or "Latest"
		let isCollection = distinct > 10 && total < distinct * Swift.max(3, count / 5)

		let repoKey = GitHubBuild.identityKey(repo)

		var apps: [App] = []
		var indices: [String: Int] = [:]
		for (build, titles) in zip(self, titles) {
			for (file, title) in zip(build.files, titles) {
				let identity = build.identityKey(for: file)
				let key = identity.isEmpty || identity == repoKey ? "" : identity

				let version = App.Version(name: (isCollection ? GitHubBuild._version(in: file) : nil) ?? build.version, build: build, file: file)
				if let index = indices[key] {
					apps[index].versions.append(version)
				} else {
					indices[key] = apps.count
					apps.append(App(key: key, name: key.isEmpty ? repo : title, versions: [version]))
				}
			}
		}

		for index in apps.indices {
			if !isCollection { apps[index].preferHighestVersion() }
			if apps[index].hasGenericName { apps[index].name = "\(repo) \(apps[index].name)" }
		}
		// "Non-Jailbroken" says nothing when it's the only one, or the usual one
		if !isCollection, !apps.contains(where: \.key.isEmpty), let main = apps.indices.max(by: { apps[$0].versions.count < apps[$1].versions.count }),
		   apps.count == 1 || apps[main].name.hasPrefix(repo + " ") {
			apps[main].name = repo
		}
		return apps
	}
}
