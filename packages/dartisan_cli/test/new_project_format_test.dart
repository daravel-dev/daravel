import 'dart:io';
import 'dart:isolate';

import 'package:dart_style/dart_style.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:dartisan_cli/src/region_format.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../daravel/test/support/temp_directory.dart';

/// The repository root, from where this package's library is.
final String repoRoot = p.normalize(
  p.join(
    p.dirname(
      Isolate.resolvePackageUriSync(
        Uri.parse('package:dartisan_cli/dartisan_cli.dart'),
      )!.toFilePath(),
    ),
    '..',
    '..',
    '..',
  ),
);

/// A new project passes the format step of the CI workflow it is created
/// with (`dart format --output=none --set-exit-if-changed .`) before
/// anything else has touched it.
void main() {
  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('dartisan_new_format_');
  });

  tearDown(() => deleteTempDirectory(root));

  for (final template in const ['api', 'minimal']) {
    test('dart format changes nothing in a new $template project', () async {
      final target = p.join(root.path, template);
      expect(
        await GlobalDartisanRunner().execute([
          'new',
          target,
          '--path=$repoRoot',
          '--template=$template',
          '--no-pub',
        ]),
        0,
      );
      if (template == 'api') {
        expect(
          File(p.join(target, 'bootstrap', 'app.dart')).readAsStringSync(),
          contains(r".by('$email|${request.ip}').failsClosed();"),
          reason: 'the login limit holds while its store is down',
        );
      }
      // Without `pub get` there is no package config: the language version
      // is the one `pub get` would give the project, its `sdk:` floor.
      final version = RegionFormatter.forProject(target).languageVersion;
      final format = await Process.run(dartExecutable(), [
        'format',
        '--output=none',
        '--set-exit-if-changed',
        '--language-version=${version.major}.${version.minor}',
        '.',
      ], workingDirectory: target);
      expect(format.exitCode, 0, reason: '${format.stdout}');
    });

    test('every Dart file of the $template template is laid out as '
        'dart_style lays it out', () {
      final files = newProjectFiles(
        package: 'blog',
        appName: 'Blog',
        source: PathSource(repoRoot),
        template: template,
      );
      final formatter = DartFormatter(
        languageVersion: RegionFormatter.forProject(_written(root.path, files))
            .languageVersion,
      );
      final dart = files.keys.where((path) => path.endsWith('.dart'));
      expect(dart, isNotEmpty);
      expect([
        for (final path in dart)
          if (formatter.format(files[path]!) != files[path]) path,
      ], isEmpty);
    });
  }

  test('make:model writes a formatted model for a short name', () {
    final project = _written(
      root.path,
      newProjectFiles(
        package: 'blog',
        appName: 'Blog',
        source: PathSource(repoRoot),
      ),
    );
    final generator = Generator(ProjectPaths.locate(project))
      ..model('Post')
      ..model('Comment', softDeletes: true);
    final formatter = DartFormatter(
      languageVersion: RegionFormatter.forProject(project).languageVersion,
    );
    for (final file in generator.log.where((f) => f.path.endsWith('.dart'))) {
      final source = File(p.join(project, file.path)).readAsStringSync();
      expect(formatter.format(source), source, reason: file.path);
    }
  });
}

/// Writes [files] under [root] and returns [root].
String _written(String root, Map<String, String> files) {
  for (final MapEntry(key: path, value: content) in files.entries) {
    File(p.join(root, path))
      ..parent.createSync(recursive: true)
      ..writeAsStringSync(content);
  }
  return root;
}
