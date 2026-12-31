from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


class OptionsCompatibilityTests(unittest.TestCase):
    def run_probe(self, body):
        options = (ROOT / 'RyukSign/Backend/Observable/OptionsManager.swift').read_text()
        models = (ROOT / 'RyukSign/Backend/Observable/TweakModels.swift').read_text()
        source = 'import Foundation\n' + options[options.index('struct Options:'):]
        source += models[models.index('enum TweakFileType:'):models.index('struct TweakFolder:')]
        source += models[models.index('struct TweakInjectionFile:'):models.index('// MARK: - Tolerant decoding')]
        source += models[models.index('extension TweakInjectConfig {'):models.index('extension TweakComponent {')]
        source += models[models.index('extension TweakInjectionFile {'):models.index('extension ManagedTweak {')]
        source += (ROOT / 'RyukSign/Backend/Observable/Options+Resolve.swift').read_text()
        view = (ROOT / 'RyukSign/Views/Signing/SigningView.swift').read_text()
        appearance = view.split('.onAppear {', 1)[1].split('\n\t\t}', 1)[0]
        source += '''
final class InteractivePreparation {
 let app: AppInfoPresentable
 var _temporaryOptions = OptionsManager.shared.options
 init(_ app: AppInfoPresentable) { self.app = app }
 func appear() {
''' + appearance + '\n }\n var options: Options { _temporaryOptions }\n func choose(_ options: Options) { _temporaryOptions = options }\n}\n'
        source += r'''
extension String { static func localized(_ text: String, arguments: CVarArg...) -> String { text } }
struct AppInfoPresentable { let identifier: String?; let name: String? }
struct SigningPreset { let options: Options }
final class OptionsManager { static let shared = OptionsManager(); var options = Options.defaultOptions }
struct Storage { static let shared = Self(); func previousIdentifier(for app: AppInfoPresentable) -> String? { nil } }
enum AppExtensionEnumerator { static func appexNames(for app: AppInfoPresentable) -> [String] { [app.identifier! + ".appex"] } }
final class TweakManager {
 static let shared = TweakManager(); var specs: [String: [TweakInjectionSpec]] = [:]
 func resolveAutoInject(forBundleId id: String?) -> [TweakInjectionSpec] { specs[id ?? ""] ?? [] }
 func injectionSpec(for spec: TweakInjectionSpec, availableAppex: [String]) -> TweakInjectionSpec? { spec }
}
func spec(_ name: String, managed: Bool = false) -> TweakInjectionSpec {
 .init(displayName: name, isManaged: managed, files: [.init(fileURL: URL(fileURLWithPath: "/fixtures/" + name + ".dylib"), fileName: name, fileType: .dylib, config: .default)])
}
func decode(_ legacy: [String], modern: [TweakInjectionSpec]? = nil, extensions: Bool = true) throws -> Options {
 var json: [String: Any] = ["injectionFiles": legacy, "injectPath": "@rpath", "injectFolder": "/", "injectIntoExtensions": extensions]
 if let modern { json["tweakInjections"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(modern)) }
 return try JSONDecoder().decode(Options.self, from: JSONSerialization.data(withJSONObject: json))
}
@main struct Tests { static func main() throws {
''' + body + '\n} }\n'
        with tempfile.TemporaryDirectory() as work:
            path = Path(work)
            (path / 'Probe.swift').write_text(source)
            compiled = subprocess.run(['swiftc', '-parse-as-library', '-module-cache-path', work + '/modules',
                                       str(path / 'Probe.swift'), '-o', work + '/probe'], capture_output=True, text=True)
            self.assertEqual(compiled.returncode, 0, compiled.stderr)
            result = subprocess.run([work + '/probe'], capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)

    def test_legacy_decoder_and_reopening(self):
        self.run_probe(r'''
for extensions in [false, true] {
 var options = try decode(["file:///fixtures/one.dylib", "file:///fixtures/two.deb"], extensions: extensions)
 assert(options.tweakInjections?.count == 2, "legacy manual selections disappeared")
 for spec in options.tweakInjections! {
  assert(!spec.isManaged && spec.enabled && spec.files[0].enabled)
  assert(spec.files[0].config.targeting == (extensions ? .all : .mainOnly))
  assert(!spec.files[0].config.useCustom && spec.files[0].config.injectPath == nil && spec.files[0].config.injectFolder == nil)
  assert(spec.files[0].config.resolvedPath(global: options.injectPath) == .rpath)
  assert(spec.files[0].config.resolvedFolder(global: options.injectFolder) == .root)
 }
 assert(options.tweakInjections![1].files[0].fileType == .deb)
 let original = options.tweakInjections
 for _ in 0..<3 {
  let encoded = try JSONEncoder().encode(options)
  let json = try JSONSerialization.jsonObject(with: encoded) as! [String: Any]
  assert(json["injectionFiles"] == nil)
  options = try JSONDecoder().decode(Options.self, from: encoded)
  assert(options.tweakInjections == original, "reopening changed manual selections")
 }
}
''')

    def test_mixed_payload_preserves_modern_configuration(self):
        self.run_probe(r'''
var manual = spec("one"); manual.enabled = false; manual.files[0].enabled = false
manual.files[0].config = .init(useCustom: true, injectPath: .executable_path, injectFolder: .frameworks, targeting: .selected(["Share.appex"]), frameworks: ["Core.framework"], skipsMainApp: true)
let managed = spec("one", managed: true)
for modern in [[], [managed], [manual], [managed, manual]] {
 var options = try decode(["file:///fixtures/one.dylib", "file:///fixtures/two.deb", "file:///fixtures/one.dylib"], modern: modern)
 assert(Array(options.tweakInjections!.prefix(modern.count)) == modern)
 let manuals = options.tweakInjections!.filter { !$0.isManaged }
 assert(manuals.count == 2, "mixed payload lost or duplicated manual files")
 assert(manuals.flatMap(\.files).map(\.fileURL.absoluteString) == ["file:///fixtures/one.dylib", "file:///fixtures/two.deb"])
 if modern.contains(manual) { assert(manuals[0] == manual) }
 let original = options.tweakInjections
 for _ in 0..<3 { options = try JSONDecoder().decode(Options.self, from: JSONEncoder().encode(options)); assert(options.tweakInjections == original) }
 let app = AppInfoPresentable(identifier: "com.mixed", name: "Mixed")
 TweakManager.shared.specs = ["com.mixed": [spec("automatic", managed: true)]]
 assert(options.resolved(for: app).tweakInjections == original, "mixed payload overrode the explicit modern list")
 OptionsManager.shared.options = options
 let view = InteractivePreparation(app); view.appear()
 assert(view.options.tweakInjections == original, "interactive preparation overrode a mixed payload")
}
let explicitEmpty = try decode([], modern: [])
assert(explicitEmpty.tweakInjections == [])
''')

    def test_global_preparation_and_explicit_per_sign_options(self):
        self.run_probe(r'''
let a = AppInfoPresentable(identifier: "com.a", name: "A"), b = AppInfoPresentable(identifier: "com.b", name: "B")
let autoA = spec("autoA", managed: true), autoB = spec("autoB", managed: true)
TweakManager.shared.specs = ["com.a": [autoA], "com.b": [autoB]]
var manual = spec("manual"); manual.enabled = false; manual.files[0].enabled = false
manual.files[0].config = .init(useCustom: true, injectPath: .rpath, injectFolder: .root, targeting: .selected(["Share.appex"]), frameworks: ["Core.framework"], skipsMainApp: true)
var shared = Options.defaultOptions
shared.appName = "Custom"; shared.appVersion = "99"; shared.appIdentifier = "custom.id"
shared.tweakInjections = [autoA, manual]
OptionsManager.shared.options = shared
let base = Options.batchBase
assert(base.tweakInjections == [manual], "batchBase erased manual selections")
assert(base.appName == nil && base.appVersion == nil && base.appIdentifier == nil)
for (app, automatic) in [(a, autoA), (b, autoB)] {
 let prepared = base.resolved(for: app, recomputingManagedTweaks: true)
 assert(prepared.tweakInjections == [automatic, manual], "managed selections were not resolved per app")
 let reopenedBase = try JSONDecoder().decode(Options.self, from: JSONEncoder().encode(base))
 assert(reopenedBase.resolved(for: app).tweakInjections == [automatic, manual], "reopened batch base lost managed resolution")
 assert(shared.tweakInjections == [autoA, manual])
 var explicit = prepared; explicit.tweakInjections = [manual]
 assert(explicit.resolved(for: app).tweakInjections == [manual], "per-sign removal was undone")
 explicit.tweakInjections = []
 assert(explicit.resolved(for: app).tweakInjections == [], "explicit empty list was undone")
 var reset = shared; reset.appEntitlementsFile = URL(fileURLWithPath: "/fixture.plist")
 reset.infoPlistRemovals = ["test"]; reset.resetPerApp(for: app)
 assert(reset.tweakInjections == [automatic, manual], "reset erased global manual selections")
 let reopenedReset = try JSONDecoder().decode(Options.self, from: JSONEncoder().encode(reset))
 assert(reopenedReset.resolved(for: app).tweakInjections == reset.tweakInjections)
 assert(reset.appName == nil && reset.appVersion == nil && reset.appIdentifier == nil && reset.appEntitlementsFile == nil && reset.infoPlistRemovals == nil)
 let fresh = Options.defaultOptions.resolved(for: app)
 assert(fresh.tweakInjections == [automatic])
}
let applied = base.applyingShared(SigningPreset(options: shared))
assert(applied.appName == nil && applied.appVersion == nil && applied.appIdentifier == nil)
assert(applied.tweakInjections == [autoA, manual])
var customized = shared
customized.tweakInjections![0].enabled = false
customized.tweakInjections![0].files[0].config.targeting = .selected(["Only.appex"])
customized.identifiers = ["com.a": "mapped.a", "com.b": "mapped.b"]
customized.displayNames = ["A": "Named A", "B": "Named B"]
for (app, identifier, name) in [(a, "mapped.a", "Named A"), (b, "mapped.b", "Named B")] {
 let result = customized.resolved(for: app)
 assert(result.tweakInjections == customized.tweakInjections, "explicit managed configuration changed")
 assert(result.appIdentifier == identifier && result.appName == name)
}
let absent = try JSONDecoder().decode(Options.self, from: Data("{}".utf8))
assert(absent.tweakInjections == nil)
assert(absent.resolved(for: a).tweakInjections == [autoA])
''')

    def test_interactive_first_and_later_appearances_preserve_explicit_selections(self):
        self.run_probe(r'''
let app = AppInfoPresentable(identifier: "com.a", name: "A")
TweakManager.shared.specs = ["com.a": [spec("automatic", managed: true)]]
var chosen = spec("chosen", managed: true)
chosen.enabled = false; chosen.files[0].enabled = false
chosen.files[0].config = .init(useCustom: true, injectPath: .rpath, injectFolder: .root, targeting: .selected(["Only.appex"]), frameworks: ["Core.framework"], skipsMainApp: true)
for selection in [[], [chosen], [spec("selected", managed: true)]] {
 var saved = Options.defaultOptions; saved.tweakInjections = selection
 for _ in 0..<3 {
  saved = try JSONDecoder().decode(Options.self, from: JSONEncoder().encode(saved))
  OptionsManager.shared.options = saved
  let view = InteractivePreparation(app)
  view.appear()
  assert(view.options.tweakInjections == selection, "first appearance overwrote the explicit tweak selection")
  view.appear()
  assert(view.options.tweakInjections == selection)
  var edited = view.options; edited.tweakInjections = []
  view.choose(edited); view.appear()
  assert(view.options.tweakInjections == [], "later appearance undid per-sign removal")
 }
}
''')

    def test_legacy_unresolved_behavior_survives_conversion_and_reopening(self):
        self.run_probe(r'''
let a = AppInfoPresentable(identifier: "com.a", name: "A"), b = AppInfoPresentable(identifier: "com.b", name: "B")
let autoA = spec("autoA", managed: true), autoB = spec("autoB", managed: true)
TweakManager.shared.specs = ["com.a": [autoA], "com.b": [autoB]]
var legacy = try decode(["file:///fixtures/manual.dylib"])
let manual = legacy.tweakInjections![0]
for _ in 0..<3 {
 legacy = try JSONDecoder().decode(Options.self, from: JSONEncoder().encode(legacy))
 for (app, automatic) in [(a, autoA), (b, autoB)] {
  assert(legacy.resolved(for: app).tweakInjections == [automatic, manual], "converted legacy options lost automatic resolution after reopening")
  OptionsManager.shared.options = legacy
  let view = InteractivePreparation(app); view.appear()
  assert(view.options.tweakInjections == [automatic, manual])
  let savedSelection = try JSONDecoder().decode(Options.self, from: JSONEncoder().encode(view.options))
  assert(savedSelection.resolved(for: app).tweakInjections == view.options.tweakInjections)
  var edited = view.options; edited.tweakInjections = []
  view.choose(edited); view.appear()
  assert(view.options.tweakInjections == [])
 }
}
// Choosing an explicit list on converted global options also survives reopening.
legacy.tweakInjections = []
let explicit = try JSONDecoder().decode(Options.self, from: JSONEncoder().encode(legacy))
assert(explicit.resolved(for: a).tweakInjections == [])
''')


if __name__ == '__main__':
    unittest.main()
