import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:daravel/daravel.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:dartisan_cli/src/api_breaking_command.dart'
    show apiBreakingLimit;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../daravel/test/support/temp_directory.dart';

typedef Json = Map<String, Object?>;

const Json string = {'type': 'string'};

Json user(List<String> fields) => {
  'type': 'object',
  'required': fields,
  'properties': {for (final field in fields) field: string},
};

/// The routes of the released application.
void released(Router r) {
  r
      .get('/users/{id}', (_) => const <String, Object?>{})
      .action('UserController@show')
      .returns(user(['name', 'email']), name: 'User');
  r.get('/ping', (_) => 'pong');
}

/// The same without `email`.
void withoutEmail(Router r) {
  r
      .get('/users/{id}', (_) => const <String, Object?>{})
      .action('UserController@show')
      .returns(user(['name']), name: 'User');
  r.get('/ping', (_) => 'pong');
}

const removed =
    'GET /api/users/{id} (UserController@show): response 200: '
    'field "data.email" removed';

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

/// A directory for temporary ones that cannot be deleted.
final class _StuckTemp implements Directory {
  _StuckTemp(this._directory);

  final Directory _directory;

  @override
  String get path => _directory.path;

  @override
  Directory createTempSync([String? prefix]) =>
      _StuckTemp(_directory.createTempSync(prefix));

  @override
  void deleteSync({bool recursive = false}) =>
      throw FileSystemException('Deletion failed', path);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// `bin/dartisan.dart` of an old commit: it writes the document of a
/// `GET /api/users` with an `email`, and to `$LOG` (of `.env`) where it ran.
const oldCli = r'''
import 'dart:convert';
import 'dart:io';

Future<void> main(List<String> args) async {
  if (args.join(' ') != 'openapi:generate') exit(9);
  final env = File('.env').readAsLinesSync();
  String value(String key) =>
      env.firstWhere((l) => l.startsWith('$key=')).substring(key.length + 1);
  File(value('LOG')).writeAsStringSync(jsonEncode({
    'cwd': Directory.current.path,
    'pid': pid,
    'local': File('.env.local').existsSync(),
  }));
  switch (value('OLD')) {
    case 'fails':
      print('stdout ${value('DB_PASSWORD')}');
      stderr.writeln('stderr ${value('DB_PASSWORD')}');
      exit(3);
    case 'writes nothing':
      return;
    case 'hangs':
      await Future<void>.delayed(const Duration(minutes: 5));
    case 'ignores the signal':
      ProcessSignal.sigterm.watch().listen((_) {});
      await Future<void>.delayed(const Duration(minutes: 5));
    case 'reads stdin':
      await stdin.drain<void>();
    case 'leaves a program':
      await Process.start('sleep', ['20'], mode: ProcessStartMode.inheritStdio);
  }
  File('openapi.json').writeAsStringSync(jsonEncode({
    'openapi': '3.1.0',
    'paths': {
      '/api/users': {
        'get': {
          'responses': {
            '200': {
              'content': {
                'application/json': {
                  'schema': {
                    'type': 'object',
                    'properties': {'email': {'type': 'string'}},
                  },
                },
              },
            },
          },
        },
      },
    },
  }));
  exit(0);
}
''';

/// An old application that `SIGTERM` does not end.
const _deaf = 'ignores the signal';

const password = 'hunter2-not-in-any-output';

void main() {
  late Directory temp;
  late String project;

  setUp(() {
    final made = Directory.systemTemp.createTempSync('api_breaking_test_');
    // As git and the old program name it (macOS: /var is a link).
    temp = Directory(made.resolveSymbolicLinksSync());
    project = p.join(temp.path, 'project');
    Directory(project).createSync();
  });
  tearDown(() => deleteTempDirectory(temp));

  void write(String name, String contents) => File(p.join(project, name))
    ..createSync(recursive: true)
    ..writeAsStringSync(contents);

  String git(List<String> args, {String? at}) {
    final result = Process.runSync('git', [
      '-c', 'user.name=t', '-c', 'user.email=t@example.com', //
      '-c', 'commit.gpgsign=false', '-c', 'core.autocrlf=false',
      ...args,
    ], workingDirectory: at ?? project);
    expect(result.exitCode, 0, reason: '${result.stderr}');
    return '${result.stdout}'.trim();
  }

  void commit(String tag) {
    git(['add', '-A']);
    git(['commit', '-q', '--allow-empty', '-m', tag]);
    git(['tag', tag]);
  }

  Application create(void Function(Router) routes, [String? base]) =>
      Application.configure(basePath: base ?? project)
          .withEnv({'APP_ENV': 'testing', 'LOG_LEVEL': 'emergency'})
          .withRouting(api: routes, health: null)
          .create();

  /// `api:breaking` with [args] in an application with [routes].
  Future<({int? code, List<String> out, String err})> run(
    List<String> args, {
    void Function(Router) routes = withoutEmail,
    String? base,
  }) async {
    final (out, err) = (Capture(), Capture());
    final code = await IOOverrides.runZoned(
      () =>
          DartisanRunner(() => create(routes, base))
              .run(['api:breaking', ...args]),
      stdout: () => out,
      stderr: () => err,
    );
    return (
      code: code,
      out: const LineSplitter().convert('${out.buffer}'),
      err: '${err.buffer}',
    );
  }

  /// The document of [routes], as `openapi:generate` writes it.
  Future<void> generate(void Function(Router) routes) async {
    await IOOverrides.runZoned(
      () => DartisanRunner(() => create(routes)).run(['openapi:generate']),
      stdout: Capture.new,
    );
  }

  group('against a file', () {
    setUp(() => generate(released));

    test('an unchanged application: no finding, exit 0', () async {
      final result = await run(['--against=openapi.json'], routes: released);
      expect(result.out, [
        '0 breaking, 0 warning, 0 unknown (against the file openapi.json)',
        '1 response declares no body; a change there is not seen',
      ]);
      expect(result.err, isEmpty);
      expect(result.code, 0);
      final strict = await run([
        '--against=openapi.json',
        '--strict',
      ], routes: released);
      expect(strict.code, 0);
    });

    test('a route that changed: one line each, exit 1', () async {
      final result = await run(['--against=openapi.json']);
      expect(result.out, [
        'BREAKING $removed',
        '1 breaking, 0 warning, 0 unknown (against the file openapi.json)',
        '1 response declares no body; a change there is not seen',
      ]);
      expect(result.code, 1);
    });

    test('a warning or an unknown fails with --strict only', () async {
      void created(Router r) {
        r
            .get('/users/{id}', (_) => const <String, Object?>{})
            .returns(user(['name', 'email']), name: 'User', status: 201);
        r.get('/ping', (_) => 'pong');
      }

      void undeclared(Router r) {
        r.get('/users/{id}', (_) => const <String, Object?>{});
        r.get('/ping', (_) => 'pong');
      }

      for (final (routes, risk) in [
        (created, 'WARNING'),
        (undeclared, 'UNKNOWN'),
      ]) {
        final result = await run(['--against=openapi.json'], routes: routes);
        expect(result.out.first, startsWith('$risk GET /api/users/{id}'));
        expect(result.code, 0);
        final strict = await run([
          '--against=openapi.json',
          '--strict',
        ], routes: routes);
        expect(strict.code, 1);
      }
    });

    test('--json: the findings and what is not seen', () async {
      final result = await run(['--against=openapi.json', '--json']);
      expect(jsonDecode(result.out.join('\n')), {
        'against': 'the file openapi.json',
        'failed': true,
        'findings': [
          {
            'risk': 'breaking',
            'method': 'GET',
            'path': '/api/users/{id}',
            'action': 'UserController@show',
            'message': 'response 200: field "data.email" removed',
            'accepted': null,
          },
        ],
        'unseen': ['GET /api/ping: response 200'],
      });
      expect(result.code, 1);
    });

    test('--allow: accepted findings, each with a reason', () async {
      write('accepted.txt', '''
# What the 3.x apps no longer need.

# No app since 3.1 shows it,
# and 3.0 is refused at the start.
BREAKING $removed
''');
      final result = await run([
        '--against=openapi.json',
        '--allow=accepted.txt',
        '--strict',
      ]);
      expect(result.out, [
        '0 breaking, 0 warning, 0 unknown, 1 accepted in accepted.txt '
            '(against the file openapi.json)',
        '1 response declares no body; a change there is not seen',
      ]);
      expect(result.code, 0);
      final json = jsonDecode(
        (await run([
          '--against=openapi.json',
          '--allow=accepted.txt',
          '--json',
        ])).out.join('\n'),
      ) as Json;
      expect(
        (json['findings']! as List).single,
        containsPair(
          'accepted',
          'No app since 3.1 shows it, and 3.0 is refused at the start.',
        ),
      );
      expect(json['failed'], isFalse);
    });

    test('--allow: a renamed action does not matter, a reason does', () async {
      write('accepted.txt', '''
# r
${removed.replaceFirst('UserController@show', 'Old@show')}
''');
      Future<({int? code, List<String> out, String err})> allowed() =>
          run(['--against=openapi.json', '--allow=accepted.txt']);
      expect((await allowed()).code, 0);

      for (final (contents, error) in [
        (removed, 'accepted.txt, line 1: no reason'),
        ('# r\n\n$removed', 'accepted.txt, line 3: no reason'),
        ('# r\n$removed\n#\n$removed', 'accepted.txt, line 4: no reason'),
        ('# r\nthe email', 'accepted.txt, line 2: not a finding as printed'),
      ]) {
        write('accepted.txt', contents);
        final result = await allowed();
        expect(result.err, contains(error));
        expect(result.out, isEmpty);
        expect(result.code, 2);
      }
      File(p.join(project, 'accepted.txt')).deleteSync();
      final missing = await allowed();
      expect(missing.err, contains('accepted.txt cannot be read'));
      expect(missing.code, 2);
    });

    test('no document in the file: exit 2, without its contents', () async {
      for (final (contents, error) in [
        ('key: $password', 'the file old.json is not an OpenAPI 3 document'),
        ('[]', 'the file old.json is not an OpenAPI 3 document'),
        (
          '{"swagger": "2.0", "paths": {}}',
          'the file old.json is not an OpenAPI 3 document',
        ),
      ]) {
        write('old.json', contents);
        final result = await run(['--against=old.json', '--json']);
        expect(result.err, contains(error));
        expect(result.err, isNot(contains(password)));
        expect(result.out, isEmpty);
        expect(result.code, 2);
      }
    });

    test('a malformed document: exit 2, with the operation', () async {
      Json returning(Json schema) => {
        'openapi': '3.1.0',
        'paths': {
          '/api/users/{id}': {
            'get': {
              'responses': {
                '200': {
                  'content': {
                    'application/json': {'schema': schema},
                  },
                },
              },
            },
          },
        },
      };
      for (final schema in <Json>[
        {r'$ref': '#/components/schemas/50%'},
        {'type': 'object', 'required': true},
        {'type': 'object', 'enum': 'a'},
      ]) {
        write('old.json', jsonEncode(returning(schema)));
        final result = await run(['--against=old.json']);
        expect(result.err, contains('malformed: GET /api/users/{id}: '));
        expect(result.out, isEmpty);
        expect(result.code, 2, reason: '$schema');
      }
      // The same in what the application itself returns.
      final result = await run(
        ['--against=openapi.json'],
        routes: (r) => r
            .get('/users/{id}', (_) => const <String, Object?>{})
            .returns(const {'type': 'object', 'required': true}),
      );
      expect(result.err, contains('malformed: GET /api/users/{id}: '));
      expect(result.code, 2);
    });

    test('an application that does not boot is not a break: exit 2', () async {
      final result = await run([
        '--against=openapi.json',
      ], routes: (_) => throw StateError('no such table'));
      expect(result.err, contains('no such table'));
      expect(result.code, 2);
    });

    test('--against is required', () {
      expect(() => run([]), throwsA(isA<UsageException>()));
    });
  });

  // The finding and the answer of the server, for one request of an old
  // client: rules, document and comparison have to agree.
  group('a request of an old client:', () {
    const orders = {'name': 'required|string'};
    for (final (name, method, was, added, Json sent, finding) in [
      (
        'a required field below a new parent',
        'POST',
        orders,
        {'address.city': 'required|string'},
        {'name': 'a'},
        'request body: field "address" new and required',
      ),
      (
        'the same in the query',
        'GET',
        {'page': 'integer'},
        {'filter.q': 'required|string'},
        {'page': '1'},
        'query parameter "filter": new and required',
      ),
      (
        'below a parent that could be left out',
        'POST',
        {...orders, 'address': 'sometimes|array'},
        {'address.city': 'required|string'},
        {'name': 'a'},
        'request body: field "address" now required',
      ),
      (
        'below a parent that could be null',
        'POST',
        {...orders, 'address': 'present|nullable|map'},
        {'address.city': 'required|string'},
        {'name': 'a', 'address': null},
        'request body: field "address" no longer nullable',
      ),
      (
        'a field that has to be present',
        'POST',
        orders,
        {'note': 'present|nullable'},
        {'name': 'a'},
        'request body: field "note" new and required',
      ),
      (
        'digits',
        'POST',
        orders,
        {'name': 'required|string|digits:4'},
        {'name': 'a'},
        r'request body: field "name" pattern ^\d{4}$ added',
      ),
      (
        'a required field of elements it does not send',
        'POST',
        orders,
        {'items.*.id': 'required|integer'},
        {'name': 'a'},
        null,
      ),
      (
        'an optional field below a new parent',
        'POST',
        orders,
        {'address.city': 'string'},
        {'name': 'a'},
        null,
      ),
    ]) {
      test(name, () async {
        void Function(Router) routes(Map<String, Object> rules) =>
            (r) => r
                .match([method], '/x', (_) => const <String, Object?>{})
                .rules(rules);
        Future<int> status(Map<String, Object> rules) async {
          final app = create(routes(rules));
          await app.boot();
          addTearDown(app.shutdown);
          final get = method == 'GET';
          return (await app.handle(
            Request.fake(
              method: method,
              path: '/api/x',
              query: get ? sent.cast() : null,
              json: get ? null : sent,
            ),
          )).status;
        }

        final now = {...was, ...added};
        expect(await status(was), lessThan(300));
        expect(await status(now), finding == null ? lessThan(300) : 422);

        await generate(routes(was));
        final result = await run([
          '--against=openapi.json',
        ], routes: routes(now));
        if (finding == null) {
          expect(result.out.first, startsWith('0 breaking, 0 warning, 0 un'));
          expect(result.code, 0);
        } else {
          expect(result.out, contains('BREAKING $method /api/x: $finding'));
          expect(result.code, 1);
        }
      });
    }
  });

  test('--help: whose code a git ref runs', () {
    final help = ApiBreakingCommand(() => create(released)).argParser.usage;
    expect(
      help.replaceAll(RegExp(r'\s+'), ' '),
      contains('only a ref you trust'),
    );
  });

  group('against a git ref', () {
    setUp(() {
      git(['init', '-q']);
      write('.gitignore', '.env\n.env.*\n.dart_tool/\npubspec.lock\n');
    });

    /// A commit `v1` without a document, whose program is [oldCli].
    void old(String how, {String at = ''}) {
      write(p.join(at, 'pubspec.yaml'), '''
name: old
environment:
  sdk: ^3.14.0
''');
      write(p.join(at, 'bin', 'dartisan.dart'), oldCli);
      commit('v1');
      write(
        p.join(at, '.env'),
        'APP_KEY=\nDB_PASSWORD=$password\nOLD=$how\n'
        'LOG=${p.join(temp.path, 'log').replaceAll(r'\', '/')}\n',
      );
      write(p.join(at, '.env.local'), 'X=1\n');
    }

    Json log() =>
        jsonDecode(File(p.join(temp.path, 'log')).readAsStringSync()) as Json;

    /// Neither the worktree nor its directory nor what git knows of it.
    void nothingLeft() {
      final cwd = log()['cwd']! as String;
      expect(cwd, contains('api_breaking_'));
      expect(Directory(cwd).existsSync(), isFalse);
      expect(Directory(p.dirname(cwd)).existsSync(), isFalse);
      expect(git(['worktree', 'list']).split('\n'), hasLength(1));
      expect(git(['status', '--porcelain']), isEmpty);
    }

    test('the committed openapi.json when there is one', () async {
      await generate(released);
      commit('v1');
      await generate(withoutEmail);
      commit('v2');
      final result = await run(['--against=v1']);
      final sha = git(['rev-parse', '--short=7', 'v1']);
      expect(result.out.first, 'BREAKING $removed');
      expect(
        result.out,
        contains(
          '1 breaking, 0 warning, 0 unknown '
          '(against openapi.json committed at v1, $sha)',
        ),
      );
      expect(result.code, 1);
      expect((await run(['--against=v2'])).code, 0);
      expect((await run(['--against=HEAD~1'])).code, 1);
    });

    test('a committed openapi.json that is no document: exit 2', () async {
      File(p.join(project, 'openapi.json')).writeAsBytesSync([0xff, 0xfe, 0]);
      commit('v1');
      final result = await run(['--against=v1']);
      expect(result.err, contains('committed at v1'));
      expect(result.err, contains('is not an OpenAPI 3 document'));
      expect(result.code, 2);
    });

    test('a .env that cannot be copied: exit 2, nothing left', () async {
      old('works');
      // The old commit has a directory where the .env goes.
      git(['tag', '-d', 'v1']);
      File(p.join(project, '.env')).renameSync(p.join(temp.path, 'env'));
      write('.env/x', '');
      git(['add', '-f', '.env/x']);
      git(['commit', '-q', '-m', 'v1']);
      git(['tag', 'v1']);
      git(['rm', '-q', '-r', '.env']);
      git(['commit', '-q', '-m', 'v2']);
      File(p.join(temp.path, 'env')).renameSync(p.join(project, '.env'));
      final result = await run(['--against=v1']);
      expect(result.err, contains('.env'));
      expect(result.err, isNot(contains(password)));
      expect(result.code, 2);
      expect(git(['worktree', 'list']).split('\n'), hasLength(1));
    });

    test('a project in a directory of the repository', () async {
      final app = p.join(project, 'apps', 'api');
      old('works', at: p.join('apps', 'api'));
      final result = await run(['--against=v1'], base: app);
      expect(result.err, isEmpty);
      expect(result.out.first, 'BREAKING GET /api/users: route removed');
      expect(log()['cwd'], endsWith(p.join('tree', 'apps', 'api')));
      expect(git(['worktree', 'list']).split('\n'), hasLength(1));
    });

    test('else generated in a worktree, with the current .env', () async {
      old('works');
      // A hook of the project is not run for it.
      write('../hooks/post-checkout', '#!/bin/sh\ntouch "${temp.path}/hook"\n');
      if (!Platform.isWindows) {
        Process.runSync('chmod', [
          '+x',
          p.join(temp.path, 'project', '../hooks/post-checkout'),
        ]);
      }
      git(['config', 'core.hooksPath', p.join(temp.path, 'hooks')]);
      final result = await run(['--against=v1']);
      final sha = git(['rev-parse', '--short=7', 'v1']);
      expect(result.err, isEmpty);
      expect(result.out, [
        'BREAKING GET /api/users: route removed',
        '1 breaking, 0 warning, 0 unknown '
            '(against the document generated from v1, $sha)',
      ]);
      expect(result.code, 1);
      expect(log()['local'], isTrue);
      expect(File(p.join(temp.path, 'hook')).existsSync(), isFalse);
      nothingLeft();
    });

    test('an old application that fails: exit 2, no secret', () async {
      for (final how in ['fails', 'writes nothing']) {
        old(how);
        final result = await run(['--against=v1']);
        expect(result.out, isEmpty);
        expect(result.err, contains('v1'));
        expect(result.err, contains('openapi:generate'));
        expect(result.err, isNot(contains(password)));
        expect(result.code, 2);
        nothingLeft();
        git(['tag', '-d', 'v1']);
      }
    });

    test('a worktree that cannot be removed: says where it is', () async {
      old('works');
      final result = await IOOverrides.runZoned(
        () => run(['--against=v1']),
        getSystemTempDirectory: () => _StuckTemp(temp),
      );
      final box = p.dirname(log()['cwd']! as String);
      expect(result.err, contains('delete $box yourself'));
      expect(result.err, contains('can hold a copy of the .env'));
      expect(result.code, 1);
    });

    test('a ref with no project, or that does not resolve', () async {
      commit('empty');
      final none = await run(['--against=empty']);
      expect(none.err, contains('no bin/dartisan.dart at empty'));
      expect(none.code, 2);
      write('pubspec.yaml', '''
name: old
environment:
  sdk: ^3.14.0
dependencies:
  gone: {path: ../gone}
''');
      write('bin/dartisan.dart', oldCli);
      commit('unresolved');
      final unresolved = await run(['--against=unresolved']);
      expect(unresolved.err, contains('dart pub get'));
      expect(unresolved.err, contains('gone'));
      expect(unresolved.code, 2);
      expect(git(['worktree', 'list']).split('\n'), hasLength(1));
    });

    test('a ref that is not there', () async {
      commit('v1');
      commit('v2');
      // git prints something for the last two, but no single commit.
      for (final ref in [
        'v9',
        '--output=x',
        '--since=today',
        '^v1',
        'v1..v2',
      ]) {
        final result = await run(['--against=$ref']);
        expect(
          result.err,
          contains('"$ref" is neither a file nor a commit of this repository'),
        );
        expect(result.code, 2);
      }
    });

    test('a shallow clone: names the fetch, which works', () async {
      await generate(released);
      commit('v1');
      commit('v2');
      final clone = p.join(temp.path, 'clone');
      git([
        'clone', '-q', '--depth=1', '--no-tags', //
        Uri.file(project).toString(), clone,
      ]);
      final result = await run(['--against=v1'], base: clone);
      const fetch = 'git fetch --depth=1 origin tag v1';
      expect(result.err, contains(fetch));
      expect(result.code, 2);
      git(fetch.split(' ').skip(1).toList(), at: clone);
      expect((await run(['--against=v1'], base: clone)).code, 1);

      final parent = await run(['--against=HEAD~1'], base: clone);
      expect(parent.err, contains('git fetch --unshallow --tags'));
    });

    test('outside a repository', () async {
      final result = await run(['--against=v1'], base: temp.path);
      expect(result.err, contains('not a git repository'));
      expect(result.code, 2);
    });

    test('an old application that reads stdin gets none', () async {
      old('reads stdin');
      final result = await run(['--against=v1']);
      expect(result.err, isEmpty);
      expect(result.code, 1);
      nothingLeft();
    }, timeout: const Timeout(Duration(minutes: 1)));

    test(
      'a program it leaves behind is not waited for',
      testOn: '!windows',
      () async {
        old('leaves a program');
        final watch = Stopwatch()..start();
        final result = await run(['--against=v1']);
        expect(result.code, 1, reason: result.err);
        expect(watch.elapsed, lessThan(const Duration(seconds: 18)));
        nothingLeft();
      },
    );

    test('one that does not end: stopped, exit 2, nothing left', () async {
      final before = apiBreakingLimit;
      addTearDown(() => apiBreakingLimit = before);
      // Longer than `git worktree add` and `dart pub get` take here.
      apiBreakingLimit = const Duration(seconds: 12);
      for (final how in ['hangs', if (!Platform.isWindows) _deaf]) {
        old(how);
        final result = await run(['--against=v1']);
        expect(result.err, contains('openapi:generate` at v1 did not end'));
        expect(result.err, contains('--against=<file.json>'));
        expect(result.code, 2);
        nothingLeft();
        if (!Platform.isWindows) {
          final alive = Process.runSync('kill', ['-0', '${log()['pid']}']);
          expect(alive.exitCode, isNot(0), reason: how);
        }
        git(['tag', '-d', 'v1']);
      }
    }, timeout: const Timeout(Duration(minutes: 2)));

    /// The CLI of `fixtures/api_breaking_in.dart`, compiled once.
    String? compiled;
    tearDownAll(() async {
      if (compiled case final kernel?) {
        await deleteTempDirectory(File(kernel).parent);
      }
    });

    Future<void> compile() async {
      if (compiled == null) {
        final out = Directory.systemTemp.createTempSync('api_breaking_in_');
        compiled = p.join(out.path, 'cli.dill');
        final result = await Process.run(Platform.resolvedExecutable, [
          'compile', 'kernel', '-o', compiled!, //
          p.absolute('test', 'fixtures', 'api_breaking_in.dart'),
        ]);
        expect(result.exitCode, 0, reason: '${result.stderr}');
      }
    }

    test(
      'no temporary directory: exit 2, and the process ends',
      testOn: '!windows',
      timeout: const Timeout(Duration(minutes: 3)),
      () async {
        old('works');
        await compile();
        final process = await Process.start(
          Platform.resolvedExecutable,
          [compiled!, 'api:breaking', '--against=v1'],
          workingDirectory: project,
          environment: {'TMPDIR': p.join(temp.path, 'not-there')},
        );
        addTearDown(() => process.kill(ProcessSignal.sigkill));
        final error = process.stderr.transform(utf8.decoder).join();
        unawaited(process.stdout.drain<void>());
        final code = await process.exitCode.timeout(
          const Duration(seconds: 60),
          onTimeout: () => -1,
        );
        expect(code, 2);
        expect(await error, contains('not-there'));
      },
    );

    for (final signal in [
      ProcessSignal.sigint,
      ProcessSignal.sigterm,
      ProcessSignal.sighup,
    ]) {
      test(
        '$signal while the old application runs: nothing is left',
        testOn: '!windows',
        timeout: const Timeout(Duration(minutes: 3)),
        () async {
          old('hangs');
          await compile();
          final boxes = Directory(p.join(temp.path, 'tmp'))..createSync();
          final process = await Process.start(
            Platform.resolvedExecutable,
            [compiled!, 'api:breaking', '--against=v1'],
            workingDirectory: project,
            environment: {'TMPDIR': boxes.path},
          );
          addTearDown(() => process.kill(ProcessSignal.sigkill));
          final output = StringBuffer();
          final ended = [
            process.stdout.transform(utf8.decoder).forEach(output.write),
            process.stderr.transform(utf8.decoder).forEach(output.write),
          ];
          final started = File(p.join(temp.path, 'log'));
          final waited = Stopwatch()..start();
          int? exited;
          unawaited(process.exitCode.then((code) => exited = code));
          while (!started.existsSync() || started.lengthSync() == 0) {
            expect(exited, isNull, reason: '$output');
            expect(waited.elapsed.inSeconds, lessThan(60), reason: '$output');
            await Future<void>.delayed(const Duration(milliseconds: 50));
          }
          // The box is its owner's only; so is the copy in it.
          final box = boxes.listSync().single;
          expect(box.statSync().mode & 0x1ff, 0x1c0 /* 0700 */);

          process.kill(signal);
          expect(await process.exitCode, 2, reason: '$output');
          await Future.wait(ended);
          expect('$output', contains('Stopped'));
          expect('$output', isNot(contains(password)));
          expect(boxes.listSync(), isEmpty);
          nothingLeft();
          final alive = Process.runSync('kill', ['-0', '${log()['pid']}']);
          expect(alive.exitCode, isNot(0), reason: 'the old application runs');
        },
      );
    }
  });
}
