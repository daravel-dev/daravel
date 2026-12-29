@Timeout(Duration(minutes: 6))
library;

import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:daravel/daravel.dart' show Encrypter;
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:dartisan_cli/src/profile_child.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart' show sqlite3;
import 'package:test/test.dart';

import '../../daravel/test/support/temp_directory.dart';

const _app = r'''
import 'package:daravel/daravel.dart';

import 'package:shop/work.dart';

final class Tables extends ServiceProvider {
  const Tables();

  @override
  Future<void> boot(Container container) async {
    final database = container.make<DatabaseManager>();
    await database.statement(
      'create table if not exists notes (id integer primary key, body text)',
    );
  }
}

Application createApp() => Application.configure()
    .withProviders(const [Tables()])
    .withRouting(
      api: (router) {
        router.get('/burn', (Request _) => {'sum': burn(5000000)});
        router.get('/authors', authors);
        router.get('/wait', (Request _) async {
          await Future<void>.delayed(const Duration(milliseconds: 40));
          return {'waited': true};
        });
        router.post('/notes', (Request request) async {
          await DB.statement('insert into notes (body) values (?)', ['a note']);
          return {'notes': await DB.table('notes').count()};
        });
        router.get('/closed', (Request _) => abort(401));
      },
    )
    .create();
''';

const _work = r'''
import 'package:daravel/daravel.dart';

int burn(int n) {
  var sum = 0;
  for (var i = 0; i < n; i++) {
    sum = (sum * 31 + i) & 0xffffff;
  }
  return sum;
}

Future<Map<String, Object?>> authors(Request _) async {
  final names = <Object?>[];
  for (var i = 0; i < 25; i++) {
    final rows = await DB.select(
      "select ? as name, 'l1teral-s3cret' as token",
      ['b0und-s3cret'],
    );
    names.add(rows.single['name']);
  }
  return {'names': names.length};
}
''';

void main() {
  late Directory project;
  late String program;
  final key = Encrypter.generateKey();

  setUpAll(() async {
    project = Directory.systemTemp.createTempSync('daravel_profile_');
    void write(String path, String content) => File(p.join(project.path, path))
      ..createSync(recursive: true)
      ..writeAsStringSync(content);
    final packages = p.normalize(p.join(Directory.current.path, '..'));
    write(
      'pubspec.yaml',
      [
        'name: shop',
        'environment:',
        '  sdk: ^3.14.0',
        'dependencies:',
        '  daravel: any',
        '  dartisan_cli: any',
        'dependency_overrides:',
        for (final package in [
          'daravel',
          'daravel_lints',
          'daravel_mysql',
          'dartisan_cli',
        ])
          '  $package: {path: ${jsonEncode(p.join(packages, package))}}',
      ].join('\n'),
    );
    write('bootstrap/app.dart', _app);
    write('lib/work.dart', _work);
    // The workspace has fetched them all.
    final got = await Process.run(dartExecutable(), const [
      'pub',
      'get',
      '--offline',
    ], workingDirectory: project.path);
    expect(got.exitCode, 0, reason: '${got.stderr}');
    // The test of the queries starts it from its source, as the command
    // does; the others from this, which takes seconds and not half a minute.
    write(profileEntryPath, profileEntry);
    final compiled = p.join(project.path, '.dart_tool', 'profile.dill');
    final result = await Process.run(dartExecutable(), [
      'compile',
      'kernel',
      profileEntryPath,
      '-o',
      compiled,
    ], workingDirectory: project.path);
    expect(result.exitCode, 0, reason: '${result.stderr}');
    program = compiled;
  });
  setUp(() => ProfileCommand.program = program);
  tearDown(() => ProfileCommand.program = null);
  tearDownAll(() => deleteTempDirectory(project));

  Future<({int code, String out, String err})> profile(
    List<String> arguments, {
    String environment = 'local',
  }) async {
    File(p.join(project.path, '.env')).writeAsStringSync(
      'APP_ENV=$environment\n'
      'APP_KEY=$key\n'
      'DB_CONNECTION=sqlite\n'
      'DB_DATABASE=${p.join(project.path, 'shop.sqlite')}\n',
    );
    final out = StringBuffer();
    final err = StringBuffer();
    final code = await IOOverrides.runZoned(
      () => DartisanRunner(
        () => fail('the command does not boot the application itself'),
        console: Console(
          out: out,
          err: err,
          color: false,
          unicode: false,
          terminal: false,
          width: 100,
        ),
      ).execute(['profile', ...arguments]),
      getCurrentDirectory: () => project,
    );
    return (code: code, out: '$out', err: '$err');
  }

  test('a function that burns the CPU is on the first line, with its file and '
      'line', () async {
    final (:code, :out, :err) = await profile([
      'GET',
      '/api/burn?token=qu3ry-s3cret',
      '--times=60',
      '--header=Authorization: Bearer h3ader-s3cret',
    ]);
    expect(code, 0, reason: err);
    expect(
      out.split('\n').first,
      matches(
        RegExp(
          r'^GET /api/burn\?token=\S+ takes [\d.]+ ms: [\d.]+ ms of it is '
          r'CPU in burn \(lib/work\.dart:3\)\.$',
        ),
      ),
    );
    expect(out, contains('Queries: none'));
    expect('$out$err', isNot(contains('s3cret')));
  });

  test(
    'the same query 25 times is counted and named, without its values',
    () async {
      ProfileCommand.program = null;
      final (:code, :out, :err) = await profile([
        'GET',
        '/api/authors',
        '--times=30',
        '--json',
      ]);
      expect(code, 0, reason: err);
      final report = jsonDecode(out) as Map<String, Object?>;
      expect(report['times'], 30);
      expect(report['statuses'], {'200': 30});
      final query = (report['queries']! as List<Object?>).single! as Map;
      expect(query['sql'], 'select ? as name, ? as token');
      expect(query['count'], 25);
      expect(query['from'], 'lib/work.dart:14');
      expect(
        report['findings'],
        contains(startsWith('The same query 25 times (')),
      );
      expect('$out$err', isNot(contains('s3cret')));
    },
  );

  test(
    'a route that only waits is said to wait, and not for the database',
    () async {
      final (:code, :out, :err) = await profile([
        'GET',
        '/api/wait',
        '--times=20',
      ]);
      expect(code, 0, reason: err);
      expect(
        out.split('\n').first,
        endsWith('of it is waiting, and not for the database.'),
      );
    },
  );

  test('a route that writes says how often it runs, and leaves nothing '
      'behind; outside local and testing it is refused', () async {
    final sent = await profile(['POST', '/api/notes', '--times=5']);
    expect(sent.code, 0, reason: sent.err);
    expect(sent.err, contains('POST /api/notes runs up to 11 times now'));
    expect(sent.err, contains('rolled back'));
    int notes() {
      final database = sqlite3.open(p.join(project.path, 'shop.sqlite'));
      try {
        return database.select('select count(*) as n from notes').first['n']
            as int;
      } finally {
        database.close();
      }
    }

    expect(notes(), 0);

    final refused = await profile([
      'POST',
      '/api/notes',
    ], environment: 'production');
    expect(refused.code, 1);
    expect(refused.out, isEmpty);
    expect(refused.err, contains('APP_ENV=production: pass --force'));
    expect(notes(), 0);
  });

  test(
    'an answer that is an error is no profile, and says what to do',
    () async {
      final (:code, :out, :err) = await profile(['GET', '/api/closed']);
      expect(code, 1);
      expect(out, isEmpty);
      expect(err, contains('answers 401'));
      expect(err, contains('--as=<user id>'));
    },
  );

  group('refuses before anything starts', () {
    Future<void> refused(List<String> arguments, Matcher message) =>
        expectLater(
          DartisanRunner(() => fail('not booted'))
              .run(['profile', ...arguments]),
          throwsA(
            isA<UsageException>().having((e) => e.message, 'message', message),
          ),
        );

    test('no path, a method that is none, a path of Windows', () async {
      await refused([], contains('Give a method and a path'));
      await refused(['FETCH', '/'], contains('must be one of GET'));
      await refused(['GET', 'C:/Program Files/Git/api'], contains('Git Bash'));
      await refused(['GET', '//other.test/'], contains('of the application'));
    });

    test('--times=0, a body that is not JSON and a header without a colon, '
        'none of them with its value', () async {
      await refused(['GET', '/', '--times=0'], contains('positive integer'));
      await refused([
        'POST',
        '/',
        '--json-body={s3cret',
      ], allOf(contains('not JSON'), isNot(contains('s3cret'))));
      await refused([
        'GET',
        '/',
        '--header=s3cret',
      ], allOf(contains('no colon'), isNot(contains('s3cret'))));
    });
  });
}
