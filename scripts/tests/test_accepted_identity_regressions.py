from pathlib import Path
import unittest
from test_upstream_regressions import ROOT, run_swift


class AcceptedIdentityRegressions(unittest.TestCase):
    def test_library_and_history_identity(self):
        actions = (ROOT / 'RyukSign/Views/Sources/Apps/SourceAppActions.swift').read_text()
        method = actions[actions.index('\tstatic func libraryCopy('):actions.index('\n\tstatic func sign(')]
        view = (ROOT / 'RyukSign/Views/Sources/Apps/Detail/VersionHistoryView.swift').read_text()
        find = view[view.index('\tprivate func _findCopies()'):view.index('\n\tprivate func _loadOlder()')]
        state = next(line.strip().replace('@State private ', '') for line in view.splitlines() if 'var _copies:' in line)
        lookup = view.split('else if let copy = ', 1)[1].split(' {', 1)[0]
        types = actions[actions.index('struct LibraryCopy:'):actions.index('\n@MainActor')]
        checker = (ROOT / 'RyukSign/Backend/Observable/AppUpdateChecker.swift').read_text()
        comparison = checker[checker.index('\tnonisolated static func isNewerVersion'):checker.rindex('\n}')]
        probe = r'''import Foundation
protocol AppInfoPresentable { var uuid: String? { get }; var name: String? { get }; var identifier: String? { get }; var originalIdentifier: String? { get }; var version: String? { get }; var isSigned: Bool { get } }
struct Stored: AppInfoPresentable { var uuid: String?; var name: String?; var identifier: String?; var originalIdentifier: String? = nil; var version: String? = "1"; var isSigned = false }
struct AppOrigin { var source: String?; var appID: String?; var version: String?; var downloadURL: URL? }
final class AppOrigins { static let shared = AppOrigins(); var all: [String: AppOrigin] = [:] }
final class Storage { static let shared = Storage(); var apps: [AppInfoPresentable] = []; func getAllApps() -> [AppInfoPresentable] { apps }; func app(withUuid id: String) -> AppInfoPresentable? { apps.first { $0.uuid == id } } }
struct AppOffload { static let shared = Self(); func contains(_ app: AppInfoPresentable) -> Bool { false } }
struct ASRepository { struct App { let id: String?; let currentName: String; let currentDownloadUrl: URL?; var currentVersion: String? = "1"; var bundleID: String? { id?.contains("/") == true ? nil : id }; var versions: [Version]?; struct Version: Hashable { let version: String; let downloadURL: URL? } } }
struct AppUpdateChecker { static let shared = Self(); func origin(for app: ASRepository.App, source: String? = nil) -> AppOrigin? { AppOrigin(source: source ?? "source-b", appID: app.id) } }
extension AppUpdateChecker {
''' + comparison + r'''
}
struct SourcesViewModel { static let shared = Self(); func sourceID(for source: String) -> String? { source } }
extension String { static func localized(_ text: String) -> String { text } }
''' + types + '\n@MainActor enum SourceAppActions {\n' + method + r'''
}
@MainActor final class ViewProbe {
 let app: ASRepository.App; let source = "source-b"
 var _older: [ASRepository.App.Version] = []
''' + state + '\n' + find + r'''
 init(_ app: ASRepository.App) { self.app = app }
 func copy(_ version: ASRepository.App.Version) -> String? { let url = version.downloadURL!; return ''' + lookup + r'''?.uuid }
 func refresh() { _findCopies() }
}
@main struct Tests {
 @MainActor static func main() {
  let url = URL(string: "https://example.com/shared.ipa")!
  let one = ASRepository.App.Version(version: "1", downloadURL: url), two = ASRepository.App.Version(version: "2", downloadURL: url)
  let app = ASRepository.App(id: "com.b", currentName: "B", currentDownloadUrl: url, versions: [one, two])
  func set(_ id: String, _ bundle: String, _ name: String, _ source: String, _ version: String) {
   Storage.shared.apps = [Stored(uuid: id, name: name, identifier: bundle, version: version)]
   AppOrigins.shared.all = [id: AppOrigin(source: source, appID: bundle, version: version, downloadURL: url)]
  }
  let mode = "__CASE__"
  if mode == "apps" {
  set("a", "com.a", "A", "source-a", "1")
  assert(SourceAppActions.libraryCopy(of: app) == nil, "shared URL selected another app")
  let view = ViewProbe(app); view.refresh()
  assert(view.copy(one) == nil, "history selected another app/source")
  set("a", "com.a", "B", "source-a", "1")
  assert(SourceAppActions.libraryCopy(of: app) == nil, "display name overrode another app identity")
  }
  let view = ViewProbe(app)
  if mode == "sources" {
  set("b", "com.b", "B", "source-a", "1")
  assert(SourceAppActions.libraryCopy(of: app)?.uuid == "b", "ordinary bundle matching was lost")
  assert(SourceAppActions.libraryCopy(of: app)?.isSameFile == false, "another source marked as the same file")
  view.refresh(); assert(view.copy(one) == nil, "history selected another source")
  }
  if mode == "versions" {
  set("b1", "com.b", "B", "source-b", "1")
  view.refresh(); assert(view.copy(one) == "b1" && view.copy(two) == nil, "history ignored requested version")
  Storage.shared.apps.append(Stored(uuid: "b2", name: "B", identifier: "com.b", version: "2", isSigned: true))
  AppOrigins.shared.all["b2"] = AppOrigin(source: "source-b", appID: "com.b", version: "2", downloadURL: url)
  view.refresh(); assert(view.copy(one) == "b1" && view.copy(two) == "b2", "versions sharing an endpoint overwrote each other")
  AppOrigins.shared.all["b1"]?.version = nil
  view.refresh(); assert(view.copy(one) == "b1", "bundle version fallback was lost")
  AppOrigins.shared.all["b1"]?.version = "Latest"
  let rolling = ASRepository.App.Version(version: "Latest", downloadURL: url)
  assert(SourceAppActions.libraryCopy(of: app, version: rolling, from: "source-b")?.uuid == "b1", "stored nonnumeric source version was lost")
  assert(SourceAppActions.libraryCopy(of: app, version: .init(version: "1", downloadURL: nil), from: "source-b") == nil, "missing requested URL fell back to the current URL")
  }
  if mode == "legacy" {
  Storage.shared.apps = [Stored(uuid: "renamed", name: "B", identifier: "renamed.b", originalIdentifier: "com.b")]
  AppOrigins.shared.all = [:]
  assert(SourceAppActions.libraryCopy(of: app)?.uuid == "renamed", "original identifier matching was lost")
  Storage.shared.apps = [Stored(uuid: "legacy", name: "B", identifier: nil)]
  assert(SourceAppActions.libraryCopy(of: app)?.uuid == "legacy", "legacy name fallback was lost")
  }
 }
}
'''
        for case in ('apps', 'sources', 'versions', 'legacy'):
            with self.subTest(case=case):
                result = run_swift(probe.replace('__CASE__', case))
                self.assertEqual(result.returncode, 0, result.stderr)

    def test_version_only_github_assets(self):
        checker = (ROOT / 'RyukSign/Backend/Observable/AppUpdateChecker.swift').read_text()
        comparison = checker[checker.index('\tnonisolated static func isNewerVersion'):checker.rindex('\n}')]
        probe = 'import Foundation\nenum AppUpdateChecker {\n' + comparison + '\n}\n' + r'''
@main struct Tests {
 static func build(_ version: String, _ names: [String]) -> GitHubBuild {
  GitHubBuild(version: version, date: Date(), notes: "", files: names.map { .init(name: $0 + ".ipa", url: "https://example.com/" + $0 + ".ipa", size: 1) }, versionPatterns: [NSRegularExpression.escapedPattern(for: version)])
 }
 static func main() {
  let first = build("1.0", ["1.0"]), next = build("2.0", ["2.0"])
  assert([first].apps(in: "Example")[0].key == "", "version-only asset lost root key")
  assert([next].apps(in: "Example")[0].key == "")
  let both = [next, first].apps(in: "Example")
  assert(both.count == 1 && both[0].versions.count == 2, "release pages split one app")
  assert([build("3.0", ["2026-12-31"])].apps(in: "Example")[0].key == "", "date-only asset lost root key")
  let variants = [build("2.0", ["2.0", "2048", "2.0_Debug", "2.0_iOS"])].apps(in: "Example")
  assert(Set(variants.map(\.key)) == ["", "2048", "debug", "ios"], "real numeric names or variants collapsed")
  for url in ["https://example.com/1.0.ipa", "https://example.com/Example_1.0.ipa", "https://api.github.com/repos/acme/example/releases/assets/123"] {
   let suite = "AcceptedIdentity." + UUID().uuidString, namespace = "github.com/acme/example"
   let defaults = UserDefaults(suiteName: suite)!
   defer { defaults.removePersistentDomain(forName: suite) }
   let retained = [GitHubAppIdentity.Retained(id: namespace, url: URL(string: url)!, version: "1.0", name: "Example")]
   let ids = GitHubAppIdentity.identifiers(for: [next].apps(in: "Example"), namespace: namespace, retained: retained, defaults: defaults)
   assert(ids[""] == namespace, "retained root ID was displaced")
   assert(GitHubAppIdentity.identifiers(for: [first].apps(in: "Example"), namespace: namespace, retained: [], defaults: defaults)[""] == namespace)
   let mixed = GitHubAppIdentity.identifiers(for: variants, namespace: namespace, retained: [], defaults: defaults)
   assert(mixed[""] == namespace && Set(mixed.values).count == 4, "root reuse collapsed variants")
   defaults.set([namespace + "/example": namespace], forKey: "RyukSign.gitHubAppIdentities")
   assert(GitHubAppIdentity.identifiers(for: [next].apps(in: "Example"), namespace: namespace, retained: [], defaults: defaults)[""] == namespace, "existing root assignment was displaced")
  }
 }
}
'''
        result = run_swift(probe, 'RyukSign/Utilities/GitHub/GitHubBuild.swift', 'RyukSign/Utilities/GitHub/GitHubAppIdentity.swift')
        self.assertEqual(result.returncode, 0, result.stderr)


if __name__ == '__main__':
    unittest.main()
