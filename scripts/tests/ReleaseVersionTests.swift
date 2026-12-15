import Foundation

@main
struct ReleaseVersionTests {
	static func main() throws {
		let ordered = ["4.3.2", "4.3.2-r1", "4.3.2-r2", "4.3.2-r10", "4.3.3", "4.9.0", "4.10.0"]
		let versions = ordered.map { RyukSignVersion($0)! }
		precondition(versions.reversed().sorted().map(\.description) == ordered)
		for (index, version) in versions.enumerated() {
			precondition(version.description == ordered[index])
			precondition(RyukSignVersion(version.description) == version)
		}
		precondition(RyukSignVersion("4.3.2-r10")?.base == "4.3.2")
		precondition(RyukSignVersion("4.3.2-r10")?.revision == 10)
		for invalid in ["4.3", "4.3.2.1", "v4.3.2", "4.3.2-beta", "4.3.2-r0", "4.3.2-r01",
			"4.3.2-r-1", "4.3.2-r", "4.3.2-r1-r2", "4.3.2-r1\n", " 4.3.2", "４.3.2"] {
			precondition(RyukSignVersion(invalid) == nil, invalid)
		}

		let baseInfo: [String: Any] = ["CFBundleShortVersionString": "4.3.2"]
		precondition(RyukSignVersion(info: baseInfo)?.description == "4.3.2")
		for revision in [1, "1", 10, "10", 0, "0"] as [Any] {
			var info = baseInfo
			info["IPESelfUpdateRevision"] = revision
			let version = RyukSignVersion(info: info)!
			precondition(version.base == "4.3.2")
			precondition(version.description == (version.revision == 0 ? "4.3.2" : "4.3.2-r\(version.revision)"))
		}
		for revision in [-1, "-1", "r1", "1.5", 1.5, true, "", "01", "00", "9223372036854775808"] as [Any] {
			var info = baseInfo
			info["IPESelfUpdateRevision"] = revision
			precondition(RyukSignVersion(info: info) == nil, "Invalid revision: \(revision)")
		}
		var resetInfo: [String: Any] = ["CFBundleShortVersionString": "4.3.3",
			"IPESelfUpdateRevision": 0, "RyukSignRevision": 10]
		precondition(RyukSignVersion(info: resetInfo)!.description == "4.3.3")
		precondition(RyukSignVersion(info: resetInfo)! > RyukSignVersion("4.3.2-r10")!)
		resetInfo["IPESelfUpdateRevision"] = "invalid"
		precondition(RyukSignVersion(info: resetInfo) == nil)

		let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
		defer { try? FileManager.default.removeItem(at: root) }
		let app = root.appendingPathComponent("RyukSign.app")
		let widget = app.appendingPathComponent("PlugIns/Widget.appex")
		let nested = widget.appendingPathComponent("PlugIns/Nested.appex")
		let framework = app.appendingPathComponent("Frameworks/Library.framework")
		func write(_ info: [String: Any], at bundle: URL) throws {
			try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
			try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
				.write(to: bundle.appendingPathComponent("Info.plist"))
		}
		func read(_ bundle: URL) throws -> [String: Any] {
			try PropertyListSerialization.propertyList(from: Data(contentsOf: bundle.appendingPathComponent("Info.plist")),
				options: [], format: nil) as! [String: Any]
		}
		let original: [String: Any] = ["CFBundleShortVersionString": "4.3.1", "CFBundleVersion": "123",
			"CFBundleIdentifier": "test.ryuksign", "RyukSignRevision": 20]
		for bundle in [app, widget, nested, framework] { try write(original, at: bundle) }
		for selected in ["4.3.2-r1", "4.3.2-r10", "4.3.3", "4.3.3-r1", "4.3.2"] {
			let version = RyukSignVersion(selected)!
			try version.writeMetadata(to: app)
			for bundle in [app, widget, nested] {
				let info = try read(bundle)
				precondition(RyukSignVersion(info: info) == version)
				precondition(info["CFBundleShortVersionString"] as? String == version.base)
				precondition(info["IPESelfUpdateRevision"] as? Int == version.revision)
				precondition(info["RyukSignRevision"] == nil)
				precondition(info["RyukSignSelfUpdate"] == nil)
				precondition(info["CFBundleVersion"] as? String == "123")
				precondition(info["CFBundleIdentifier"] as? String == "test.ryuksign")
			}
			let appInfo = try read(app)
			precondition(appInfo["IPESelfUpdate"] as? Bool == true)
			let frameworkInfo = try read(framework)
			precondition(frameworkInfo["RyukSignRevision"] as? Int == 20)
		}
		let displayApp = root.appendingPathComponent("Display.app")
		var displayInfo = original
		displayInfo["CFBundleShortVersionString"] = "4.3.2"
		displayInfo["IPESelfUpdateRevision"] = "2"
		try write(displayInfo, at: displayApp)
		precondition(Bundle(url: displayApp)?.ryukSignVersion == "4.3.2-r2")
		print("Release version parsing, ordering, Bundle display and app/extension metadata checks passed")
	}
}
