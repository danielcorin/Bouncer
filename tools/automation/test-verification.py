#!/usr/bin/env python3
"""Deliberately break the declaration gate in isolated Swift fixtures."""
import importlib.util
from pathlib import Path
import tempfile

spec = importlib.util.spec_from_file_location('boundary', Path(__file__).with_name('check-ui-boundary.py'))
boundary = importlib.util.module_from_spec(spec)
spec.loader.exec_module(boundary)
with tempfile.TemporaryDirectory(prefix='boundary-regression-', dir='/tmp') as temporary:
    root = Path(temporary)
    core = root/'Sources/Shared'; core.mkdir(parents=True)
    ui = root/'Sources/App'; ui.mkdir(parents=True)
    definition = core/'State.swift'
    valid = '''public protocol StateReadAccess { var value: Int { get } }
public final class State {
    public private(set) var value = 0
    func mutate() { value += 1 }
}
'''
    definition.write_text(valid)
    boundary.check(root)
    for source, diagnostic in [
        (valid.replace('func mutate', 'public func mutate'), 'outside its ReadAccess'),
        (valid.replace('public private(set)', 'public'), 'writable property'),
        (valid+'\npublic extension State { func bypass() {} }\n', 'outside its ReadAccess'),
        (valid+'\npublic class StateActions { public func newFeature() {} }\n', 'does not delegate'),
    ]:
        definition.write_text(source)
        try:
            boundary.check(root)
            raise AssertionError('Boundary gate accepted a broken fixture: '+diagnostic)
        except RuntimeError as error:
            assert diagnostic in str(error), error
    definition.write_text(valid)
    for source, diagnostic in [('import CoreData', 'persistence frameworks'), ('@testable import SomeCore', 'internal/SPI')]:
        (ui/'View.swift').write_text(source)
        try:
            boundary.check(root)
            raise AssertionError('UI bypass was accepted')
        except RuntimeError as error:
            assert diagnostic in str(error), error
print('PASS: declaration gate rejects new public mutations, writable state, extension bypasses, unbound actions, and forbidden imports.')

# check-target-sources.py: a target that lists files one by one, missing a file one of them needs (2026-12-06: Agents'
# unit tests listed ChatGlyphs.swift, whose harness marks moved into HarnessLogo.swift, and the gate failed at the build).
spec = importlib.util.spec_from_file_location('target_sources', Path(__file__).with_name('check-target-sources.py'))
target_sources = importlib.util.module_from_spec(spec)
spec.loader.exec_module(target_sources)
with tempfile.TemporaryDirectory(prefix='target-sources-regression-', dir='/tmp') as temporary:
    root = Path(temporary)
    (root/'Sources/UI').mkdir(parents=True)
    (root/'Sources/Core').mkdir(parents=True)
    (root/'Tests').mkdir()
    (root/'Sources/UI/Glyphs.swift').write_text('''import SwiftUI
// Logo in a comment, "Logo" in a string, and .Logo after a dot don't count.
struct Glyphs: View {
    var body: some View { Logo() }
#if os(iOS)
    var phone: PhoneOnly { PhoneOnly() }
#endif
#if !SOME_FLAG
    var flagged: Flagged { Flagged() }
#endif
    var model: CoreModel { CoreModel() }
}
''')
    (root/'Sources/UI/Logo.swift').write_text('struct Logo: View { var body: some View { EmptyView() } }\n')
    (root/'Sources/UI/PhoneOnly.swift').write_text('struct PhoneOnly {}\n')
    (root/'Sources/UI/Flagged.swift').write_text('public final class Flagged {}\nprivate struct Hidden {}\n')
    (root/'Sources/Core/CoreModel.swift').write_text('public struct CoreModel { public init() {} }\n')
    (root/'Tests/GlyphTests.swift').write_text('final class GlyphTests { let logo = Logo() }\n')
    core = {'platform': 'macOS', 'sources': ['Sources/Core']}
    app = {'platform': 'macOS', 'sources': ['Sources/UI'], 'dependencies': [{'target': 'Core'}]}

    def tests(*picked):
        return {'targets': {'Core': core, 'App': app, 'Tests': {
            'platform': 'macOS', 'sources': ['Tests', *picked], 'dependencies': [{'target': 'Core'}]}}}
    problems, picking = target_sources.check(root, tests('Sources/UI/Glyphs.swift'))
    assert picking == 1, picking
    assert problems == ["Tests builds Sources/UI/Glyphs.swift, which uses Logo from Sources/UI/Logo.swift; "
                        "add that file to Tests's sources in project.yml."], problems
    problems, _ = target_sources.check(root, tests({'path': 'Sources/UI/Glyphs.swift'}, 'Sources/UI/Logo.swift'))
    assert problems == [], problems
print('PASS: target sources gate names a file a hand-picked target is missing, and skips comments, strings, other '
      'platforms, unknown flags, and dependencies.')
