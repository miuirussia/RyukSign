from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


def run_swift(source, *files, typecheck=False):
    with tempfile.TemporaryDirectory() as work:
        probe = Path(work) / 'Probe.swift'
        probe.write_text(source)
        command = ['swiftc', '-parse-as-library', '-module-cache-path', work + '/modules']
        command += ['-typecheck'] if typecheck else ['-o', work + '/probe']
        result = subprocess.run(command + [str(ROOT / f) for f in files] + [str(probe)], capture_output=True, text=True)
        if result.returncode or typecheck:
            return result
        return subprocess.run([work + '/probe'], capture_output=True, text=True)


class UpstreamRegressions(unittest.TestCase):
    def test_deb_framework_target_bookkeeping(self):
        source = (ROOT / 'RyukSign/Utilities/Handlers/TweakHandler.swift').read_text()
        pipeline = source[source.index('\tprivate func _runJob('):source.index('\n\t// MARK: - Inject (main binary)')]
        framework = source[source.index('\tprivate func _handleDylib(framework:'):source.index('\n\t// MARK: - deb extraction')]
        probe = r'''import Foundation
struct Options { enum InjectPath { case executable_path }; enum InjectFolder { case frameworks } }
enum Zsign {
 static var injected: [String] = []
 static func changeDylibPath(appExecutable: String, for old: String, with new: String) -> Bool { true }
 static func injectDyLib(appExecutable: String, with path: String) -> Bool { injected.append(path); return true }
}
struct Logger { static let misc = Self(); func warning(_ text: String) {} }
extension FileManager { func moveFileIfNeeded(from: URL, to: URL) throws { try copyItem(at: from, to: to) } }
final class Probe {
 let _app: URL; let contents: [URL]; let _fileManager = FileManager.default
 enum _Replace { case keep }
 var dylibRouting: [Bool] = []
 init(_ app: URL, contents: [URL]) { _app = app; self.contents = contents }
 func _place(_ from: URL, at destination: URL) throws {
  try _fileManager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
  try _fileManager.copyItem(at: from, to: destination)
 }
 func _handleDeb(at url: URL, baseTmpDir: URL) async throws -> [URL] { contents }
 func _collectFromDirectories(_ urls: [URL]) async throws -> [URL] { urls }
 func _handleDylib(at url: URL, path: Options.InjectPath, folder: Options.InjectFolder, replace: _Replace, intoMainApp: Bool) async throws -> String? {
  dylibRouting.append(intoMainApp); return url.lastPathComponent
 }
 func run(_ urls: [URL], main: Bool) async throws -> [String] {
  try await _runJob(urls: urls, baseTmpDir: _app, path: .executable_path, folder: .frameworks, replace: .keep, intoMainApp: main)
 }
''' + pipeline + framework + r'''
}
@main struct Tests {
 static func main() async throws {
  let fm = FileManager.default, root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try fm.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? fm.removeItem(at: root) }
  func fixture(_ path: URL) throws {
   try fm.createDirectory(at: path, withIntermediateDirectories: true)
   let data = try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "fixture.test", "CFBundleExecutable": "Executable", "CFBundlePackageType": path.pathExtension == "app" ? "APPL" : "FMWK"], format: .xml, options: 0)
   try data.write(to: path.appendingPathComponent("Info.plist"))
   try Data([0]).write(to: path.appendingPathComponent("Executable"))
   assert(Bundle(url: path)?.executableURL != nil)
  }
  let framework = root.appendingPathComponent("Payload.framework"), resources = root.appendingPathComponent("Resources.bundle")
  try fixture(framework); try fixture(resources)
  let dylib = root.appendingPathComponent("Fixture.dylib")
  for main in [false, true] {
   for deb in [true, false] {
    let app = root.appendingPathComponent("Main-\(main)-\(deb).app"); try fixture(app)
    let probe = Probe(app, contents: [framework, dylib, resources])
    Zsign.injected = []
    let names = try await probe.run(deb ? [root.appendingPathComponent("Fixture.deb")] : [framework, dylib, resources], main: main)
    assert(names == ["Payload.framework/Executable", "Fixture.dylib"], "framework load name missing from target routing")
    assert(probe.dylibRouting == [main], "dylib main-app routing changed")
    assert(Zsign.injected == (main ? ["@executable_path/Frameworks/Payload.framework/Executable"] : []))
    assert(fm.fileExists(atPath: app.appendingPathComponent("Resources.bundle").path))
   }
  }
 }
}
'''
        result = run_swift(probe)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_extension_profile_keeps_authorized_keychain_groups(self):
        source = (ROOT / 'RyukSign/Utilities/Handlers/SigningHandler.swift').read_text()
        method = source[source.index('\tprivate func _extensionProfiles('):source.index('\n\tprivate func _mergeEntitlements')]
        profile = (ROOT / 'RyukSign/Utilities/ProvisioningProfile.swift').read_text().split('// MARK: - Class extension: Profiles')[0]
        probe = profile + r'''
struct Value { let value: Any }
struct Certificate { let UUID: String; let ExpirationDate = Date.distantFuture; let Entitlements: [String: Value]? }
struct CertificateReader { static var values: [URL: Certificate] = [:]; let decoded: Certificate?; init(_ url: URL) { decoded = Self.values[url] } }
struct Options { var removeAppGroups = false; var keychainIsolation = false; var mergeEntitlements = false }
enum AppExtensionEnumerator { static func appexBundles(in app: URL) -> [URL] { [app.appendingPathComponent("PlugIns/Share.appex")] } }
struct SigningLog { static let shared = Self(); func info(_ message: String) {} }
extension String { static func localized(_ text: String, arguments: String...) -> String { text } }
final class Probe {
 let _profile: ProvisioningProfile?; let _profiles: [ProvisioningProfile]; let _uniqueWorkDir: URL
 var _options = Options(); var requested: [String]? = []; var prefix = "TEAM"
 init(main: ProvisioningProfile, extra: ProvisioningProfile, work: URL) { _profile = main; _profiles = [main, extra]; _uniqueWorkDir = work }
 func _baseEntitlements() -> NSMutableDictionary? { requested.map { NSMutableDictionary(dictionary: ["keychain-access-groups": $0]) } }
 func run(_ app: URL) throws -> [String]? {
  let paths = try _extensionProfiles(in: app)
  let data = try Data(contentsOf: URL(fileURLWithPath: paths["PlugIns/Share.appex"]!.entitlements))
  let result = try PropertyListSerialization.propertyList(from: data, format: nil) as! [String: Any]
  assert(result["application-identifier"] as? String == "\(prefix).com.example.main.share")
  return result["keychain-access-groups"] as? [String]
 }
''' + method + r'''
}
@main struct Tests {
 static func main() throws {
  let fm = FileManager.default, root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  let app = root.appendingPathComponent("Main.app"), extensionURL = app.appendingPathComponent("PlugIns/Share.appex")
  try fm.createDirectory(at: extensionURL, withIntermediateDirectories: true)
  defer { try? fm.removeItem(at: root) }
  try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier":"com.example.main.share"], format: .xml, options: 0).write(to: extensionURL.appendingPathComponent("Info.plist"))
  func profile(_ id: String, appID: String, groups: [String]?, prefix: String = "TEAM") -> ProvisioningProfile {
   let url = root.appendingPathComponent(id + ".mobileprovision")
   var values: [String: Any] = ["application-identifier": prefix + "." + appID]
   values["keychain-access-groups"] = groups
   CertificateReader.values[url] = Certificate(UUID: id, Entitlements: values.mapValues(Value.init))
   return ProvisioningProfile(url)!
  }
  let main = profile("main", appID: "com.example.main", groups: ["TEAM.com.example.main"])
  let child = profile("child", appID: "com.example.main.share", groups: ["CHILDSEED.*", "CHILDSEED.fixed"], prefix: "CHILDSEED")
  let fallbackProbe = Probe(main: main, extra: child, work: root)
  fallbackProbe.prefix = "CHILDSEED"
  fallbackProbe.requested = ["TEAM.com.example.main"]
  fallbackProbe._options.keychainIsolation = true
  let fallback = try fallbackProbe.run(app)
  assert(fallback == ["CHILDSEED.com.example.main.share", "CHILDSEED.fixed"], "wildcard fallback must claim concrete extension-authorized groups")
  assert(fallback?.allSatisfy { !$0.contains("*") } == true)
  assert(child.entitlements["keychain-access-groups"] as? [String] == ["CHILDSEED.*", "CHILDSEED.fixed"], "constructing claims changed the profile allowlist")
  let own = "TEAM.com.example.main.share", shared = "TEAM.shared"
  let cases: [([String]?, [String]?, [String]?)] = [
   ([own], ["TEAM.com.example.main"], [own]),
   ([own, shared], [shared], [shared]),
   ([own, shared], ["OTHER.group", shared], [shared]),
   (["TEAM.*"], ["TEAM.com.example.main", shared], ["TEAM.com.example.main", shared]),
   (["TEAM.shared.*"], ["TEAM.shared.child", "TEAM.sharedness"], ["TEAM.shared.child"]),
   (["TEAM.*"], [], [own]), (["TEAM.*"], nil, [own]),
   ([own], [], [own]), ([own], nil, [own]), ([], [shared], []), (nil, [shared], nil),
   (["TEAM.*.invalid"], ["TEAM.any.invalid"], ["TEAM.*.invalid"])
  ]
  for (allowed, requested, expected) in cases {
   let extra = profile("extra", appID: "com.example.main.share", groups: allowed)
   let probe = Probe(main: main, extra: extra, work: root); probe.requested = requested
   for mode in 0...2 {
    probe._options.keychainIsolation = mode == 1; probe._options.mergeEntitlements = mode == 2
    let fallback: [String]?
    switch allowed {
    case ["TEAM.*"]: fallback = ["TEAM.com.example.main.share"]
    case ["TEAM.shared.*"]: fallback = ["TEAM.shared.com.example.main.share"]
    default: fallback = allowed
    }
    assert(try probe.run(app) == (mode == 0 ? fallback : expected), "extension keychain groups exceed or discard profile permissions")
   }
  }
 }
}
'''
        # `assert` takes a nonthrowing autoclosure.
        probe = probe.replace('assert(try probe.run(app) ==', 'let actual = try probe.run(app); assert(actual ==')
        result = run_swift(probe)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_version_history_uses_original_source_request_context(self):
        source = (ROOT / 'RyukSign/Utilities/GitHub/GitHubSource.swift').read_text()
        github = source.split('// MARK: - Responses')[0].replace('import AltSourceKit', '').replace('import NimbleJSON', '')
        versions = source[source.index('\tfunc versions(of app:'):source.index('\n\t// MARK: Pages')]
        view = (ROOT / 'RyukSign/Views/Sources/Apps/Detail/VersionHistoryView.swift').read_text()
        load = view[view.index('\tprivate func _loadOlder()'):view.rindex('\n}')]
        probe = github + r'''
struct ASRepository {
 let website: URL?; let id: String?
 struct App { let id: String?; let sourceURL: URL?; struct Version: Decodable {} }
}
struct SourceUserAgent {
 static var values: [URL: String] = [:]
 static func headers(for url: URL) -> [String: String] { ["User-Agent": values[url] ?? "Default/1"] }
}
struct Capture { static var headers: [[String: String]] = []; static var prereleases: [Bool] = [] }
extension GitHubSource {
 struct Page { let builds: [Int] = []; let hasMore = false }
 func _access(_ headers: [String: String]) async throws -> Int { Capture.headers.append(headers); return 0 }
 func _releases(_ access: Int, page: Int, _ headers: [String: String]) async throws -> Page { Capture.headers.append(headers); Capture.prereleases.append(prereleases); return Page() }
 func _nightlies(_ access: Int, page: Int, _ headers: [String: String]) async throws -> Page { Capture.headers.append(headers); return Page() }
 func _apps(from builds: [Int], id: String) -> [[String: Any]] { [] }
''' + versions + r'''
}
struct Toast { static var errors: [String] = []; static func error(_ message: String) { errors.append(message) } }
final class ViewProbe {
 let source: ASRepository; let app: ASRepository.App
 var _isLoading = false, _isWaiting = false, _hasMore = true, _page = 2
 var _older: [ASRepository.App.Version] = []
 init(_ original: URL?, nightly: Bool) {
  source = ASRepository(website: URL(string: "https://github.com/fixture/Example?prereleases=1&nightlies=1"), id: "github.com/fixture/example")
  app = ASRepository.App(id: "github.com/fixture/example" + (nightly ? "/actions/app" : ""), sourceURL: original)
 }
 func run() async { await _loadOlder() }
''' + load + r'''
}
@main struct Tests {
 static func main() async {
  for original in ["https://github.com/fixture/Example", "https://www.github.com/Fixture/Example/releases/?nightlies=1&custom=kept"] {
   let url = URL(string: original)!
   SourceUserAgent.values = [url: "Fixture/1"]
   for nightly in [false, true] {
    Capture.headers = []; Capture.prereleases = []
    let probe = ViewProbe(url, nightly: nightly); await probe.run()
    assert(!Capture.headers.isEmpty && Capture.headers.allSatisfy { $0["User-Agent"] == "Fixture/1" }, "history discarded original source spelling/options and User-Agent")
    assert(probe.app.sourceURL == url && probe._page == 3 && !probe._isLoading && !probe._hasMore)
    if !nightly { assert(Capture.prereleases == [true], "request context changed catalog options") }
   }
  }
  Capture.headers = []
  await ViewProbe(nil, nightly: false).run()
  assert(Capture.headers.allSatisfy { $0["User-Agent"] == "Default/1" })
  assert(Toast.errors.isEmpty)
 }
}
'''
        result = run_swift(probe)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_self_update_check_compiles_and_selects_highest_semver(self):
        source = (ROOT / 'RyukSign/Backend/Observable/SelfUpdateManager.swift').read_text()
        keys = source[source.index('\tprivate enum Keys {'):source.index('\n\tprivate var _downloadContinuation')]
        check = source[source.index('\t@MainActor\n\tfunc check() async {'):source.index('\n\t}', source.index('\tfunc check() async {')) + 3]
        comparison = source[source.index('\tstatic func compare('):source.index('\n\t}', source.index('\tstatic func compare(')) + 3]
        probe = '''import Foundation
struct Release { let version: String; let isSemver: Bool; let isPrerelease: Bool }
struct Logger { static let misc = Logger(); func error(_ message: String) {} }
@MainActor final class CompileProbe {
var isChecking = false
var latestSemver: Release?
var latest: Release?
var recomputed = false
func recomputeAvailable() { recomputed = true }
func fetchReleases(page: Int) async throws -> [Release] {
 [Release(version: "1.0", isSemver: true, isPrerelease: false),
  Release(version: "9.0", isSemver: true, isPrerelease: true),
  Release(version: "3.0", isSemver: true, isPrerelease: false)]
}
''' + comparison + '\n' + keys + '\n' + check + '''
}
@main struct Tests {
 @MainActor static func main() async {
  let probe = CompileProbe(); await probe.check()
  assert(probe.latest?.version == "3.0" && probe.recomputed && !probe.isChecking)
 }
}
'''
        result = run_swift(probe, 'RyukSign/Utilities/RyukSignVersion.swift')
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_source_option_setter_preserves_override(self):
        source = (ROOT / 'RyukSign/Views/Sources/SourcesCellView.swift').read_text()
        setter = source[source.index('set: { isOn in', source.index('private func _toggle')):]
        setter = setter.split('\n\t\t\t}\n\t\t))', 1)[0].split('set: { isOn in\n', 1)[1]
        github = (ROOT / 'RyukSign/Utilities/GitHub/GitHubSource.swift').read_text().split('// MARK: - Responses')[0]
        github = github.replace('import AltSourceKit', '').replace('import NimbleJSON', '')
        probe = github + r'''
struct ASRepository { let website: URL?; let id: String? }
final class Source { var sourceURL: URL?; init(_ url: URL) { sourceURL = url } }
struct GitHubTokens { static let shared = Self(); let all = [1] }
struct Storage { static let shared = Self(); func saveContext() {} }
struct SourcesViewModel { func reload(_ sources: [Source]) async {} }
@MainActor final class Probe {
 let source: Source
 let _viewModel = SourcesViewModel()
 var _isAddingToken = false
 init(_ url: URL) { source = Source(url) }
 func change(_ option: WritableKeyPath<GitHubSource, Bool>, _ isOn: Bool) {
 let gitHub = GitHubSource(source.sourceURL!)!
 do {
''' + setter + r'''
 }
 }
}
@main struct Tests {
 @MainActor static func main() {
  let defaults = UserDefaults.standard
  let previous = defaults.object(forKey: SourceUserAgent.settingsKey)
  defer { defaults.set(previous, forKey: SourceUserAgent.settingsKey) }
  let url = URL(string: "https://github.com/fixture/option-test")!
  SourceUserAgent.set("Fixture/1", for: url)
  let probe = Probe(url)
  for option in [\GitHubSource.nightlies, \GitHubSource.prereleases] {
   probe.change(option, true)
   assert(SourceUserAgent.headers(for: probe.source.sourceURL!)["User-Agent"] == "Fixture/1", "option changed the User-Agent")
   probe.change(option, false)
   assert(SourceUserAgent.value(for: probe.source.sourceURL!) == "Fixture/1")
  }
  assert(SourceUserAgent.value(for: url) == "Fixture/1")
 }
}
'''
        result = run_swift(probe, 'RyukSign/Backend/Observable/SourceUserAgent.swift')
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_catalog_retains_stored_origin_and_cached_identifiers(self):
        source = (ROOT / 'RyukSign/Utilities/GitHub/GitHubSource.swift').read_text()
        github = source.split('// MARK: - Responses')[0].replace('import AltSourceKit', '').replace('import NimbleJSON', '')
        apps = source[source.index('\tprivate func _apps('):source.index('\n\tprivate func _get<')]
        checker = (ROOT / 'RyukSign/Backend/Observable/AppUpdateChecker.swift').read_text()
        comparison = checker[checker.index('\tnonisolated static func isNewerVersion'):checker.rindex('\n}')]
        probe = github + '\nenum AppUpdateChecker {\n' + comparison + '\n}\n' + r'''
struct ASRepository: Decodable {
 let website: URL?; let id: String?; let apps: [App]
 struct App: Decodable { let id: String?; let name: String?; let versions: [Version]? }
 struct Version: Decodable { let version: String; let downloadURL: URL? }
}
struct Origin { let appID: String?; let downloadURL: URL?; let version: String?; let name: String? }
final class AppOrigins { static let shared = AppOrigins(); var all: [String: Origin] = [:] }
enum SourceCache {
 static var cached: Data?
 static func data(for url: URL, userAgent: String?) -> (data: Data, date: Date)? { cached.map { ($0, Date()) } }
}
enum SourceUserAgent { static func value(for url: URL) -> String? { nil } }
extension GitHubSource {
''' + apps + r'''
 func catalogRows(_ builds: [GitHubBuild]) -> [[String: Any]] { _apps(from: builds, id: id) }
}
@main struct Tests {
 static func main() throws {
  let defaults = UserDefaults.standard, preference = "RyukSign.gitHubAppIdentities"
  let previous = defaults.object(forKey: preference)
  defaults.removeObject(forKey: preference)
  defer { defaults.set(previous, forKey: preference) }
  let source = GitHubSource(URL(string: "https://github.com/fixture/ExampleProject")!)!
  let namespace = source.id
  let file = GitHubBuild.File(name: "Example_1.0.ipa", url: "https://example.com/Example_1.0.ipa", size: 1)
  let old = GitHubBuild(version: "1.0", date: Date(), notes: "", files: [file], versionPatterns: [])
  AppOrigins.shared.all["imported"] = Origin(appID: namespace, downloadURL: URL(string: file.url), version: "1.0", name: "ExampleProject")
  let rows = source.catalogRows([old])
  assert(rows[0]["bundleIdentifier"] as? String == namespace)
  AppOrigins.shared.all = [:]
  let debug = GitHubBuild.File(name: "Example_Debug_2.0.ipa", url: "https://example.com/debug", size: 1)
  let new = GitHubBuild(version: "2.0", date: Date(), notes: "", files: [file, debug], versionPatterns: [])
  let refreshed = source.catalogRows([new])
  assert(refreshed.count == 2 && refreshed[0]["bundleIdentifier"] as? String == namespace)
  assert(refreshed[1]["bundleIdentifier"] as? String != namespace)
  defaults.removeObject(forKey: preference)
  SourceCache.cached = try JSONSerialization.data(withJSONObject: ["apps": [["id": namespace, "name": "ExampleProject", "versions": [["version": "1.0", "downloadURL": file.url]]]]])
  assert(source.catalogRows([new])[0]["bundleIdentifier"] as? String == namespace)
 }
}
'''
        result = run_swift(probe, 'RyukSign/Utilities/GitHub/GitHubBuild.swift', 'RyukSign/Utilities/GitHub/GitHubAppIdentity.swift')
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_github_ids_are_independent_of_pages_and_variants(self):
        checker = (ROOT / 'RyukSign/Backend/Observable/AppUpdateChecker.swift').read_text()
        comparison = checker[checker.index('\tnonisolated static func isNewerVersion'):checker.rindex('\n}')]
        probe = 'import Foundation\nenum AppUpdateChecker {\n' + comparison + '\n}\n' + '''
@main struct Tests {
 static func build(_ names: [String], version: String = "1.0") -> GitHubBuild {
  GitHubBuild(version: version, date: Date(), notes: "", files: names.map {
   GitHubBuild.File(name: $0 + "_" + version + ".ipa", url: "https://example.com/" + $0, size: 1)
  }, versionPatterns: [])
 }
 static func main() {
  let newer = build(["Example", "Example Debug"], version: "2.0")
  let older = build(["Example"])
  let key = [newer].apps(in: "ExampleProject").first { $0.versions[0].file.url.hasSuffix("/Example") }!.key
  assert(key == [older].apps(in: "ExampleProject")[0].key, "single/multi-asset page changed the ID")
  assert(key == [newer, older].apps(in: "ExampleProject").first { $0.versions[0].file.url.hasSuffix("/Example") }!.key)
  let variants = build(["Example", "Example iOS", "Example Debug", "Example++"])
  let together = [variants].apps(in: "ExampleProject")
  assert(Set(together.map(\\.key)).count == 4, "variants collapsed")
  for file in variants.files {
   let alone = GitHubBuild(version: "1.0", date: Date(), notes: "", files: [file], versionPatterns: [])
   assert([alone].apps(in: "ExampleProject")[0].key == together.first { $0.versions[0].file.url == file.url }!.key)
  }
  let suite = "GitHubIdentityTests." + UUID().uuidString
  let defaults = UserDefaults(suiteName: suite)!
  defer { defaults.removePersistentDomain(forName: suite) }
  let namespace = "github.com/acme/exampleproject"
  let retained = [GitHubAppIdentity.Retained(id: namespace, url: URL(string: "https://example.com/Example_1.0.ipa")!, version: "1.0")]
  let legacy = GitHubAppIdentity.identifiers(for: [older].apps(in: "ExampleProject"), namespace: namespace, retained: retained, defaults: defaults)
  assert(legacy[key] == namespace, "stored origin ID was lost")
  let refreshed = GitHubAppIdentity.identifiers(for: [newer].apps(in: "ExampleProject"), namespace: namespace, retained: [], defaults: defaults)
  assert(refreshed[key] == namespace && Set(refreshed.values).count == 2)
  let additions = build(["Other One Common", "Other Two Common", "Other Three Common", "Other Four Common"])
  let before = [build(["Other One Common"])].apps(in: "ExampleProject")[0].key
  assert(before == [additions].apps(in: "ExampleProject")[0].key, "shared endings changed the ID")
 }
}
'''
        result = run_swift(probe, 'RyukSign/Utilities/GitHub/GitHubBuild.swift', 'RyukSign/Utilities/GitHub/GitHubAppIdentity.swift')
        self.assertEqual(result.returncode, 0, result.stderr)


if __name__ == '__main__':
    unittest.main()
