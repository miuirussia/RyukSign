import Foundation
import CoreFoundation

/// A stable release is a numeric Apple version with an optional self-update revision.
struct RyukSignVersion: Comparable, CustomStringConvertible {
	private let numbers: [Int]
	let revision: Int

	var base: String { numbers.map(String.init).joined(separator: ".") }
	var description: String { revision > 0 ? "\(base)-r\(revision)" : base }

	init?(_ value: String) {
		let parts = value.components(separatedBy: "-r")
		guard parts.count <= 2 else { return nil }
		let base = parts[0].components(separatedBy: ".")
		guard base.count == 3 else { return nil }
		let numbers = base.compactMap(Self.decimal)
		guard numbers.count == 3 else { return nil }
		if parts.count == 2 {
			guard let revision = Self.decimal(parts[1]), revision > 0,
				parts[1].first != "0" else { return nil }
			self.revision = revision
		} else {
			revision = 0
		}
		self.numbers = numbers
	}

	init?(info: [String: Any]) {
		guard let raw = info["CFBundleShortVersionString"] as? String,
			let version = Self(raw), version.revision == 0 else { return nil }
		let revision: Int
		if let value = info["IPESelfUpdateRevision"] {
			let raw: String
			if let string = value as? String { raw = string }
			else if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
				raw = number.stringValue
			} else { return nil }
			guard let parsed = Self.decimal(raw), String(parsed) == raw else { return nil }
			revision = parsed
		} else {
			revision = 0
		}
		numbers = version.numbers
		self.revision = revision
	}

	static func < (lhs: Self, rhs: Self) -> Bool {
		if lhs.numbers != rhs.numbers { return lhs.numbers.lexicographicallyPrecedes(rhs.numbers) }
		return lhs.revision < rhs.revision
	}

	private static func decimal(_ value: String) -> Int? {
		guard !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
		return Int(value)
	}

	/// Apply the selected release to the main app and every bundled extension before signing.
	func writeMetadata(to app: URL) throws {
		guard let files = FileManager.default.enumerator(at: app, includingPropertiesForKeys: nil) else {
			throw CocoaError(.fileReadUnknown)
		}
		var plists = [app.appendingPathComponent("Info.plist")]
		for case let url as URL in files where url.lastPathComponent == "Info.plist"
			&& url.deletingLastPathComponent().pathExtension == "appex" {
			plists.append(url)
		}
		for url in plists {
			guard var info = try PropertyListSerialization.propertyList(from: Data(contentsOf: url),
				options: [], format: nil) as? [String: Any] else { throw CocoaError(.propertyListReadCorrupt) }
			info["CFBundleShortVersionString"] = base
			info["IPESelfUpdateRevision"] = revision
			info.removeValue(forKey: "RyukSignRevision")
			info.removeValue(forKey: "RyukSignSelfUpdate")
			if url == app.appendingPathComponent("Info.plist") {
				info["IPESelfUpdate"] = true
			}
			try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
				.write(to: url, options: .atomic)
		}
	}
}

extension Bundle {
	var ryukSignVersion: String {
		RyukSignVersion(info: infoDictionary ?? [:])?.description
			?? (object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0")
	}
}
