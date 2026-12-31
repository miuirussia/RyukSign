import Foundation

@main
struct SourceUserAgentTests {
	static func main() {
		assert(UserAgentSettings.Preset.allCases.contains(.feather))
		let feather = UserAgentSettings.Preset.feather.value
		assert(feather.hasPrefix("Feather/") && UserAgentSettings.validated(feather) == feather)

		let suite = "SourceUserAgentTests.\(UUID().uuidString)"
		let defaults = UserDefaults(suiteName: suite)!
		defer { defaults.removePersistentDomain(forName: suite) }
		let first = URL(string: "https://example.com/repo/first")!
		let second = URL(string: "https://example.com/repo/second")!

		assert(SourceUserAgent.value(for: first, defaults: defaults) == nil)
		SourceUserAgent.set("Feather/1.0", for: first, defaults: defaults)
		SourceUserAgent.set("AltStore/2.0", for: second, defaults: defaults)
		assert(SourceUserAgent.value(for: first, defaults: defaults) == "Feather/1.0")
		assert(SourceUserAgent.value(for: second, defaults: defaults) == "AltStore/2.0")
		assert(SourceUserAgent.value(for: first, selection: .init(), defaults: defaults) == nil)
		assert(SourceUserAgent.value(for: first, selection: .init(value: "AltStore/2.0"), defaults: defaults) == "AltStore/2.0")
		assert(SourceUserAgent.value(for: first, defaults: defaults) == "Feather/1.0")
		let changed = first.appending(queryItems: [URLQueryItem(name: "nightlies", value: "1")])
		SourceUserAgent.copyOverride(from: first, to: changed, defaults: defaults)
		assert(SourceUserAgent.value(for: changed, defaults: defaults) == "Feather/1.0")
		assert(SourceUserAgent.value(for: first, defaults: defaults) == "Feather/1.0")
		SourceUserAgent.copyOverride(from: changed, to: first, defaults: defaults)
		assert(SourceUserAgent.value(for: first, defaults: defaults) == "Feather/1.0")
		SourceUserAgent.copyOverride(from: URL(string: "https://example.com/unconfigured")!, to: changed, defaults: defaults)
		assert(SourceUserAgent.storedValue(for: changed, defaults: defaults) == nil)
		let reopened = UserDefaults(suiteName: suite)!
		assert(SourceUserAgent.value(for: first, defaults: reopened) == "Feather/1.0")

		SourceUserAgent.set("Injected\r\nX-Test: value", for: first, defaults: defaults)
		assert(SourceUserAgent.value(for: first, defaults: defaults) == "Feather/1.0")
		assert(!SourceUserAgent.isValid(""))
		assert(!SourceUserAgent.isValid("Bad\0Value"))
		assert(!SourceUserAgent.isValid("Браузер"))

		SourceUserAgent.set(nil, for: first, defaults: defaults)
		assert(SourceUserAgent.value(for: first, defaults: defaults) == nil)
		assert(SourceUserAgent.value(for: second, defaults: defaults) == "AltStore/2.0")

		defaults.set("  Feather/2.9 FixtureNetwork  ", forKey: SourceUserAgent.customKey)
		assert(SourceUserAgent.defaultValue(defaults: defaults) == "Feather/2.9 FixtureNetwork")
		assert(SourceUserAgent.value(for: first, defaults: defaults) == "Feather/2.9 FixtureNetwork")
		assert(SourceUserAgent.storedValue(for: first, defaults: defaults) == nil)
		assert(SourceUserAgent.value(for: second, defaults: defaults) == "AltStore/2.0")
		assert(SourceUserAgent.value(for: second, selection: .init(), defaults: defaults) == "Feather/2.9 FixtureNetwork")
		defaults.set("Injected\r\nX-Test: value", forKey: SourceUserAgent.customKey)
		assert(SourceUserAgent.defaultValue(defaults: defaults) == nil)
		defaults.removeObject(forKey: SourceUserAgent.customKey)

		var selection = SourceUserAgent.Selection(value: "MyClient/2.1")
		assert(selection.preset == .custom && selection.isValid)
		selection.customValue = "  MyClient/2.2  "
		assert(selection.value == "MyClient/2.2")
		selection.customValue = " \n "
		assert(!selection.isValid)
		selection.preset = .automatic
		assert(selection.isValid && selection.value == nil)
		selection.preset = .feather
		assert(selection.value == "Feather/1.0")
		selection.preset = .altStore
		assert(selection.value == "AltStore/2.0")

		let defaultKey = SourceUserAgent.resumeDataKey(for: "app", userAgent: nil)
		let featherKey = SourceUserAgent.resumeDataKey(for: "app", userAgent: "Feather/1.0")
		let altStoreKey = SourceUserAgent.resumeDataKey(for: "app", userAgent: "AltStore/2.0")
		assert(defaultKey == "app")
		assert(Set([defaultKey, featherKey, altStoreKey]).count == 3)
		assert(featherKey == SourceUserAgent.resumeDataKey(for: "app", userAgent: "Feather/1.0"))
		assert(!featherKey.contains("/") && !featherKey.contains("\n"))
		let appURL = URL(string: "https://example.com/app.ipa")!
		let oldURL = URL(string: "https://example.com/old.ipa")!
		let requestKeys = [
			SourceUserAgent.resumeDataKey(for: "app", userAgent: nil, url: appURL, sourceURL: first),
			SourceUserAgent.resumeDataKey(for: "app", userAgent: "Feather/1.0", url: appURL, sourceURL: first),
			SourceUserAgent.resumeDataKey(for: "app", userAgent: "Feather/1.0", url: oldURL, sourceURL: first),
			SourceUserAgent.resumeDataKey(for: "app", userAgent: "Feather/1.0", url: appURL, sourceURL: second)
		]
		assert(Set(requestKeys).count == requestKeys.count)
		print("Source User-Agent checks passed")
	}
}
