import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

/// `daravelVersion` is the single source of the release number; every
/// workspace package carries the same version.
void main() {
  test('every workspace pubspec matches daravelVersion', () {
    final root = p.normalize(p.join(Directory.current.path, '..', '..'));
    // The members come from the `workspace:` list of the root pubspec, the
    // list `tool/release.dart` bumps, so a new package is covered without
    // being added here.
    final workspace = (loadYaml(
      File(p.join(root, 'pubspec.yaml')).readAsStringSync(),
    ) as YamlMap)['workspace'];
    expect(
      workspace,
      isA<YamlList>(),
      reason: 'the root pubspec.yaml has no workspace list',
    );
    final members = [for (final member in workspace as YamlList) '$member'];
    // A list that is read short must not pass as "every pubspec matches".
    expect(members, contains('packages/daravel'));
    expect(
      members.where((member) => member.startsWith('packages/')).length,
      greaterThanOrEqualTo(26),
      reason: 'workspace members under packages/: $members',
    );
    final versions = <String, String?>{
      for (final member in members)
        member: RegExp(r'^version: (.+)$', multiLine: true)
            .firstMatch(
              File(p.join(root, member, 'pubspec.yaml')).readAsStringSync(),
            )
            ?.group(1)
            ?.trim(),
    };
    // Every member that differs is named at once, not only the first.
    expect(
      {
        for (final MapEntry(key: member, value: version) in versions.entries)
          if (version != daravelVersion) member: version,
      },
      isEmpty,
      reason:
          'workspace members whose pubspec version is not $daravelVersion '
          '(member: its version, null when it has none)',
    );
  });

  test('every constraint of one package on another is ^daravelVersion', () {
    // `tool/release.dart` raises those that name the version before. One that
    // was left behind once stays behind, and allows a version that what
    // depends on it does not compile with.
    final root = p.normalize(p.join(Directory.current.path, '..', '..'));
    final packages = {
      for (final directory in Directory(
        p.join(root, 'packages'),
      ).listSync().whereType<Directory>())
        p.basename(directory.path): loadYaml(
          File(p.join(directory.path, 'pubspec.yaml')).readAsStringSync(),
        ) as YamlMap,
    };
    expect([
      for (final MapEntry(key: package, value: pubspec) in packages.entries)
        for (final section in ['dependencies', 'dev_dependencies'])
          if (pubspec[section] case final YamlMap dependencies)
            for (final MapEntry(key: name, value: constraint)
                in dependencies.entries)
              if (packages.containsKey(name) &&
                  constraint != '^$daravelVersion')
                '$package: $section: $name: $constraint',
    ], isEmpty);
  });

  test('published packages carry the root LICENSE and a changelog entry', () {
    final root = p.normalize(p.join(Directory.current.path, '..', '..'));
    final license = File(p.join(root, 'LICENSE')).readAsStringSync();
    for (final package in [
      'daravel',
      'daravel_lints',
      'daravel_test',
      'dartisan_cli',
    ]) {
      final dir = p.join(root, 'packages', package);
      expect(
        File(p.join(dir, 'LICENSE')).readAsStringSync(),
        license,
        reason: '$package/LICENSE must equal the root LICENSE',
      );
      expect(
        File(p.join(dir, 'CHANGELOG.md')).readAsStringSync(),
        contains('## $daravelVersion'),
        reason: '$package/CHANGELOG.md',
      );
      expect(File(p.join(dir, 'README.md')).existsSync(), isTrue);
      expect(File(p.join(dir, 'example', 'main.dart')).existsSync(), isTrue);
      expect(
        File(p.join(dir, 'pubspec.yaml')).readAsStringSync(),
        isNot(contains('publish_to: none')),
      );
    }
  });
}
