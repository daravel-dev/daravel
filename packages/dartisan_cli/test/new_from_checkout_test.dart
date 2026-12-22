import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:args/command_runner.dart';
import 'package:daravel/daravel.dart' show daravelVersion;
import 'package:dartisan_cli/dartisan_cli.dart';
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

/// Collects what a command prints.
final class Capture implements Stdout {
  final StringBuffer buffer = StringBuffer();

  @override
  void write(Object? object) => buffer.write(object);

  @override
  void writeln([Object? object = '']) => buffer.writeln(object);

  @override
  bool get hasTerminal => false;

  @override
  bool get supportsAnsiEscapes => false;

  @override
  Encoding get encoding => utf8;

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

/// `dartisan new` from a source checkout of the framework (#483): its
/// templates can use APIs that the packages on pub.dev do not have yet.
void main() {
  late Directory root;

  /// A commit, as the pub cache names a git dependency's directory.
  const commit = '0123456789abcdef0123456789abcdef01234567';

  setUp(() async {
    root = await Directory.systemTemp.createTemp('dartisan_new_checkout_');
  });

  tearDown(() => deleteTempDirectory(root));

  /// A directory laid out as the Daravel repository at [path] (under
  /// [root]): the two package manifests the check looks for.
  String fakeCheckout(String path) {
    final repo = p.join(root.path, path);
    for (final package in ['daravel', 'dartisan_cli']) {
      File(p.join(repo, 'packages', package, 'pubspec.yaml'))
        ..createSync(recursive: true)
        ..writeAsStringSync('name: $package\n');
    }
    return repo;
  }

  group('daravelCheckoutOf', () {
    test('the repository a dartisan_cli package directory is part of', () {
      final repo = fakeCheckout('daravel');
      final package = p.join(repo, 'packages', 'dartisan_cli');
      expect(daravelCheckoutOf(packageRoot: package), repo);
      // As Isolate.resolvePackageUri gives it: the lib/ directory's parent,
      // with a trailing separator, or relative.
      expect(daravelCheckoutOf(packageRoot: '$package${p.separator}'), repo);
      expect(
        daravelCheckoutOf(packageRoot: p.relative(package)),
        p.normalize(p.absolute(repo)),
      );
    });

    test('a package from the pub cache is a release', () {
      // `dart pub global activate dartisan_cli`, or a project's `pub get`:
      // <cache>/hosted/pub.dev/dartisan_cli-<version>.
      final hosted = p.join(
        root.path,
        'pub-cache',
        'hosted',
        'pub.dev',
        'dartisan_cli-$daravelVersion',
      );
      File(p.join(hosted, 'pubspec.yaml'))
        ..createSync(recursive: true)
        ..writeAsStringSync('name: dartisan_cli\n');
      expect(daravelCheckoutOf(packageRoot: hosted), isNull);
    });

    test('a git dependency: the commit in the pub cache', () {
      // <cache>/git/daravel-<commit>/packages/dartisan_cli: a commit of
      // the repository, as unreleased as a clone; `new` tells it apart.
      final repo = fakeCheckout(p.join('pub-cache', 'git', 'daravel-$commit'));
      expect(
        daravelCheckoutOf(
          packageRoot: p.join(repo, 'packages', 'dartisan_cli'),
        ),
        repo,
      );
    });

    test('a dartisan_cli directory outside the repository is not', () {
      final lone = p.join(root.path, 'vendor', 'packages', 'dartisan_cli');
      File(p.join(lone, 'pubspec.yaml'))
        ..createSync(recursive: true)
        ..writeAsStringSync('name: dartisan_cli\n');
      expect(daravelCheckoutOf(packageRoot: lone), isNull);
      expect(
        daravelCheckoutOf(packageRoot: p.join(root.path, 'dartisan_cli')),
        isNull,
      );
    });

    test('a compiled dartisan: the checkout it lies in, if any', () {
      // No package config in an AOT executable: only its place is known.
      final repo = fakeCheckout('daravel');
      final built = p.join(
        repo,
        'packages',
        'dartisan_cli',
        'build',
        'cli',
        'linux_x64',
        'bundle',
        'bin',
        'dartisan',
      );
      expect(daravelCheckoutOf(executable: built), repo);
      expect(
        daravelCheckoutOf(executable: p.join(root.path, 'bin', 'dartisan')),
        isNull,
      );
      expect(daravelCheckoutOf(), isNull);
      // The package directory, when there is one, decides.
      expect(
        daravelCheckoutOf(
          packageRoot: p.join(
            root.path,
            'hosted',
            'pub.dev',
            'dartisan_cli-$daravelVersion',
          ),
          executable: built,
        ),
        isNull,
      );
    });

    test('these tests run from this checkout', () {
      expect(dartisanCheckout(), repoRoot);
    });
  });

  group('new', () {
    Future<(int, String)> dartisan(
      List<String> args, {
      required String? checkout,
    }) async {
      // ignore: close_sinks (stdout of the zone, never opened)
      final out = Capture();
      final runner = CommandRunner<int>('dartisan', 'test')
        ..addCommand(NewCommand(checkout: () => checkout));
      final code = await IOOverrides.runZoned(
        () => runner.run(args),
        stdout: () => out,
        stderr: () => out,
      );
      return (code ?? 0, out.buffer.toString());
    }

    String pubspec(String target) =>
        File(p.join(target, 'pubspec.yaml')).readAsStringSync();

    test(
      'from a checkout, without a source: refuses and writes nothing',
      () async {
        final repo = fakeCheckout('daravel');
        final target = p.join(root.path, 'blog');
        final (code, output) = await dartisan([
          'new',
          target,
          '--no-pub',
        ], checkout: repo);
        expect(code, 1);
        expect(Directory(target).existsSync(), isFalse);
        expect(output, contains(repo));
        expect(output, contains('^$daravelVersion'));
        expect(output, contains('--path-deps'));
        expect(output, contains('--source=pub'));
        expect(output, contains('dart pub global activate dartisan_cli'));
      },
    );

    test('--path-deps: path dependencies on that checkout', () async {
      final repo = fakeCheckout('daravel');
      final target = p.join(root.path, 'blog');
      final (code, output) = await dartisan([
        'new',
        target,
        '--path-deps',
        '--no-pub',
      ], checkout: repo);
      expect(code, 0, reason: output);
      final text = pubspec(target);
      String local(String package) =>
          p.join(repo, 'packages', package).replaceAll(r'\', '/');
      for (final package in [
        'daravel',
        'daravel_mysql',
        'dartisan_cli',
        'daravel_test',
        'daravel_lints',
      ]) {
        expect(
          text,
          contains('  $package:\n    path: ${local(package)}\n'),
          reason: package,
        );
        expect(text, isNot(contains('  $package: ^')), reason: package);
      }
      expect(text, contains('dependency_overrides:'));
      // pub:add takes later packages from the same checkout.
      expect(daravelPath(text), local('daravel'));
    });

    test('--source=pub: the packages on pub.dev anyway', () async {
      final target = p.join(root.path, 'blog');
      final (code, output) = await dartisan([
        'new',
        target,
        '--source=pub',
        '--no-pub',
      ], checkout: fakeCheckout('daravel'));
      expect(code, 0, reason: output);
      expect(pubspec(target), contains('  daravel: ^$daravelVersion\n'));
      expect(pubspec(target), isNot(contains('dependency_overrides:')));
    });

    test('--source=git and --path name a source too', () async {
      final repo = fakeCheckout('daravel');
      final git = p.join(root.path, 'git');
      expect(
        (await dartisan([
          'new',
          git,
          '--source=git',
          '--no-pub',
        ], checkout: repo)).$1,
        0,
      );
      expect(pubspec(git), contains('      ref: main\n'));
      final other = fakeCheckout('other');
      final path = p.join(root.path, 'path');
      expect(
        (await dartisan([
          'new',
          path,
          '--path=$other',
          '--no-pub',
        ], checkout: repo)).$1,
        0,
      );
      expect(
        pubspec(path),
        contains(
          '    path: ${p.join(other, 'packages', 'daravel').replaceAll(r'\', '/')}\n',
        ),
      );
    });

    test('from a release: pub.dev, as before; --path-deps refuses', () async {
      final target = p.join(root.path, 'blog');
      final (code, output) = await dartisan([
        'new',
        target,
        '--no-pub',
      ], checkout: null);
      expect(code, 0, reason: output);
      expect(pubspec(target), contains('  daravel: ^$daravelVersion\n'));

      final other = p.join(root.path, 'other');
      final (refused, why) = await dartisan([
        'new',
        other,
        '--path-deps',
        '--no-pub',
      ], checkout: null);
      expect(refused, 1);
      expect(Directory(other).existsSync(), isFalse);
      expect(why, contains('--path=<checkout>'));
    });

    test('from a git dependency: --source=git with its commit, no '
        '--path-deps', () async {
      final cached = fakeCheckout(
        p.join('pub-cache', 'git', 'daravel-$commit'),
      );
      final target = p.join(root.path, 'blog');
      final (code, output) = await dartisan([
        'new',
        target,
        '--no-pub',
      ], checkout: cached);
      expect(code, 1);
      expect(Directory(target).existsSync(), isFalse);
      expect(output, contains('git dependency'));
      expect(output, isNot(contains('source checkout')));
      expect(output, isNot(contains(cached)));
      expect(output, contains('--source=git --ref=$commit'));
      expect(output, contains('--source=pub'));
      expect(output, isNot(contains('--path-deps')));

      final (refused, why) = await dartisan([
        'new',
        target,
        '--path-deps',
        '--no-pub',
      ], checkout: cached);
      expect(refused, 1);
      expect(Directory(target).existsSync(), isFalse);
      expect(why, contains('pub cache'));
      expect(why, contains('--source=git --ref=$commit'));

      // The commit it names is a source `new` takes.
      final (made, _) = await dartisan([
        'new',
        target,
        '--source=git',
        '--ref=$commit',
        '--no-pub',
      ], checkout: cached);
      expect(made, 0);
      expect(pubspec(target), contains('      ref: $commit\n'));
    });

    test('a clone in a directory named git is a source checkout', () async {
      // Without the 40 hex digits of a commit the name is the user's own.
      for (final name in ['daravel', 'daravel-0123abc']) {
        final clone = fakeCheckout(p.join('src', 'git', name));
        final (code, output) = await dartisan([
          'new',
          p.join(root.path, 'blog'),
          '--no-pub',
        ], checkout: clone);
        expect(code, 1);
        expect(output, contains('source checkout'), reason: name);
        expect(output, contains('--path-deps'), reason: name);
      }
      // A commit's name outside a git/ directory: a clone too.
      final renamed = fakeCheckout(p.join('src', 'daravel-$commit'));
      final (_, output) = await dartisan([
        'new',
        p.join(root.path, 'blog'),
        '--no-pub',
      ], checkout: renamed);
      expect(output, contains('source checkout'));
    });

    test('--path-deps names the source: not with --path or --source', () async {
      final repo = fakeCheckout('daravel');
      for (final extra in ['--path=$repo', '--source=git', '--source=pub']) {
        expect(
          () => dartisan([
            'new',
            p.join(root.path, 'blog'),
            '--path-deps',
            extra,
            '--no-pub',
          ], checkout: repo),
          throwsA(isA<UsageException>()),
          reason: extra,
        );
      }
      expect(Directory(p.join(root.path, 'blog')).existsSync(), isFalse);
    });
  });

  test(
    'new --path-deps from this checkout resolves offline and analyzes (e2e)',
    () async {
      final target = p.join(root.path, 'blog');
      expect(
        await GlobalDartisanRunner().execute([
          'new',
          target,
          '--path-deps',
          '--no-pub',
        ]),
        0,
      );
      expect(
        File(p.join(target, 'pubspec.yaml')).readAsStringSync(),
        contains(
          '    path: '
          '${p.join(repoRoot, 'packages', 'daravel').replaceAll(r'\', '/')}\n',
        ),
      );
      Future<ProcessResult> dart(List<String> args) =>
          Process.run(dartExecutable(), args, workingDirectory: target);
      // The workspace's resolution has every hosted package already.
      final get = await dart(['pub', 'get', '--offline']);
      expect(get.exitCode, 0, reason: '${get.stdout}${get.stderr}');
      final analyze = await dart(['analyze', '--fatal-infos']);
      expect(analyze.exitCode, 0, reason: '${analyze.stdout}');
    },
    skip: Platform.environment['DARAVEL_E2E'] == '1'
        ? false
        : 'set DARAVEL_E2E=1 to run (new --path-deps + pub get + analyze)',
    timeout: const Timeout(Duration(minutes: 5)),
  );
}
