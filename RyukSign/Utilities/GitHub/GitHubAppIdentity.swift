import Foundation

/// Retains IDs already used by cached catalogs and imported apps without rewriting either.
enum GitHubAppIdentity {
	private static let lock = NSLock()
	struct Retained {
		let id: String
		let url: URL
		let version: String
		var name: String? = nil
	}

	static func identifiers(
		for apps: [Array<GitHubBuild>.App],
		namespace: String,
		retained: [Retained],
		defaults: UserDefaults = .standard
	) -> [String: String] {
		lock.lock()
		defer { lock.unlock() }
		let preference = "RyukSign.gitHubAppIdentities"
		var stored = defaults.dictionary(forKey: preference) as? [String: String] ?? [:]
		let prefix = namespace + "/"
		var assigned = Set(stored.values)
		let repoKey = GitHubBuild.identityKey(String(namespace.split(separator: "/").last ?? ""))
		var byURL: [String: String] = [:]
		for app in apps {
			for version in app.versions {
				byURL[version.file.url] = version.build.identityKey(for: version.file)
			}
		}
		func belongs(_ id: String) -> Bool {
			(id == namespace || id.hasPrefix(prefix))
				&& (namespace.hasSuffix("/actions") || !(id == prefix + "actions" || id.hasPrefix(prefix + "actions/")))
		}
		for entry in retained.sorted(by: { ($0.id, $0.url.absoluteString) < ($1.id, $1.url.absoluteString) }) where belongs(entry.id) {
			let fileName = ["ipa", "tipa", "zip"].contains(entry.url.pathExtension.lowercased()) ? entry.url.lastPathComponent : entry.name
			guard let fileName else { continue }
			let file = GitHubBuild.File(name: fileName, url: entry.url.absoluteString, size: 0)
			let build = GitHubBuild(version: entry.version, date: .distantPast, notes: "", files: [file], versionPatterns: entry.version.isEmpty ? [] : [NSRegularExpression.escapedPattern(for: entry.version)])
			var identity = byURL[entry.url.absoluteString] ?? build.identityKey(for: file)
			if entry.id == namespace, byURL[entry.url.absoluteString] == nil,
			   identity.isEmpty || identity == repoKey,
			   let root = apps.first(where: { $0.key.isEmpty }) {
				identity = root.versions[0].build.identityKey(for: root.versions[0].file)
			}
			let key = prefix + identity
			if stored[key] == nil, assigned.insert(entry.id).inserted { stored[key] = entry.id }
		}
		var result: [String: String] = [:]
		let rootOwner = stored.first { $0.value == namespace }?.key
		let ownerIsVariant = apps.contains { other in
			!other.key.isEmpty && prefix + other.versions[0].build.identityKey(for: other.versions[0].file) == rootOwner
		}
		for app in apps {
			let key = prefix + app.versions[0].build.identityKey(for: app.versions[0].file)
			// Reuse an existing root assignment without rewriting stored identity keys.
			if app.key.isEmpty, rootOwner != nil, !ownerIsVariant {
				result[app.key] = namespace
				continue
			}
			if stored[key] == nil {
				let proposed = app.key.isEmpty ? namespace : prefix + app.key
				var available = proposed
				while assigned.contains(available) { available = available == proposed ? key + "~" : available + "~" }
				stored[key] = available
				assigned.insert(available)
			}
			result[app.key] = stored[key]
		}
		defaults.set(stored, forKey: preference)
		return result
	}
}
