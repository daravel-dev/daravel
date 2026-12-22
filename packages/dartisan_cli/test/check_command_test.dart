import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:daravel/daravel.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:dartisan_cli/src/lint_fix_command.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'support/workspace_package_config.dart';

/// `dartisan check`: its steps in order, what each finds, what it skips and
/// why, and the exit code. `dart` itself is a stand-in here ([_Dart]); the
/// lint, request:sync and names:sync steps are the commands' own code.
void main() {
  late Directory root;
  late _Dart dart;

  File file(String path) => File(p.join(root.path, path));
  void write(String path, String content) => file(path)
    ..createSync(recursive: true)
    ..writeAsStringSync(content);

  setUp(() {
    root = Directory.systemTemp.createTempSync('dartisan_check');
    write('pubspec.yaml', 'name: demo\n');
    Directory(p.join(root.path, 'bootstrap')).createSync();
    dart = _Dart();
  });
  tearDown(() => root.deleteSync(recursive: true));

  Future<(int, String)> check(
    List<String> args, {
    void Function(Router router)? routes,
  }) async {
    // ignore: close_sinks (stdout of the zone, never opened)
    final out = _Capture();
    final runner = CommandRunner<int>('dartisan', 'test')
      ..addCommand(
        CheckCommand(
          createApp: () =>
              Application.configure(basePath: root.path)
                  .withEnv(const {'APP_ENV': 'testing'})
                  .withRouting(api: routes ?? (_) {})
                  .create(),
          dart: dart.run,
        ),
      );
    final code = await IOOverrides.runZoned(
      () => runner.run(['check', ...args]),
      getCurrentDirectory: () => root,
      stdout: () => out,
      stderr: () => out,
    );
    return (code!, out.buffer.toString());
  }

  Future<(int, Map<String, Map<String, Object?>>)> checkJson([
    List<String> args = const [],
    void Function(Router router)? routes,
  ]) async {
    final (code, output) = await check(['--json', ...args], routes: routes);
    final document = jsonDecode(output) as Map<String, Object?>;
    expect(document['passed'], code == 0);
    return (
      code,
      {
        for (final step
            in (document['steps']! as List).cast<Map<String, Object?>>())
          step['step']! as String: step,
      },
    );
  }

  List<Map<String, Object?>> findings(Map<String, Object?>? step) =>
      (step!['findings']! as List).cast<Map<String, Object?>>();

  test(
    'a project without the parts names each step it skips, and passes',
    () async {
      final (code, steps) = await checkJson();
      expect(code, 0);
      expect(steps.keys, [
        'request:sync',
        'model:sync',
        'lint',
        'format',
        'analyze',
        'names:sync',
        'test',
      ]);
      expect(
        {for (final s in steps.entries) s.key: s.value['status']},
        {
          'request:sync': 'skipped',
          'model:sync': 'skipped',
          'lint': 'passed',
          'format': 'passed',
          'analyze': 'passed',
          'names:sync': 'skipped',
          'test': 'skipped',
        },
      );
      expect(steps['request:sync']!['note'], 'no form requests');
      expect(steps['model:sync']!['note'], 'no models');
      expect(steps['names:sync']!['note'], startsWith('no lib/app/names.dart'));
      expect(steps['test']!['note'], 'no test directory');
      for (final step in steps.values) {
        expect(step['durationMs'], isA<int>());
        expect(step['findings'], isEmpty);
      }
    },
  );

  test('passing steps are one line each, without their output', () async {
    write('test/a_test.dart', '');
    dart.on('test', output: 'noise of the tests');
    final (code, output) = await check([]);
    expect(code, 0);
    expect(output, isNot(contains('noise')));
    expect(output, matches(RegExp(r'^format +passed +\d', multiLine: true)));
    expect(
      output,
      matches(RegExp(r'^model:sync +skipped +no models$', multiLine: true)),
    );
    expect(output.trimRight(), endsWith('Check passed.'));
  });

  test('format: each file, and the command that formats', () async {
    dart.on(
      'format',
      code: 1,
      output: 'Changed lib/a.dart\nChanged bin/b.dart\nFormatted 2 files.\n',
    );
    final (code, steps) = await checkJson();
    expect(code, 1);
    expect(steps['format']!['status'], 'failed');
    expect(findings(steps['format']), [
      {
        'file': 'lib/a.dart',
        'line': null,
        'message': 'not formatted',
        'fix': 'dart format .',
      },
      {
        'file': 'bin/b.dart',
        'line': null,
        'message': 'not formatted',
        'fix': 'dart format .',
      },
    ]);
    expect(dart.calls.first, [
      'format',
      '--output=none',
      '--set-exit-if-changed',
      '.',
    ]);
  });

  test(
    'analyze: file, line and message, and dart fix where it has one',
    () async {
      dart
        ..on(
          'analyze',
          code: 2,
          output: jsonEncode({
            'version': 1,
            'diagnostics': [
              _diagnostic(root, 'lib/a.dart', 3, 'unused_import', 'WARNING'),
              _diagnostic(root, 'lib/a.dart', 9, 'no_fix_for_it', 'INFO'),
            ],
          }),
        )
        ..on(
          'fix',
          output:
              'Computing fixes in demo (dry run)...\n\n1 proposed fix in 1 '
              'file.\n\nlib/a.dart\n  unused_import - 1 fix\n',
        );
      write('test/a_test.dart', '');
      final (code, steps) = await checkJson();
      expect(code, 1);
      expect(findings(steps['analyze']), [
        {
          'file': 'lib/a.dart',
          'line': 3,
          'message': 'About unused_import. (unused_import)',
          'fix': 'dart fix --apply --code=unused_import',
        },
        {
          'file': 'lib/a.dart',
          'line': 9,
          'message': 'About no_fix_for_it. (no_fix_for_it)',
          'fix': null,
        },
      ]);
      // Warnings still compile, so the tests ran.
      expect(steps['test']!['status'], 'passed');
    },
  );

  test('a compile error skips what needs the code to compile', () async {
    dart.on(
      'analyze',
      code: 3,
      output: jsonEncode({
        'version': 1,
        'diagnostics': [
          _diagnostic(root, 'lib/a.dart', 1, 'undefined_method', 'ERROR'),
        ],
      }),
    );
    write('test/a_test.dart', '');
    write('lib/app/names.dart', '');
    final (code, steps) = await checkJson();
    expect(code, 1);
    for (final step in ['names:sync', 'test']) {
      expect(steps[step]!['status'], 'skipped');
      expect(steps[step]!['note'], 'the code does not compile (analyze)');
    }
    expect(dart.calls.where((c) => c.first == 'test'), isEmpty);
  });

  test('a tool that fails without a report shows what it said', () async {
    dart.on('analyze', code: 64, output: 'no such option', error: 'usage');
    final (code, steps) = await checkJson();
    expect(code, 1);
    final finding = findings(steps['analyze']).single;
    expect(finding['file'], isNull);
    expect(
      finding['message'],
      allOf(contains('no such option'), contains('usage')),
    );
  });

  test('lint: the rule in the message, --fix where the rule has one', () async {
    write(
      'analysis_options.yaml',
      'daravel_lints:\n  diagnostics:\n    string_validation_rule: true\n',
    );
    write('lib/app/a.dart', '''
import 'package:daravel/daravel.dart';

Future<Object?> f(Request request) =>
    request.validate({'email': 'required|email'});
void g() => print('x');
''');
    final (code, steps) = await checkJson();
    expect(code, 1);
    final found = {for (final f in findings(steps['lint'])) f['line']: f};
    expect(found[4]!['file'], 'lib/app/a.dart');
    expect(found[4]!['message'], endsWith('(string_validation_rule)'));
    expect(found[4]!['fix'], 'dartisan lint --fix');
    expect(found[5]!['message'], endsWith('(no_print_in_app)'));
    expect(found[5]!['fix'], isNull);
  });

  group('request:sync', () {
    const request = '''
import 'package:daravel/daravel.dart';

final class StorePostRequest extends FormRequest<StorePostRequestInput> {
  const StorePostRequest();

  static const title = Field<String>('title');

  @override
  Map<String, Object> rules(Request request) => {title: 'required'};
}
''';

    test('names the file and the command', () async {
      write('lib/app/http/requests/store_post_request.dart', request);
      final (code, steps) = await checkJson();
      expect(code, 1);
      expect(findings(steps['request:sync']), [
        {
          'file': 'lib/app/http/requests/store_post_request.dart',
          'line': null,
          'message': 'the typed input is out of date',
          'fix': 'dartisan request:sync',
        },
      ]);
      expect(
        file('lib/app/http/requests/store_post_request.dart')
            .readAsStringSync(),
        request,
      );
    });

    test('--fix writes it, says so and passes', () async {
      write('lib/app/http/requests/store_post_request.dart', request);
      final (code, steps) = await checkJson(['--fix', '--force']);
      expect(code, 0);
      expect(steps['request:sync']!['status'], 'passed');
      expect(steps['request:sync']!['fixed'], isTrue);
      expect(steps['format']!.containsKey('fixed'), isFalse);
      expect(
        file('lib/app/http/requests/store_post_request.dart')
            .readAsStringSync(),
        contains('extension type const StorePostRequestInput'),
      );
    });
  });

  group('model:sync', () {
    setUp(
      () => write('lib/app/models/post.dart', '''
import 'package:daravel/daravel.dart';

final class Post extends Model {
  static final ModelDefinition<Post> definition = ModelDefinition<Post>(
    table: 'posts',
    factory: Post.new,
  );

  @override
  ModelDefinition<Post> get modelDefinition => Post.definition;

  // <dartisan:accessors>
  // </dartisan:accessors>
}
'''),
    );

    test('a stale model by its file', () async {
      dart.on(
        'run',
        code: 1,
        output: 'Post: out of date; run dartisan model:sync.\n',
      );
      final (code, steps) = await checkJson();
      expect(code, 1);
      expect(findings(steps['model:sync']), [
        {
          'file': 'lib/app/models/post.dart',
          'line': null,
          'message': 'Post is out of date with the database schema',
          'fix': 'dartisan model:sync',
        },
      ]);
      expect(dart.calls.first.last, '--check');
    });

    group('compared by model:sync itself', () {
      setUp(() {
        write(
          '.env',
          'APP_ENV=testing\nDB_CONNECTION=sqlite\n'
              'DB_DATABASE=${p.join(root.path, 'database.sqlite')}\n',
        );
        dart.modelSync = true;
      });

      Future<void> migrate(List<String> tables) async {
        final app = Application.configure(basePath: root.path)
            .withLogLevel(LogLevel.critical)
            .create();
        await app.boot();
        await app.run(() async {
          for (final table in tables) {
            await Schema.create(table, (t) => t.id());
          }
        });
        await app.shutdown();
      }

      void model(String className, String table, {String more = ''}) {
        final post = file('lib/app/models/post.dart').readAsStringSync();
        write(
          'lib/app/models/${className.toLowerCase()}.dart',
          post
              .replaceAll('Post', className)
              .replaceAll("table: 'posts',", "table: '$table',$more"),
        );
      }

      test(
        'a project that is not migrated: skipped, with the way out',
        () async {
          model('User', 'users');
          final (code, steps) = await checkJson();
          expect(dart.modelSyncCode, 1, reason: 'model:sync itself fails');
          expect(code, 0);
          expect(steps['model:sync']!['status'], 'skipped');
          expect(
            steps['model:sync']!['note'],
            'the database has no table of the models; run dartisan migrate',
          );
          expect(steps['model:sync']!['findings'], isEmpty);
        },
      );

      const postHasNoTable = {
        'file': 'lib/app/models/post.dart',
        'line': null,
        'message':
            'Post: table [posts] does not exist; run dartisan migrate, or '
            'check `table:`',
        'fix': null,
      };

      test('one model without a table fails, beside one that has its '
          'table', () async {
        await migrate(['users']);
        model('User', 'users');
        final (code, steps) = await checkJson();
        expect(code, 1);
        expect(steps['model:sync']!['status'], 'failed');
        expect(findings(steps['model:sync']), [
          {
            'file': 'lib/app/models/user.dart',
            'line': null,
            'message': 'User is out of date with the database schema',
            'fix': 'dartisan model:sync',
          },
          postHasNoTable,
        ]);

        // --fix writes the one it can and leaves the other a failure.
        final (fixed, after) = await checkJson(['--fix', '--force']);
        expect(dart.modelSyncCode, 1);
        expect(fixed, 1);
        expect(findings(after['model:sync']), [postHasNoTable]);
      });

      test('a table counts when its model has no accessors region', () async {
        await migrate(['users']);
        model('User', 'users');
        write(
          'lib/app/models/user.dart',
          file('lib/app/models/user.dart')
              .readAsStringSync()
              .replaceAll(RegExp('  // </?dartisan:accessors>\n'), ''),
        );
        final (code, steps) = await checkJson();
        expect(code, 1);
        expect(findings(steps['model:sync']), [postHasNoTable]);
      });

      test('a model without the region needs no table', () async {
        await migrate(['posts']);
        model('ViewRow', 'view_rows');
        write(
          'lib/app/models/viewrow.dart',
          file('lib/app/models/viewrow.dart')
              .readAsStringSync()
              .replaceAll(RegExp('  // </?dartisan:accessors>\n'), ''),
        );
        final (code, steps) = await checkJson(['--fix', '--force']);
        expect(code, 0);
        expect(steps['model:sync']!['status'], 'passed');
        expect(
          steps['model:sync']!['note'],
          'not compared, no table (run dartisan migrate): ViewRow',
        );
      });

      test('a model of another connection is not called one without a '
          'region', () async {
        model('Post', 'posts', more: "\n    connection: 'legacy',");
        final (code, steps) = await checkJson();
        expect(code, 0);
        expect(steps['model:sync']!['status'], 'skipped');
        expect(
          steps['model:sync']!['note'],
          'not compared, on a connection of its own: Post',
        );
      });

      test('a database that cannot be read is a failure', () async {
        write(
          '.env',
          'APP_ENV=testing\nDB_CONNECTION=pgsql\nDB_HOST=127.0.0.1\n'
              'DB_PORT=1\nDB_DATABASE=none\nDB_USERNAME=none\n'
              'DB_CONNECT_TIMEOUT=2\n',
        );
        final (code, steps) = await checkJson();
        expect(code, 1);
        expect(steps['model:sync']!['status'], 'failed');
        expect(
          findings(steps['model:sync']).single['message'],
          contains('the schema could not be read'),
        );
      });
    });

    test('model:sync that stops half-way has failed, whatever it said of a '
        'missing table', () async {
      for (final (code, end) in [
        (1, 'model:sync: the schema could not be read without the application'),
        (255, 'Unhandled exception'),
      ]) {
        dart.on(
          'run',
          code: code,
          output:
              'Post: table [posts] does not exist; run migrate first.\n'
              'No models synced.\n$end\n',
        );
        final (result, steps) = await checkJson();
        expect(result, 1);
        expect(steps['model:sync']!['status'], 'failed');
      }
    });
  });

  group('names:sync', () {
    void routes(Router router) =>
        router.get('/posts', (request) => null).name('posts.index');

    test('a stale file, with the names that differ', () async {
      write('lib/app/names.dart', '');
      final (code, steps) = await checkJson(const [], routes);
      expect(code, 1);
      final finding = findings(steps['names:sync']).single;
      expect(finding['file'], 'lib/app/names.dart');
      expect(finding['message'], startsWith('out of date'));
      expect(finding['fix'], 'dartisan names:sync');
    });

    test('--fix writes it and analyzes again', () async {
      write('lib/app/names.dart', '');
      final (code, steps) = await checkJson(['--fix', '--force'], routes);
      expect(code, 0);
      expect(steps['names:sync']!['fixed'], isTrue);
      expect(file('lib/app/names.dart').readAsStringSync(), contains('posts'));
      expect(dart.calls.where((c) => c.first == 'analyze'), hasLength(2));
    });
  });

  group('test', () {
    setUp(() => write('test/a_test.dart', ''));

    test('each failure with its file, line and error', () async {
      dart.on(
        'test',
        code: 1,
        report: [
          {
            'type': 'suite',
            'suite': {'id': 1, 'path': 'test/a_test.dart'},
          },
          {
            'type': 'testStart',
            'test': {
              'id': 2,
              'name': 'adds',
              'suiteID': 1,
              'line': 7,
              'url': 'file:///x/test/a_test.dart',
            },
          },
          {
            'type': 'error',
            'testID': 2,
            'error': 'Expected: <2>\n  Actual: <1>\n',
            'isFailure': true,
          },
        ],
      );
      final (code, steps) = await checkJson();
      expect(code, 1);
      expect(findings(steps['test']), [
        {
          'file': 'test/a_test.dart',
          'line': 7,
          'message': 'adds: Expected: <2>\n  Actual: <1>',
          'fix': null,
        },
      ]);
      // Its report is not left behind.
      expect(
        Directory(p.join(root.path, '.dart_tool'))
            .listSync(recursive: true)
            .whereType<File>(),
        isEmpty,
      );
    });

    test('--no-tests skips them', () async {
      final (code, steps) = await checkJson(['--no-tests']);
      expect(code, 0);
      expect(steps['test']!['status'], 'skipped');
      expect(steps['test']!['note'], '--no-tests');
      expect(dart.calls.where((c) => c.first == 'test'), isEmpty);
    });

    test('a test directory without tests is skipped', () async {
      dart.on('test', code: 79, output: 'No tests ran.');
      final (code, steps) = await checkJson();
      expect(code, 0);
      expect(steps['test']!['status'], 'skipped');
    });
  });

  test('--fix formats; what it cannot fix still fails', () async {
    dart
      ..on('format', code: 1, output: 'Changed lib/a.dart\n', times: 1)
      ..on('analyze', code: 1, output: 'broken');
    final (code, steps) = await checkJson(['--fix', '--force']);
    expect(code, 1);
    expect(steps['format']!['fixed'], isTrue);
    expect(dart.calls, contains(equals(['format', '.'])));
    expect(steps['analyze']!['status'], 'failed');
  });

  group('--fix and uncommitted work', () {
    void git(List<String> args) {
      final result = Process.runSync('git', [
        '-c',
        'user.name=t',
        '-c',
        'user.email=t@example.com',
        ...args,
      ], workingDirectory: root.path);
      expect(result.exitCode, 0, reason: '${result.stderr}');
    }

    void commit() {
      git(['init', '-q']);
      git(['add', '-A']);
      git(['commit', '-q', '-m', 'all']);
    }

    const stale = '''
import 'package:daravel/daravel.dart';

final class StoreRequest extends FormRequest<StoreRequestInput> {
  static const title = Field<String>('title');

  @override
  Map<String, Object> rules(Request request) => {title.name: Rules().string()};
}

// <dartisan:input>
// </dartisan:input>
''';
    const request = 'lib/app/http/requests/store_request.dart';

    test('refuses the step and names the files; --force goes on', () async {
      write(request, stale);
      write('lib/a.dart', '');
      write('lib/b.dart', '');
      commit();
      write(request, '$stale// Mine.\n');
      write('lib/a.dart', '// Mine.\n');
      dart.on(
        'format',
        code: 1,
        output: 'Changed lib/a.dart\nChanged lib/b.dart\n',
        times: 3,
      );

      final (code, steps) = await checkJson(['--fix']);
      expect(code, 1);
      expect(file(request).readAsStringSync(), '$stale// Mine.\n');
      expect(dart.calls, isNot(contains(equals(['format', '.']))));
      expect(
        steps['request:sync']!['note'],
        allOf(contains(request), contains('--force'), contains('commit')),
      );
      expect(steps['format']!['status'], 'failed');
      expect(steps['format']!['note'], contains('lib/a.dart'));
      expect(steps['format']!['note'], isNot(contains('lib/b.dart')));

      final (_, forced) = await checkJson(['--fix', '--force']);
      expect(forced['request:sync']!['fixed'], isTrue);
      expect(file(request).readAsStringSync(), contains('// Mine.'));
      expect(
        file(request).readAsStringSync(),
        contains('extension type const StoreRequestInput'),
      );
      expect(forced['format']!['fixed'], isTrue);
    });

    test('a file that a step before changed is not the work of the '
        'developer', () async {
      write(request, stale);
      commit();
      dart.on('format', code: 1, output: 'Changed $request\n', times: 1);
      final (code, steps) = await checkJson(['--fix']);
      expect(code, 0);
      expect(steps['request:sync']!['fixed'], isTrue);
      expect(steps['format']!['fixed'], isTrue);
    });

    test('a project in a folder of the repository: a new file is named by '
        'its path in the project', () async {
      final repository = root;
      git(['init', '-q']);
      root = Directory(p.join(repository.path, 'backend'));
      addTearDown(() => root = repository);
      write('pubspec.yaml', 'name: demo\n');
      Directory(p.join(root.path, 'bootstrap')).createSync();
      write(request, stale);
      final (code, steps) = await checkJson(['--fix']);
      expect(code, 1);
      expect(steps['request:sync']!['note'], endsWith(': $request'));
      expect(file(request).readAsStringSync(), stale);
    });

    test('a repository inside the project has uncommitted work of its '
        'own', () async {
      write('lib/a.dart', '');
      commit();
      write('packages/shared/lib/b.dart', '');
      final outer = root;
      root = Directory(p.join(outer.path, 'packages', 'shared'));
      commit();
      write('lib/b.dart', '// Mine.\n');
      root = outer;
      dart.on(
        'format',
        code: 1,
        output: 'Changed lib/a.dart\nChanged packages/shared/lib/b.dart\n',
      );
      final (code, steps) = await checkJson(['--fix']);
      expect(code, 1);
      expect(
        steps['format']!['note'],
        endsWith(': packages/shared/lib/b.dart'),
      );
      expect(dart.calls, isNot(contains(equals(['format', '.']))));
    });

    test('names the file itself, not one whose path is the end of '
        'its', () async {
      write('lib/a.dart', '');
      write('packages/x/lib/a.dart', '');
      commit();
      write('packages/x/lib/a.dart', '// Mine.\n');
      dart.on(
        'format',
        code: 1,
        output: 'Changed lib/a.dart\nChanged packages/x/lib/a.dart\n',
      );
      final (_, steps) = await checkJson(['--fix']);
      expect(steps['format']!['note'], endsWith(': packages/x/lib/a.dart'));
    });

    test('a file behind a link: asked where it is, refused when that is '
        'outside the project', () async {
      final elsewhere = Directory.systemTemp.createTempSync('dartisan_link');
      addTearDown(() => elsewhere.deleteSync(recursive: true));
      File(p.join(elsewhere.path, 'c.dart')).writeAsStringSync('');
      write('lib/a.dart', '');
      write('shared/b.dart', '');
      Link(p.join(root.path, 'lib', 'shared')).createSync('../shared');
      Link(p.join(root.path, 'lib', 'far')).createSync(elsewhere.path);
      commit();
      Future<Object?> note(String path) async {
        dart.on('format', code: 1, output: 'Changed $path\n');
        final (_, steps) = await checkJson(['--fix']);
        return steps['format']!['note'];
      }

      expect(await note('lib/shared/b.dart'), isNull);
      write('shared/b.dart', '// Mine.\n');
      expect(await note('lib/shared/b.dart'), endsWith(': lib/shared/b.dart'));
      expect(await note('lib/far/c.dart'), endsWith(': lib/far/c.dart'));
    }, testOn: '!windows');

    test('a name with a * asks git for that file alone', () async {
      write('lib/g*.dart', '');
      write('lib/g1.dart', '');
      commit();
      write('lib/g1.dart', '// Mine.\n');
      dart.on('format', code: 1, output: 'Changed lib/g*.dart\n');
      final (_, steps) = await checkJson(['--fix']);
      expect(steps['format']!['note'], isNull);
    }, testOn: '!windows');

    test('a write through a link changes its file and keeps the link', () {
      write('shared/b.dart', 'old');
      final link = Link(p.join(root.path, 'lib', 'b.dart'));
      write('lib/a.dart', '');
      link.createSync('../shared/b.dart');
      writeFileAtomically(link.path, 'new');
      expect(link.existsSync(), isTrue);
      expect(file('shared/b.dart').readAsStringSync(), 'new');
    }, testOn: '!windows');

    test('a file with a space in its name counts', () async {
      write('lib/app/http/requests/my request.dart', stale);
      write(request, stale.replaceAll('StoreRequest', 'OtherRequest'));
      git(['init', '-q']);
      git(['add', request]);
      git(['commit', '-q', '-m', 'one']);
      final (_, steps) = await checkJson(['--fix']);
      expect(steps['request:sync']!['note'], endsWith('my request.dart'));
      expect(file(request).readAsStringSync(), isNot(contains('extension')));
    });

    test('lint: refused, then done with --force', () async {
      write(
        'analysis_options.yaml',
        'daravel_lints:\n  diagnostics:\n    string_validation_rule: true\n',
      );
      workspacePackageConfig(root.path);
      write('lib/app/a.dart', '''
import 'package:daravel/daravel.dart';

Future<void> store(Request request) =>
    request.validate({'email': 'required|email'});
''');
      git(['init', '-q']);
      final (_, steps) = await checkJson(['--fix']);
      expect(steps['lint']!['status'], 'failed');
      expect(steps['lint']!['note'], endsWith(': lib/app/a.dart'));
      expect(
        file('lib/app/a.dart').readAsStringSync(),
        contains('required|email'),
      );
      final (_, forced) = await checkJson(['--fix', '--force']);
      expect(forced['lint']!['fixed'], isTrue);
      expect(
        file('lib/app/a.dart').readAsStringSync(),
        contains('Rules.required().email()'),
      );
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('outside git nothing is changed without --force', () async {
      dart.on('format', code: 1, output: 'Changed lib/a.dart\n', times: 2);
      final (code, steps) = await checkJson(['--fix']);
      expect(code, 1);
      expect(steps['format']!['note'], contains('not a git work tree'));
      expect(dart.calls, isNot(contains(equals(['format', '.']))));
      final (forced, _) = await checkJson(['--fix', '--force']);
      expect(forced, 0);
      expect(dart.calls, contains(equals(['format', '.'])));
    });

    test('--force goes with --fix', () async {
      await expectLater(check(['--force']), throwsA(isA<UsageException>()));
    });
  });

  test('a failed step prints its findings and the fix once', () async {
    dart.on(
      'format',
      code: 1,
      output: 'Changed lib/a.dart\nChanged lib/b.dart\n',
    );
    final (code, output) = await check([]);
    expect(code, 1);
    expect(output, contains('  lib/a.dart: not formatted\n'));
    expect('Fix: dart format .'.allMatches(output), hasLength(1));
    expect(output.trimRight(), endsWith('Check failed: format.'));
  });

  test('the global dartisan runs it without compiling the application', () {
    expect(
      GlobalDartisanRunner.runsFromSource(['check'], inProject: true),
      isTrue,
    );
    expect(GlobalDartisanRunner.delegates(['check'], inProject: true), isFalse);
    expect(GlobalDartisanRunner().commands, contains('check'));
    expect(
      DartisanRunner(() => Application.configure(basePath: root.path).create())
          .commands,
      contains('check'),
    );
  });
}

Map<String, Object?> _diagnostic(
  Directory root,
  String file,
  int line,
  String code,
  String severity,
) => {
  'code': code,
  'severity': severity,
  'location': {
    'file': p.join(root.path, file),
    'range': {
      'start': {'line': line, 'column': 1},
    },
  },
  'problemMessage': 'About $code.',
};

/// Stands in for `dart`: answers by the first argument; what nothing was
/// said of succeeds. `analyze` answers with an empty report then.
final class _Dart {
  final List<List<String>> calls = [];

  /// Whether the program of `model:sync` runs, in this process.
  bool modelSync = false;

  /// What it exited with last.
  int? modelSyncCode;
  final Map<
    String,
    ({int code, String output, String error, List<Object>? report, int? times})
  >
  _answers = {};

  void on(
    String command, {
    int code = 0,
    String output = '',
    String error = '',
    List<Object>? report,
    int? times,
  }) => _answers[command] = (
    code: code,
    output: output,
    error: error,
    report: report,
    times: times,
  );

  Future<ProcessResult> run(List<String> args, String root) async {
    calls.add(args);
    if (modelSync &&
        args.first == 'run' &&
        args[1].endsWith('model_sync.dart')) {
      // ignore: close_sinks (a buffer)
      final out = _Capture();
      modelSyncCode = await IOOverrides.runZoned(
        () => runModelSyncEntry(args.skip(2).toList()),
        getCurrentDirectory: () => Directory(root),
        stdout: () => out,
        stderr: () => out,
      );
      return ProcessResult(0, modelSyncCode!, out.buffer.toString(), '');
    }
    final answer = _answers[args.first];
    final before = calls.where((c) => c.first == args.first).length - 1;
    if (answer == null || (answer.times != null && before >= answer.times!)) {
      return ProcessResult(
        0,
        0,
        args.first == 'analyze' ? '{"version":1,"diagnostics":[]}' : '',
        '',
      );
    }
    if (answer.report case final report?) {
      final path = args
          .singleWhere((a) => a.startsWith('--file-reporter=json:'))
          .substring('--file-reporter=json:'.length);
      File(p.join(root, path))
          .writeAsStringSync(report.map(jsonEncode).join('\n'));
    }
    return ProcessResult(0, answer.code, answer.output, answer.error);
  }
}

final class _Capture implements Stdout {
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
  Future<void> flush() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}
