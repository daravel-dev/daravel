import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../daravel/test/support/temp_directory.dart';

const _pubspec = '''
name: shop
environment:
  sdk: ^3.14.0

dependencies:
  daravel: ^1.7.0
  daravel_mysql:
    version: ">=1.7.0 <2.0.0"
  http: ^1.2.0

dev_dependencies:
  daravel_test: ^1.7.0
  daravel_lints:
    git:
      url: https://github.com/daravel-dev/daravel.git
      path: packages/daravel_lints
  test: ^1.25.0

dependency_overrides:
  daravel:
    path: ../daravel/packages/daravel
''';

void main() {
  group('rewriteConstraints', () {
    test('sets hosted Daravel packages to ^version, and only those', () {
      final result = rewriteConstraints(_pubspec, '1.9.0');
      expect(result.updated, ['daravel', 'daravel_mysql', 'daravel_test']);
      expect(result.local, ['daravel_lints']);
      expect(result.pubspec, contains('  daravel: ^1.9.0\n'));
      expect(result.pubspec, contains('    version: "^1.9.0"\n'));
      expect(result.pubspec, contains('  daravel_test: ^1.9.0\n'));
      expect(result.pubspec, contains('  http: ^1.2.0\n'));
      expect(result.pubspec, contains('  test: ^1.25.0\n'));
      // git and overrides are untouched.
      expect(result.pubspec, contains('      path: packages/daravel_lints\n'));
      expect(
        result.pubspec,
        endsWith(
          'dependency_overrides:\n  daravel:\n'
          '    path: ../daravel/packages/daravel\n',
        ),
      );
    });

    test('reads the YAML: quoted keys, maps over lines, aliases, comments', () {
      const pubspec =
          'name: app\n'
          'x-session: &session\n'
          '  path: ../session\n'
          'x-pin: &pin 1.28.0\n'
          'dependencies:\n'
          "  'daravel': 1.28.1 # pinned for the demo\n"
          '  daravel_mysql: {"version": "1.28.0"}\n'
          '  daravel_redis: { "path": ../redis, version: 1.28.0 }\n'
          '  daravel_pulse: {version: 1.28.0,\n'
          '    path: ../pulse}\n'
          '  daravel_excel: {hosted: https://pub.dev,\n'
          '    version: 1.28.0}\n'
          '  daravel_session: *session\n'
          '  daravel_test: *pin\n'
          '  daravel_scout: {version: 1.28.0} # local: {path: ../scout}\n'
          '  daravel_s3: ">=1.28.0\n'
          '    <2.0.0"\n';
      final result = rewriteConstraints(pubspec, '1.29.0');
      expect(result.updated, [
        'daravel',
        'daravel_mysql',
        'daravel_excel',
        'daravel_scout',
        'daravel_s3',
      ]);
      expect(result.local, [
        'daravel_redis',
        'daravel_pulse',
        'daravel_session',
        'daravel_test',
      ]);
      // The anchor of an alias is not changed through it.
      expect(result.pubspec, contains('x-pin: &pin 1.28.0\n'));
      expect(
        result.pubspec,
        contains("  'daravel': 1.29.0 # pinned for the demo\n"),
      );
      expect(
        result.pubspec,
        contains('  daravel_mysql: {"version": "1.29.0"}\n'),
      );
      expect(
        result.pubspec,
        contains('  daravel_redis: { "path": ../redis, version: 1.28.0 }\n'),
      );
      expect(result.pubspec, contains('  daravel_pulse: {version: 1.28.0,\n'));
      expect(result.pubspec, contains('    version: 1.29.0}\n'));
      expect(result.pubspec, contains('  daravel_session: *session\n'));
      expect(
        result.pubspec,
        contains('x-session: &session\n  path: ../session\n'),
      );
      expect(
        result.pubspec,
        contains(
          '  daravel_scout: {version: 1.29.0} # local: {path: ../scout}\n',
        ),
      );
      expect(result.pubspec, endsWith('  daravel_s3: "^1.29.0"\n'));
    });

    test('keeps the kind of constraint: an exact pin stays exact (#829)', () {
      const pubspec =
          'name: app\n'
          'dependencies:\n'
          '  daravel: 1.28.1\n'
          '  daravel_mysql: ^1.28.0\n'
          '  daravel_redis: "1.28.0"\n'
          "  daravel_pulse: '^1.28.0'\n"
          '  daravel_excel: {version: 1.28.0}\n'
          '  daravel_scout: ">=1.28.0 <2.0.0"\n'
          '  daravel_s3: any\n'
          '  daravel_lints: ">=1.28.2 <=1.28.2"\n'
          '  daravel_session: "1.28.2"#pin\n'
          '  daravel_horizon: ^9223372036854775807.0.0\n'
          'dev_dependencies:\n'
          '  daravel_test: 1.29.0-rc.3\n';
      final result = rewriteConstraints(pubspec, '1.29.0');
      expect(
        result.pubspec,
        'name: app\n'
        'dependencies:\n'
        '  daravel: 1.29.0\n'
        '  daravel_mysql: ^1.29.0\n'
        '  daravel_redis: "1.29.0"\n'
        "  daravel_pulse: '^1.29.0'\n"
        '  daravel_excel: {version: 1.29.0}\n'
        '  daravel_scout: "^1.29.0"\n'
        '  daravel_s3: ^1.29.0\n'
        '  daravel_lints: "1.29.0"\n'
        '  daravel_session: "1.29.0"#pin\n'
        '  daravel_horizon: ^1.29.0\n'
        'dev_dependencies:\n'
        '  daravel_test: 1.29.0\n',
      );
      expect(result.updated, [
        'daravel',
        'daravel_mysql',
        'daravel_redis',
        'daravel_pulse',
        'daravel_excel',
        'daravel_scout',
        'daravel_s3',
        'daravel_lints',
        'daravel_session',
        'daravel_horizon',
        'daravel_test',
      ]);
    });

    test('keeps the line endings of the file', () {
      const pubspec =
          'name: app\r\ndependencies:\r\n  daravel: ^1.28.1\r\n'
          '  http: ^1.2.0\r\n';
      final result = rewriteConstraints(pubspec, '1.29.0');
      expect(
        result.pubspec,
        'name: app\r\ndependencies:\r\n  daravel: ^1.29.0\r\n'
        '  http: ^1.2.0\r\n',
      );
    });

    test('leaves a pubspec it cannot read as it is', () {
      const broken = 'dependencies:\n  daravel: [\n';
      final result = rewriteConstraints(broken, '1.29.0');
      expect(result.pubspec, broken);
      expect(result.updated, isEmpty);
    });

    test('leaves what it cannot change safely: shared nodes, block scalars, '
        'no constraint', () {
      const pubspec =
          'name: app\n'
          'dependency_overrides: &deps\n'
          '  daravel_scout: 1.28.0\n'
          'dependencies:\n'
          '  daravel: &pin 1.28.0\n'
          '  daravel_mysql: *pin\n'
          '  daravel_redis:\n'
          '    version:\n'
          '  daravel_pulse: >- # pinned for compatibility\n'
          '    1.28.0\n'
          '  daravel_excel:\n'
          '  daravel_s3: ~\n'
          '  daravel_test: 1.28.0\n'
          'dev_dependencies: *deps\n';
      final result = rewriteConstraints(pubspec, '1.29.0');
      expect(result.updated, ['daravel_test']);
      // The shared dev_dependencies are named too, though left as they are.
      expect(result.local, [
        'daravel',
        'daravel_mysql',
        'daravel_pulse',
        'daravel_scout',
      ]);
      expect(
        result.pubspec,
        pubspec.replaceFirst(
          '  daravel_test: 1.28.0',
          '  daravel_test: 1.29.0',
        ),
      );
    });

    test('keeps a byte order mark', () {
      const pubspec = '\uFEFFname: app\ndependencies:\n  daravel: ^1.28.1\n';
      final result = rewriteConstraints(pubspec, '1.29.0');
      expect(
        result.pubspec,
        '\uFEFFname: app\ndependencies:\n  daravel: ^1.29.0\n',
      );
    });

    test('leaves a pubspec without Daravel packages as it is', () {
      const plain = 'name: x\ndependencies:\n  http: ^1.2.0\n';
      final result = rewriteConstraints(plain, '1.9.0');
      expect(result.updated, isEmpty);
      expect(result.pubspec, plain);
    });

    test('knows every package the workspace publishes', () {
      // The packages released together are the published members of the
      // workspace: an application pinning one the list misses keeps its
      // old constraint, and `pub upgrade` cannot resolve the new core.
      final root = p.normalize(p.join(Directory.current.path, '..', '..'));
      final published = <String>{};
      for (final entry in Directory(p.join(root, 'packages')).listSync()) {
        final pubspec = File(p.join(entry.path, 'pubspec.yaml'));
        if (entry is! Directory || !pubspec.existsSync()) {
          continue;
        }
        final text = pubspec.readAsStringSync();
        if (RegExp(r'^publish_to:\s*none', multiLine: true).hasMatch(text)) {
          continue;
        }
        published.add(
          RegExp(r'^name:\s*(\S+)', multiLine: true).firstMatch(text)![1]!,
        );
      }
      expect(published, hasLength(greaterThan(20)));
      expect(daravelPackages.toSet(), published);
      expect(daravelPackages, hasLength(published.length));
    });

    test('sets every released package, also the newer ones', () {
      const pubspec =
          'name: app\ndependencies:\n'
          '  daravel: ^1.28.1\n'
          '  daravel_session: 1.29.0-rc.3\n'
          '  daravel_horizon: ^1.28.0\n'
          '  daravel_reverb_client: ^1.28.0\n';
      final result = rewriteConstraints(pubspec, '1.29.0');
      expect(result.updated, [
        'daravel',
        'daravel_session',
        'daravel_horizon',
        'daravel_reverb_client',
      ]);
      expect(result.pubspec, contains('  daravel_session: 1.29.0\n'));
      expect(result.pubspec, contains('  daravel_reverb_client: ^1.29.0\n'));
    });

    test('leaves inline path and git maps alone, sets an inline version', () {
      const pubspec =
          'name: app\ndependencies:\n'
          '  daravel: ^1.28.1\n'
          '  daravel_session: {path: ../session}\n'
          '  daravel_horizon: { git: https://example.com/h.git }\n'
          '  daravel_mcp: {version: 1.28.0, hosted: https://pub.dev}\n'
          '  daravel_reverb: # the next lines say where from\n'
          '    path: ../reverb\n';
      final result = rewriteConstraints(pubspec, '1.29.0');
      expect(result.updated, ['daravel', 'daravel_mcp']);
      expect(result.local, [
        'daravel_session',
        'daravel_horizon',
        'daravel_reverb',
      ]);
      expect(
        result.pubspec,
        contains('  daravel_session: {path: ../session}\n'),
      );
      expect(
        result.pubspec,
        contains('  daravel_horizon: { git: https://example.com/h.git }\n'),
      );
      expect(
        result.pubspec,
        contains('  daravel_mcp: {version: 1.29.0, hosted: https://pub.dev}\n'),
      );
      expect(
        result.pubspec,
        contains('  daravel_reverb: # the next lines say where from\n'),
      );
    });
  });

  test('lockedVersion reads daravel from pubspec.lock', () {
    const lock = '''
packages:
  args:
    dependency: transitive
    description:
      name: args
    source: hosted
    version: "2.7.0"
  daravel:
    dependency: "direct main"
    description:
      name: daravel
      sha256: abc
      url: "https://pub.dev"
    source: hosted
    version: "1.8.1"
''';
    expect(lockedVersion(lock), '1.8.1');
    // A lockfile written on Windows.
    expect(lockedVersion(lock.replaceAll('\n', '\r\n')), '1.8.1');
    expect(lockedVersion('packages:\n'), isNull);
  });

  group('upgrade', () {
    late Directory project;
    late List<(List<String>, String?)> calls;
    // What pub.dev has, as package@version; null: every one asked for.
    Set<String>? onPubDev;
    Object? pubDevError;
    var pubUpgradeExit = 0;
    late List<String> asked;
    // A pub.dev that never answers.
    var hang = false;
    // Requests in flight at once, and the most seen.
    var inFlight = 0;
    var peak = 0;
    // What `pub upgrade` resolves daravel to, written to pubspec.lock.
    String? resolved;
    // pubspec.lock is not UTF-8 after `pub upgrade`.
    var badLock = false;
    var activateExit = 0;
    // `dart pub upgrade` cannot start.
    var pubUpgradeThrows = false;
    // What the command printed.
    late StringBuffer out;

    Future<int> run(
      List<String> args, {
      Duration checkDeadline = const Duration(seconds: 30),
    }) {
      final runner = CommandRunner<int>('dartisan', 'test')
        ..addCommand(
          UpgradeCommand(
            latest: () async => '1.9.0',
            dart: (args, {workingDirectory}) async {
              calls.add((args, workingDirectory));
              if (args.join(' ') == 'pub upgrade' && pubUpgradeThrows) {
                throw const ProcessException('dart', ['pub', 'upgrade']);
              }
              if (args.join(' ') == 'pub upgrade' && badLock) {
                File(p.join(project.path, 'pubspec.lock'))
                    .writeAsBytesSync([0xff, 0xfe]);
              }
              if (args.join(' ').startsWith('pub global activate')) {
                return activateExit;
              }
              if (args.join(' ') == 'pub upgrade' && resolved != null) {
                File(p.join(project.path, 'pubspec.lock')).writeAsStringSync(
                  'packages:\n  daravel:\n    source: hosted\n'
                  '    version: "$resolved"\n',
                );
              }
              return args.join(' ') == 'pub upgrade' ? pubUpgradeExit : 0;
            },
            published: (package, version) async {
              asked.add('$package@$version');
              inFlight++;
              peak = inFlight > peak ? inFlight : peak;
              try {
                if (hang) {
                  await Completer<void>().future;
                }
                await Future<void>.delayed(const Duration(milliseconds: 5));
                if (pubDevError case final error?) {
                  throw error;
                }
                return onPubDev?.contains('$package@$version') ?? true;
              } finally {
                inFlight--;
              }
            },
            checkDeadline: checkDeadline,
          ),
        );
      return IOOverrides.runZoned(
        () async => await runner.run(args) ?? 0,
        getCurrentDirectory: () => project,
        stdout: () => _Capture(out),
      );
    }

    setUp(() {
      calls = [];
      asked = [];
      onPubDev = null;
      pubDevError = null;
      pubUpgradeExit = 0;
      hang = false;
      inFlight = 0;
      peak = 0;
      resolved = null;
      badLock = false;
      activateExit = 0;
      pubUpgradeThrows = false;
      out = StringBuffer();
      project = Directory.systemTemp.createTempSync('upgrade_test');
      File(p.join(project.path, 'pubspec.yaml')).writeAsStringSync(_pubspec);
      File(p.join(project.path, 'pubspec.lock')).writeAsStringSync(
        'packages:\n  daravel:\n    source: hosted\n    version: "1.7.0"\n',
      );
      Directory(p.join(project.path, 'bootstrap')).createSync();
      File(p.join(project.path, 'bootstrap', 'app.dart'))
          .writeAsStringSync('// app');
    });

    tearDown(() => deleteTempDirectory(project));

    test('--check changes nothing', () async {
      expect(await run(['upgrade', '--check']), 0);
      expect(
        File(p.join(project.path, 'pubspec.yaml')).readAsStringSync(),
        _pubspec,
      );
      expect(calls, isEmpty);
    });

    test(
      'rewrites pubspec.yaml, runs pub upgrade, activates the CLI',
      () async {
        expect(await run(['upgrade']), 0);
        expect(
          File(p.join(project.path, 'pubspec.yaml')).readAsStringSync(),
          contains('  daravel: ^1.9.0'),
        );
        expect(calls.map((c) => c.$1.join(' ')), [
          'pub upgrade',
          'pub global activate dartisan_cli 1.9.0',
        ]);
        expect(p.canonicalize(calls.first.$2!), p.canonicalize(project.path));
      },
    );

    test('says which packages stay pinned, each name once (#829)', () async {
      File(p.join(project.path, 'pubspec.yaml')).writeAsStringSync(
        'name: app\n'
        'dependencies:\n'
        '  daravel: 1.7.0\n'
        '  daravel_mysql: ^1.7.0\n'
        'dev_dependencies:\n'
        '  daravel: 1.7.0\n'
        '  daravel_mysql: 1.7.0\n'
        '  daravel_test: ^1.7.0\n',
      );
      expect(await run(['upgrade', '--no-get', '--no-global']), 0);
      expect(
        File(p.join(project.path, 'pubspec.yaml')).readAsStringSync(),
        'name: app\n'
        'dependencies:\n'
        '  daravel: 1.9.0\n'
        '  daravel_mysql: ^1.9.0\n'
        'dev_dependencies:\n'
        '  daravel: 1.9.0\n'
        '  daravel_mysql: 1.9.0\n'
        '  daravel_test: ^1.9.0\n',
      );
      final lines = out.toString().split('\n');
      expect(
        lines,
        contains('pubspec.yaml: daravel_mysql, daravel_test → ^1.9.0'),
      );
      expect(
        lines,
        contains(
          'pubspec.yaml: daravel, daravel_mysql → 1.9.0 '
          '(pinned exactly, as before)',
        ),
      );
    });

    test(
      'a pinned daravel: nothing changes when the target is missing',
      () async {
        File(p.join(project.path, 'pubspec.yaml'))
            .writeAsStringSync('name: app\ndependencies:\n  daravel: 1.7.0\n');
        onPubDev = {};
        final err = StringBuffer();
        final code = await IOOverrides.runZoned(
          () => run(['upgrade', '--no-global']),
          stderr: () => _Capture(err),
        );
        expect(code, 1);
        expect(
          err.toString(),
          contains('Not on pub.dev at 1.9.0 yet: daravel.'),
        );
        expect(
          File(p.join(project.path, 'pubspec.yaml')).readAsStringSync(),
          'name: app\ndependencies:\n  daravel: 1.7.0\n',
        );
      },
    );

    test(
      'a release not complete yet: try later, not a part of it now',
      () async {
        // `dart pub upgrade daravel` moves the core alone, and a sibling left
        // behind may not compile beside it.
        onPubDev = {};
        final err = StringBuffer();
        final code = await IOOverrides.runZoned(
          () => run(['upgrade', '--no-global']),
          stderr: () => _Capture(err),
        );
        expect(code, 1);
        expect(
          err.toString(),
          allOf(
            contains('try again later. Nothing changed.'),
            isNot(contains('pub upgrade')),
          ),
        );
      },
    );

    test('--to, --no-get and --no-global', () async {
      expect(
        await run(['upgrade', '--to=1.8.1', '--no-get', '--no-global']),
        0,
      );
      expect(
        File(p.join(project.path, 'pubspec.yaml')).readAsStringSync(),
        contains('  daravel: ^1.8.1'),
      );
      expect(calls, isEmpty);
      expect(await run(['upgrade', '--to=latest']), 64);
    });

    String pubspec() =>
        File(p.join(project.path, 'pubspec.yaml')).readAsStringSync();
    String lock() =>
        File(p.join(project.path, 'pubspec.lock')).readAsStringSync();

    group('--to takes the versions pub takes (#830)', () {
      // Build metadata, a release candidate as Daravel names them, both,
      // and a hyphen inside a pre-release identifier.
      for (final version in [
        '1.29.0+build',
        '1.29.0-rc.3',
        '1.29.0-rc.3+build.1',
        '1.29.0-beta-1',
      ]) {
        test('$version is a version', () async {
          expect(
            await run(['upgrade', '--to=$version', '--no-get', '--no-global']),
            0,
          );
          expect(pubspec(), contains('  daravel: ^$version\n'));
          expect(asked, contains('daravel@$version'));
        });
      }

      // `_` is not allowed in an identifier, and none may be empty.
      for (final version in [
        '1.29.0-rc_1',
        '1.29.0-rc..1',
        '1.29.0-rc.',
        '1.29.0-.rc',
        '1.29.0+build_1',
      ]) {
        test('$version is not a version', () async {
          final err = StringBuffer();
          final code = await IOOverrides.runZoned(
            () => run(['upgrade', '--check', '--to=$version']),
            stderr: () => _Capture(err),
          );
          expect(code, 64);
          expect(err.toString(), contains('"$version" is not a version'));
        });
      }

      test('a version that is not one reaches neither pub.dev nor the '
          'pubspec', () async {
        final err = StringBuffer();
        final code = await IOOverrides.runZoned(
          () => run(['upgrade', '--to=1.29.0-rc_1']),
          stderr: () => _Capture(err),
        );
        expect(code, 64);
        expect(asked, isEmpty);
        expect(calls, isEmpty);
        expect(pubspec(), _pubspec);
      });
    });

    test('asks pub.dev for every package it moves, and the CLI', () async {
      expect(await run(['upgrade']), 0);
      // daravel_lints comes from git: not moved, not asked.
      expect(asked.toSet(), {
        'daravel@1.9.0',
        'daravel_mysql@1.9.0',
        'daravel_test@1.9.0',
        'dartisan_cli@1.9.0',
      });
    });

    test('a package not on pub.dev at the target yet changes nothing '
        '(a release half published, as 1.27.1 was for an hour)', () async {
      onPubDev = {'daravel@1.9.0', 'daravel_test@1.9.0', 'dartisan_cli@1.9.0'};
      expect(await run(['upgrade']), 1);
      expect(pubspec(), _pubspec);
      expect(calls, isEmpty, reason: 'no pub upgrade, no global activate');
    });

    test('pub.dev out of reach changes nothing', () async {
      pubDevError = const SocketException('offline');
      expect(await run(['upgrade']), 1);
      expect(pubspec(), _pubspec);
      expect(calls, isEmpty);
    });

    test('a failing pub upgrade puts pubspec.yaml and pubspec.lock back, '
        'and the CLI is not activated', () async {
      final lockBefore = lock();
      pubUpgradeExit = 65;
      expect(await run(['upgrade']), 65);
      expect(pubspec(), _pubspec);
      expect(lock(), lockBefore);
      expect(calls.map((c) => c.$1.join(' ')), ['pub upgrade']);
    });

    test('a pub upgrade that cannot start puts pubspec.yaml back', () async {
      pubUpgradeThrows = true;
      final lockFile = File(p.join(project.path, 'pubspec.lock'));
      final lockBytes = [0xEF, 0xBB, 0xBF, ...lockFile.readAsBytesSync()];
      lockFile.writeAsBytesSync(lockBytes);
      await expectLater(run(['upgrade']), throwsA(isA<ProcessException>()));
      expect(pubspec(), _pubspec);
      // Byte for byte, a byte order mark included.
      expect(lockFile.readAsBytesSync(), lockBytes);
    });

    test('keeps the byte order mark of pubspec.yaml', () async {
      final file = File(p.join(project.path, 'pubspec.yaml'));
      file.writeAsBytesSync([0xEF, 0xBB, 0xBF, ...utf8.encode(_pubspec)]);
      expect(await run(['upgrade']), 0);
      final bytes = file.readAsBytesSync();
      expect(bytes.take(3), [0xEF, 0xBB, 0xBF]);
      expect(
        utf8.decode(bytes.skip(3).toList()),
        contains('  daravel: ^1.9.0'),
      );
      expect(utf8.decode(bytes.skip(3).toList()), isNot(startsWith('\uFEFF')));
    });

    test('--no-global does not ask for dartisan_cli', () async {
      onPubDev = {'daravel@1.9.0', 'daravel_mysql@1.9.0', 'daravel_test@1.9.0'};
      expect(await run(['upgrade', '--no-global']), 0);
      expect(asked, isNot(contains('dartisan_cli@1.9.0')));
      expect(pubspec(), contains('  daravel: ^1.9.0'));
    });

    test('a pub.dev that never answers ends at the deadline, nothing '
        'changed', () async {
      hang = true;
      final watch = Stopwatch()..start();
      expect(
        await run([
          'upgrade',
        ], checkDeadline: const Duration(milliseconds: 200)),
        1,
      );
      expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
      expect(pubspec(), _pubspec);
      expect(calls, isEmpty);
    });

    test('the notes compare the version left with the one pub '
        'resolved', () async {
      File(p.join(project.path, 'test', 'version_test.dart'))
        ..createSync(recursive: true)
        ..writeAsStringSync("expect(daravelVersion, '1.9.0');\n");
      File(p.join(project.path, 'pubspec.lock')).writeAsStringSync(
        'packages:\n  daravel:\n    source: hosted\n    version: "1.9.0"\n',
      );
      // Already on 1.9.0: nothing is left, so no test pins it.
      resolved = '1.9.0';
      expect(await run(['upgrade', '--no-global']), 0);
      expect(out.toString(), isNot(contains('names 1.9.0')));
      // ^1.9.0 resolves to 1.9.2: 1.9.0 is left after all.
      out = StringBuffer();
      resolved = '1.9.2';
      expect(await run(['upgrade', '--no-global']), 0);
      expect(out.toString(), contains('names 1.9.0 beside daravelVersion'));
    });

    test('the notes come also when the lockfile cannot be read after, or '
        'the global CLI fails', () async {
      File(p.join(project.path, 'test', 'version_test.dart'))
        ..createSync(recursive: true)
        ..writeAsStringSync("expect(daravelVersion, '1.7.0');\n");
      badLock = true;
      expect(await run(['upgrade', '--no-global']), 0);
      expect(out.toString(), contains('names 1.7.0 beside daravelVersion'));
      out = StringBuffer();
      badLock = false;
      resolved = '1.9.0';
      activateExit = 3;
      File(p.join(project.path, 'pubspec.lock')).writeAsStringSync(
        'packages:\n  daravel:\n    source: hosted\n    version: "1.7.0"\n',
      );
      expect(await run(['upgrade']), 3);
      expect(out.toString(), contains('names 1.7.0 beside daravelVersion'));
    });

    test('every Daravel package is asked for, at most 8 at once', () async {
      File(p.join(project.path, 'pubspec.yaml')).writeAsStringSync(
        'name: shop\n'
        'environment:\n  sdk: ^3.14.0\n\n'
        'dependencies:\n'
        '${[for (final name in daravelPackages) '  $name: ^1.7.0'].join('\n')}\n',
      );
      expect(await run(['upgrade']), 0);
      expect(asked.toSet(), {
        for (final name in daravelPackages) '$name@1.9.0',
      });
      expect(peak, inInclusiveRange(1, UpgradeCommand.checkBatch));
      expect(
        daravelPackages.length,
        greaterThan(UpgradeCommand.checkBatch),
        reason: 'the batching is exercised',
      );
    });
  });

  group('upgradeNotes', () {
    late Directory project;
    setUp(() => project = Directory.systemTemp.createTempSync('upgrade_notes'));
    tearDown(() => project.deleteSync(recursive: true));

    void write(String path, String text) => File(p.join(project.path, path))
      ..createSync(recursive: true)
      ..writeAsStringSync(text);

    test('a queue delay below 500ms in an .env file, from 1.29 on', () {
      write('.env.example', 'APP_ENV=production\nHTTP_MAX_QUEUE_DELAY=200ms\n');
      write('.env', 'HTTP_MAX_QUEUE_DELAY="500ms"\n');
      write('.env.staging', ' HTTP_MAX_QUEUE_DELAY = 300ms\n');
      write('.env.encrypted', 'HTTP_MAX_QUEUE_DELAY=200ms\n');
      write(
        '.env.local',
        '# HTTP_MAX_QUEUE_DELAY=200ms\nHTTP_MAX_QUEUE_DELAY=off\n',
      );
      final notes = upgradeNotes(project.path, from: '1.28.1', to: '1.29.0');
      expect(notes, hasLength(2));
      expect(notes[0], startsWith('.env.example: HTTP_MAX_QUEUE_DELAY=200ms'));
      expect(notes[1], startsWith('.env.staging: HTTP_MAX_QUEUE_DELAY=300ms'));
      expect(upgradeNotes(project.path, from: '1.27.0', to: '1.28.1'), isEmpty);
    });

    test('a Dart file that names what 1.31 removed, from 1.31 on', () {
      write('bootstrap/auth.dart', '''
final auth = AuthManager(
  config,
  onWarning: print,
);
''');
      write('app/guard.dart', 'AuthScope.state().token = key;\n');
      write('app/rules.dart', 'final d = DistinctRule.distinctKeyDepth;\n');
      write(
        'bin/mcp.dart',
        'final a = [...mcpRefusedCommands, ...mcpProductionRefused];\n',
      );
      write('tool/export.dart', "run('dart', ['daragic:export']);\n");
      write('client/lib/src/runtime.dart', 'typedef Page<T> = ApiPage<T>;\n');
      // Names of the application's own, and files that are not its source.
      write('app/own.dart', '''
session.token = AuthManager(config).guard().name;
PostgresDriver.fromConfig(name, config, onWarning: print);
AuthScope.state().tokenOf('api');
class Page<T> {}
''');
      write('.dart_tool/x.dart', 'mcpRefusedCommands');
      write('build/x.dart', 'mcpRefusedCommands');
      write(
        'pub-cache/hosted/pub.dev/dartisan_cli-1.30.0/lib/x.dart',
        'mcpRefusedCommands',
      );
      write(
        'app/locks.dart',
        "QueueLockKeys.legacyUnique('job', '1');\n"
            "QueueLockKeys.unique('Job', '1');\n",
      );
      write('app/locks_in_use.dart', "QueueLockKeys.unique('Job', '1');\n");
      final expected = [
        allOf(
          startsWith('${p.join('app', 'guard.dart')}: '),
          contains('tokenOf'),
        ),
        startsWith('${p.join('app', 'locks.dart')}: the lock names of 1.27 '),
        startsWith('${p.join('app', 'rules.dart')}: DistinctRule.'),
        allOf(
          startsWith('${p.join('bin', 'mcp.dart')}: mcpRefusedCommands '),
          contains('mcpNeverOffered'),
        ),
        allOf(
          startsWith('${p.join('bin', 'mcp.dart')}: mcpProductionRefused '),
          contains('mcpProductionOnlyInTerminal'),
        ),
        allOf(
          startsWith('${p.join('bootstrap', 'auth.dart')}: may pass '),
          contains('dart fix'),
        ),
        allOf(
          startsWith(p.join('client', 'lib', 'src', 'runtime.dart')),
          contains('ApiPage'),
        ),
        startsWith('${p.join('tool', 'export.dart')}: `dartisan daragic:'),
      ];
      for (final to in ['1.31.0', '1.31.0-rc.1', '1.32.4']) {
        expect(
          upgradeNotes(project.path, from: '1.30.0', to: to),
          expected,
          reason: to,
        );
      }
      expect(upgradeNotes(project.path, to: '1.31.0'), expected);
      // Only the move that crosses 1.31 reads the project.
      for (final (from, to) in [
        ('1.29.0', '1.30.0'),
        ('1.31.0-rc.1', '1.31.0'),
        ('1.31.0', '1.32.0'),
      ]) {
        expect(
          upgradeNotes(project.path, from: from, to: to),
          isEmpty,
          reason: '$from to $to',
        );
      }
    });

    test('the files that register singletons, from 1.33 on', () {
      write('bootstrap/app.dart', 'c.singleton((c) => Reports(c()));\n');
      write('lib/app/billing.dart', 'c.singleton<Billing>(Billing.new);\n');
      write('lib/app/words.dart', '// A singleton is one for all.\n');
      write('test/app_test.dart', 'c.singleton((_) => Fake());\n');
      for (final from in ['1.31.0', '1.32.4', null]) {
        final notes = upgradeNotes(project.path, from: from, to: '1.33.0');
        expect(
          notes,
          contains(
            allOf(
              startsWith(
                '${p.join('bootstrap', 'app.dart')}, '
                '${p.join('lib', 'app', 'billing.dart')}: ',
              ),
              contains('dartisan doctor'),
              isNot(contains('_test')),
            ),
          ),
          reason: '$from',
        );
      }
      for (final (from, to) in [('1.31.0', '1.32.0'), ('1.33.0', '1.33.1')]) {
        expect(upgradeNotes(project.path, from: from, to: to), isEmpty);
      }
    });

    test('the files whose SQL may end a transaction, from 1.34 on', () {
      final ends = {
        'back.dart': "DB.statement('ROLLBACK');",
        'chain.dart': 'DB.statement("rollback and chain");',
        'abort.dart': "tx.execute('Abort;');",
        'commit.dart': "DB.unprepared('UPDATE a SET b = 1; COMMIT');",
        'end.dart': "DB.statement('END');",
        'end_work.dart': "DB.statement('END TRANSACTION');",
        'lines.dart': "DB.unprepared('''\n  DELETE FROM a;\n  COMMIT;\n''');",
        'procedure.dart': "DB.statement('CALL close_month(?)', [m]);",
        'schema.dart': "DB.statement('call app.close_month;');",
        'stored.dart': "DB.unprepared('EXECUTE stmt USING @a');",
        'text.dart': "DB.statement(\"EXECUTE IMMEDIATE 'COMMIT'\");",
      };
      for (final MapEntry(key: name, value: text) in ends.entries) {
        write('lib/$name', '$text\n');
      }
      // Names, words and SQL that ends nothing.
      write('lib/other.dart', '''
// COMMIT; or ROLLBACK, by hand
final commit = json['commit'], end = json['end'];
final range = {'commit': sha, 'end': end, 'abort' : abort};
db.commit();
const words = ['start', 'end'];
print('Commit the change, call support, execute it');
DB.statement('ROLLBACK TO SAVEPOINT before');
DB.statement('ROLLBACK WORK TO before');
DB.select("SELECT CASE WHEN a THEN 'x' ELSE 'y' END FROM b");
DB.statement('CREATE TRIGGER t BEFORE INSERT ON a EXECUTE FUNCTION f()');
return end;
''');
      write('database/migrations/2026_trigger.dart', "r'''\nBEGIN\nEND;\n''';");
      write('test/a_test.dart', "DB.statement('ROLLBACK');\n");
      for (final from in ['1.32.0', '1.33.1', null]) {
        final notes = upgradeNotes(project.path, from: from, to: '1.34.0');
        final note = notes.singleWhere((n) => n.contains('ROLLBACK'));
        final (files, text) = switch (note.split(': ')) {
          [final files, ...final rest] => (files, rest.join(': ')),
          _ => fail(note),
        };
        expect(files.split(', '), [
          for (final name in ends.keys.toList()..sort()) p.join('lib', name),
        ], reason: '$from');
        expect(
          text,
          allOf(contains('DB.transaction'), contains('StateError')),
          reason: '$from',
        );
      }
      for (final (from, to) in [('1.32.0', '1.33.1'), ('1.34.0', '1.34.1')]) {
        expect(
          upgradeNotes(project.path, from: from, to: to),
          isNot(contains(contains('ROLLBACK'))),
          reason: '$from to $to',
        );
      }
    });

    test('truncate() without cascade, and the keys that a migration did not '
        'make, from 1.37 on', () {
      write('lib/clear.dart', "await DB.table('users').truncate();\n");
      write('database/seeders/users.dart', 'User.query().truncate( );\n');
      write('lib/all.dart', "DB.table('users').truncate(cascade: true);\n");
      write('lib/sink.dart', 'await file.truncate(0);\n');
      write('test/a_test.dart', "await DB.table('users').truncate();\n");
      const migrations = 'database/migrations';
      final passedOver = {
        '1_unique.dart': "t.string('email').unique().change();",
        '2_index.dart': "t.string('a', length: 9).index().nullable().change();",
        '3_lines.dart': "t.string('email')\n    .unique()\n    .change();",
        '4_primary.dart':
            "schema.table('role_user', (t) {\n  t.primary(['a', 'b']);\n});",
      };
      for (final MapEntry(key: name, value: text) in passedOver.entries) {
        write('$migrations/$name', '$text\n');
      }
      // Made as they are written, or no key at all.
      write('$migrations/5_create.dart', '''
await schema.table('a', (t) => t.string('b').nullable().change());
await schema.create('role_user', (t) {
  t.string('email').unique();
  t.string('name').change();
  t.primary(['a', 'b']);
});
''');
      String of(String path) => p.joinAll(path.split('/'));
      for (final from in ['1.35.0', '1.36.1', null]) {
        final notes = upgradeNotes(project.path, from: from, to: '1.37.0');
        expect(
          notes,
          unorderedEquals([
            allOf(
              startsWith(
                '${of('database/seeders/users.dart')}, '
                '${of('lib/clear.dart')}: ',
              ),
              contains('truncate(cascade: true)'),
            ),
            allOf(
              startsWith(
                '${[for (final name in passedOver.keys) of('$migrations/$name')].join(', ')}: ',
              ),
              contains('dartisan schema:diff'),
            ),
          ]),
          reason: '$from',
        );
      }
      for (final (from, to) in [('1.35.0', '1.36.1'), ('1.37.0', '1.37.1')]) {
        expect(upgradeNotes(project.path, from: from, to: to), isEmpty);
      }
    });

    String of(String path) => p.joinAll(path.split('/'));

    test('scripts with `migrate:rollback --step`, from 1.37 on', () {
      write('deploy.sh', 'bin/dartisan migrate:rollback --force --step=2\n');
      write(
        'Makefile',
        'back:\n\tdart run bin/dartisan.dart migrate:rollback\n',
      );
      final notes = upgradeNotes(project.path, from: '1.36.1', to: '1.37.0');
      expect(notes, [allOf(startsWith('deploy.sh: '), contains('migrations'))]);
      expect(upgradeNotes(project.path, from: '1.37.0', to: '1.37.1'), isEmpty);
    });

    test('queued mailables that name their queue or connection, from 1.38 '
        'on', () {
      write('lib/mail/invoice.dart', '''
final class InvoiceMail extends Mailable with ShouldQueue {
  @override
  String? get queue => 'mail';
}
''');
      write('lib/mail/receipt.dart', '''
final class ReceiptMail extends ShopMail
    with Counted, ShouldQueue {
  ReceiptMail(this.connection);
  @override
  final String? connection;
}
''');
      // None of its own; a notification, which goes by them already; and one
      // that is not queued.
      write('lib/mail/others.dart', '''
final class PlainMail extends Mailable with ShouldQueue {
  String get subject => 'queue';
}

final class Paid extends Notification with ShouldQueue {
  @override
  String? get queue => 'mail';
}

final class Report {
  String? get queue => 'mail';
}
''');
      for (final (index, field) in [
        "final queue = 'mail';",
        "var queue = 'mail';",
        "String? queue = 'mail';",
        "late final queue = 'mail';",
        'late String connection;',
        "final QueueName queue = QueueName('mail');",
        "@override final queue = 'mail';",
        'final delay = const Duration(minutes: 1);',
      ].indexed) {
        final text =
            'class Mail$index extends Mailable with ShouldQueue {\n'
            '  $field\n'
            '}\n';
        write('lib/mail/field.dart', text);
        expect(
          upgradeNotes(project.path, from: '1.37.2', to: '1.38.0').single,
          startsWith('${of('lib/mail/field.dart')}, '),
          reason: field,
        );
      }
      // Of a method, and of the class: not what the mail is queued by.
      write('lib/mail/field.dart', '''
class PlainMail extends Mailable with ShouldQueue {
  static const queue = 'mail';
  Content content() {
    final queue = 'none';
    return Content(queue);
  }
}
''');
      write(
        'test/mail_test.dart',
        'final class A extends Mailable with ShouldQueue {\n'
            "  String? get queue => 'a';\n}\n",
      );
      for (final from in ['1.36.1', '1.37.2', null]) {
        expect(upgradeNotes(project.path, from: from, to: '1.38.0'), [
          allOf(
            startsWith(
              '${of('lib/mail/invoice.dart')}, '
              '${of('lib/mail/receipt.dart')}: ',
            ),
            contains('queue:work --queue='),
          ),
        ], reason: '$from');
      }
      for (final (from, to) in [('1.36.0', '1.37.2'), ('1.38.0', '1.38.1')]) {
        expect(upgradeNotes(project.path, from: from, to: to), isEmpty);
      }
    });

    test('what runs `dartisan down`, from 1.38 on', () {
      write('deploy.sh', '#!/bin/sh\n./dartisan down --retry=60\n');
      write(
        '.github/workflows/deploy.yml',
        'run: |\n  dart run bin/dartisan.dart down\n',
      );
      write('bootstrap/schedule.dart', "schedule.command('down').daily();\n");
      // Something else.
      write('notes.sh', '# dartisan downloads nothing\ndocker compose down\n');
      write('.git/hooks/post-merge.sh', 'dartisan down\n');
      expect(upgradeNotes(project.path, from: '1.37.0', to: '1.38.0'), [
        allOf(
          startsWith(
            '${of('.github/workflows/deploy.yml')}, '
            '${of('bootstrap/schedule.dart')}, deploy.sh: ',
          ),
          contains('queue:work --force'),
          contains('evenInMaintenanceMode()'),
        ),
      ]);
    });

    test('where a server with a launcher is set up, from 1.38 on', () {
      write('.env.example', 'APP_ENV=local\nAPP_PROCESSES=4\n');
      write('.env', '# APP_PROCESSES=4\nAPP_PROCESSES=1\nSERVER_SWAP=false\n');
      write('deploy/api.service', '[Service]\nEnvironment=SERVER_SWAP=true\n');
      write('k8s/api.yaml', 'env:\n  - name: APP_PROCESSES\n    value: "2"\n');
      write('Dockerfile', 'CMD ["bin/dartisan", "serve", "--processes=2"]\n');
      expect(upgradeNotes(project.path, from: '1.37.0', to: '1.38.0'), [
        allOf(
          startsWith(
            '.env.example, Dockerfile, ${of('deploy/api.service')}, '
            '${of('k8s/api.yaml')}: ',
          ),
          contains('serve:swap'),
        ),
      ]);
    });

    test('a long stretch of empty lines is read once for that', () {
      write('deploy.sh', '${'\n' * 100000}# APP_PROCESSES=4\n');
      write('start.sh', '\n\n  \n\tAPP_PROCESSES=4 bin/server\n');
      final watch = Stopwatch()..start();
      expect(upgradeNotes(project.path, from: '1.37.0', to: '1.38.0'), [
        startsWith('start.sh: a server with APP_PROCESSES'),
      ]);
      // Read once for each of its lines, it took two and a half minutes.
      expect(watch.elapsed, lessThan(const Duration(seconds: 30)));
    });

    test('an .env that is a link to a shared one is read for that', () {
      final outside = Directory.systemTemp.createTempSync('upgrade_shared');
      addTearDown(() => outside.deleteSync(recursive: true));
      File(p.join(outside.path, 'app.env'))
          .writeAsStringSync('APP_PROCESSES=4\n');
      File(p.join(outside.path, 'deploy.sh'))
          .writeAsStringSync('dartisan down\n');
      try {
        Link(p.join(project.path, '.env'))
            .createSync(p.join(outside.path, 'app.env'));
      } on FileSystemException {
        // Windows without the privilege to create links.
        markTestSkipped('links cannot be created here');
        return;
      }
      // Any other link is not followed.
      Link(p.join(project.path, 'deploy.sh'))
          .createSync(p.join(outside.path, 'deploy.sh'));
      expect(upgradeNotes(project.path, from: '1.37.0', to: '1.38.0'), [
        startsWith('.env: a server with APP_PROCESSES'),
      ]);
    });

    test('a version too large for an int still gets the notes', () {
      write('.env', 'HTTP_MAX_QUEUE_DELAY=200ms\n');
      expect(
        upgradeNotes(
          project.path,
          from: '1.28.1',
          to: '99999999999999999999.0.0',
        ),
        contains(startsWith('.env: HTTP_MAX_QUEUE_DELAY=200ms ')),
      );
    });

    test('an .env file is read as dotenv reads it: the last value '
        'counts', () {
      write('.env', 'export HTTP_MAX_QUEUE_DELAY="200ms"\n');
      write('.env.a', 'HTTP_MAX_QUEUE_DELAY=300ms # tuned\n');
      write('.env.b', 'HTTP_MAX_QUEUE_DELAY=100ms\nHTTP_MAX_QUEUE_DELAY=off\n');
      write(
        '.env.c',
        'HTTP_MAX_QUEUE_DELAY=100ms\nHTTP_MAX_QUEUE_DELAY=400ms\n',
      );
      // Not an .env file of the application.
      write('.envrc', 'HTTP_MAX_QUEUE_DELAY=100ms\n');
      expect(upgradeNotes(project.path, from: '1.28.1', to: '1.29.0'), [
        startsWith('.env: HTTP_MAX_QUEUE_DELAY=200ms '),
        startsWith('.env.a: HTTP_MAX_QUEUE_DELAY=300ms '),
        startsWith('.env.c: HTTP_MAX_QUEUE_DELAY=400ms '),
      ]);
    });

    test('the environment of the process counts as the application reads '
        'it: before an .env file, over what .env defines', () {
      write('.env', 'DELAY=600ms\nOWN=\${UNSET}\n');
      write('.env.production', 'HTTP_MAX_QUEUE_DELAY=\${DELAY}\n');
      write('.env.staging', 'HTTP_MAX_QUEUE_DELAY=\${FROM_SHELL}\n');
      expect(
        upgradeNotes(
          project.path,
          from: '1.28.1',
          to: '1.29.0',
          environment: const {'DELAY': '200ms', 'FROM_SHELL': '300ms'},
        ),
        [
          startsWith('.env.production: HTTP_MAX_QUEUE_DELAY=200ms '),
          startsWith('.env.staging: HTTP_MAX_QUEUE_DELAY=300ms '),
        ],
      );
      write('.env', 'HTTP_MAX_QUEUE_DELAY=\${FROM_SHELL}\n');
      expect(
        upgradeNotes(
          project.path,
          from: '1.28.1',
          to: '1.29.0',
          environment: const {'FROM_SHELL': '100ms'},
        ),
        contains(startsWith('.env: HTTP_MAX_QUEUE_DELAY=100ms ')),
      );
      // What .env defines from the process, read by another file.
      write('.env', 'DELAY=\${FROM_SHELL}\n');
      expect(
        upgradeNotes(
          project.path,
          from: '1.28.1',
          to: '1.29.0',
          environment: const {'FROM_SHELL': '100ms'},
        ),
        contains(startsWith('.env.production: HTTP_MAX_QUEUE_DELAY=100ms ')),
      );
    });

    test('an .env.* file reads what .env defines, as the application '
        'does', () {
      write('.env', 'DELAY=200ms\n');
      write(
        '.env.production',
        r'HTTP_MAX_QUEUE_DELAY=${DELAY}'
            '\n',
      );
      expect(upgradeNotes(project.path, from: '1.28.1', to: '1.29.0'), [
        startsWith('.env.production: HTTP_MAX_QUEUE_DELAY=200ms '),
      ]);
    });

    test('a test directory it cannot list leaves the others read', () {
      write('test/a_test.dart', "expect(daravelVersion, '1.28.1');\n");
      write('test/locked/b_test.dart', "expect(daravelVersion, '1.28.1');\n");
      final locked = p.join(project.path, 'test', 'locked');
      final mode = Process.runSync('chmod', ['000', locked]);
      addTearDown(() => Process.runSync('chmod', ['755', locked]));
      if (mode.exitCode != 0 ||
          Directory(locked).statSync().modeString() != '---------' ||
          _canList(locked)) {
        markTestSkipped('this user can list any directory');
        return;
      }
      expect(upgradeNotes(project.path, from: '1.28.1', to: '1.29.0'), [
        startsWith('${p.join('test', 'a_test.dart')}: names 1.28.1'),
      ]);
    }, testOn: '!windows');

    test('a file it cannot read or parse is skipped, the rest still '
        'counts', () {
      write('.env', 'HTTP_MAX_QUEUE_DELAY=200ms\n');
      write('.env.big', 'HTTP_MAX_QUEUE_DELAY=99999999999999999999999ms\n');
      File(p.join(project.path, '.env.bytes')).writeAsBytesSync([
        ...'HTTP_MAX_QUEUE_DELAY=1'.codeUnits,
        0xff,
        0xfe,
        ...'ms\n'.codeUnits,
      ]);
      write('test/a_test.dart', "expect(daravelVersion, '1.28.1');\n");
      File(p.join(project.path, 'test', 'bytes_test.dart'))
          .writeAsBytesSync([0xff, 0xfe, 0x27]);
      expect(upgradeNotes(project.path, from: '1.28.1', to: '1.29.0'), [
        startsWith('.env: HTTP_MAX_QUEUE_DELAY=200ms '),
        startsWith('${p.join('test', 'a_test.dart')}: names 1.28.1'),
      ]);
    });

    test('links out of the project are not followed', () {
      final outside = Directory.systemTemp.createTempSync('upgrade_outside');
      addTearDown(() => outside.deleteSync(recursive: true));
      File(p.join(outside.path, 'pin_test.dart'))
          .writeAsStringSync("expect(daravelVersion, '1.28.1');\n");
      Directory(p.join(project.path, 'test')).createSync();
      try {
        Link(p.join(project.path, 'test', 'shared')).createSync(outside.path);
      } on FileSystemException {
        // Windows without the privilege to create links.
        markTestSkipped('links cannot be created here');
        return;
      }
      expect(upgradeNotes(project.path, from: '1.28.1', to: '1.29.0'), isEmpty);
      // A test/ that is itself a link is not read either.
      Directory(p.join(project.path, 'test')).deleteSync(recursive: true);
      Link(p.join(project.path, 'test')).createSync(outside.path);
      expect(upgradeNotes(project.path, from: '1.28.1', to: '1.29.0'), isEmpty);
      // A deploy may link .env to a shared copy: that one is read.
      File(p.join(outside.path, 'shared.env'))
          .writeAsStringSync('HTTP_MAX_QUEUE_DELAY=200ms\n');
      Link(p.join(project.path, '.env'))
          .createSync(p.join(outside.path, 'shared.env'));
      expect(upgradeNotes(project.path, from: '1.28.1', to: '1.29.0'), [
        startsWith('.env: HTTP_MAX_QUEUE_DELAY=200ms '),
      ]);
    });

    test('a named pipe among the tests is not read', () async {
      write(
        'test/feature/version_test.dart',
        "expect(daravelVersion, '1.28.1');\n",
      );
      final fifo = p.join(project.path, 'test', 'pipe_test.dart');
      final made = await Process.run('mkfifo', [fifo]);
      if (made.exitCode != 0) {
        markTestSkipped('mkfifo is not available: ${made.stderr}');
        return;
      }
      expect(upgradeNotes(project.path, from: '1.28.1', to: '1.29.0'), [
        startsWith(
          '${p.join('test', 'feature', 'version_test.dart')}: names 1.28.1',
        ),
      ]);
    }, testOn: '!windows');

    test('a test that pins the version it leaves', () {
      write(
        'test/feature/version_test.dart',
        "expect(daravelVersion, '1.28.1');\n",
      );
      write('test/other_test.dart', "const x = '1.28.1'; // not the version\n");
      // The version it checks is not the one left.
      write(
        'test/feature/later_test.dart',
        "expect(daravelVersion, isNot('1.27.0'));\n",
      );
      write('lib/a.dart', "expect(daravelVersion, '1.28.1');\n");
      expect(upgradeNotes(project.path, from: '1.28.1', to: '1.29.0'), [
        startsWith(
          '${p.join('test', 'feature', 'version_test.dart')}: names 1.28.1',
        ),
      ]);
      expect(upgradeNotes(project.path, from: null, to: '1.29.0'), isEmpty);
      // Nothing is left when the version does not change.
      expect(upgradeNotes(project.path, from: '1.28.1', to: '1.28.1'), isEmpty);
    });
  });

  test('upgrade and self-update are not delegated to the project CLI', () {
    bool delegates(List<String> args) =>
        GlobalDartisanRunner.delegates(args, inProject: true);
    expect(delegates(['upgrade']), isFalse);
    expect(delegates(['self-update']), isFalse);
    expect(delegates(['help', 'upgrade']), isFalse);
    expect(delegates(['new', 'blog']), isFalse);
    expect(delegates(['migrate']), isTrue);
    expect(delegates([]), isTrue);
  });
}

/// A stdout that keeps what is written in [_buffer].
final class _Capture implements Stdout {
  _Capture(this._buffer);
  final StringBuffer _buffer;
  @override
  void write(Object? object) => _buffer.write(object);
  @override
  void writeln([Object? object = '']) => _buffer.writeln(object);
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

/// Whether this user can list [path] (root can list any directory).
bool _canList(String path) {
  try {
    Directory(path).listSync();
    return true;
  } on FileSystemException {
    return false;
  }
}
