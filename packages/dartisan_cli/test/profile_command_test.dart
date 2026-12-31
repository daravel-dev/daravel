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
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';

import 'package:shop/work.dart';

final class Tables extends ServiceProvider {
  const Tables();

  @override
  Future<void> boot(Container container) async {
    final database = container.make<DatabaseManager>();
    if (container.make<Env>().has('DB_DATABASE') &&
        database.config.defaultConnection == 'sqlite') {
      await database.statement(
        'create table if not exists notes (id integer primary key, body text)',
      );
    }
  }
}

final class Person implements Authenticatable {
  const Person(this.authIdentifier);

  @override
  final Object authIdentifier;

  @override
  Object? noSuchMethod(Invocation invocation) => null;
}

var _looked = 0;

/// Finds everybody, and takes its time; whoever is `leaving` is gone soon.
final class People implements UserProvider<Person> {
  const People();

  @override
  Future<Person?> retrieveById(Object id) async {
    await Future<void>.delayed(const Duration(milliseconds: 30));
    return id == 'leaving' && _looked++ > 3 ? null : Person(id);
  }

  @override
  String get morphClass => 'person';

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

var _asked = 0;

/// Leaves in seen.json what the application sees of the request, and what
/// somebody else on this machine is answered meanwhile.
Future<Map<String, Object?>> me(Request request) async {
  final client = HttpClient();
  final asked = await client.getUrl(
    Uri.parse('http://127.0.0.1:${request.uri.port}/api/who'),
  );
  final answer = await asked.close();
  final stranger = await utf8.decodeStream(answer);
  client.close();
  final seen = {
    'user': (await Auth.user())?.authIdentifier,
    'headers': request.headers.names.toList(),
    'stranger': [answer.statusCode, stranger.contains('12')],
  };
  File('seen.json').writeAsStringSync(jsonEncode(seen));
  return seen;
}

/// Connections that only the code knows, for the tests that ask for them.
ApplicationBuilder _coded(ApplicationBuilder app) => File('coded').existsSync()
    ? app
          .withDatabaseConnection(
            'sqlite',
            (_) => const ConnectionConfig(
              driver: 'sqlite',
              database: 'coded.sqlite',
            ),
          )
          .withDatabaseConnection(
            'gone',
            (_) => const ConnectionConfig(
              driver: 'sqlite',
              database: 'gone/gone.sqlite',
            ),
          )
    : app;

/// Asks the same in two places, once in the first.
Future<Map<String, Object?>> places(Request _) async {
  await DB.select('select ? as name', [0]);
  for (var i = 1; i < 25; i++) {
    await DB.select('select ? as name', [i]);
  }
  return {'asked': true};
}

Application createApp() => _coded(Application.configure())
    .withProviders(const [Tables()])
    .withAuth((auth) => auth.token<Person>('token', const People()))
    .withRouting(
      api: (router) {
        router.get('/burn', (Request _) => {'sum': burn(5000000)});
        router.get('/authors', authors);
        router.get('/wait', (Request _) async {
          await Future<void>.delayed(const Duration(milliseconds: 40));
          return {'waited': true};
        });
        router.get('/both', (Request _) async {
          await DB.select(
            'with recursive c(n) as (select 1 union all select n + 1 from c '
            'where n < 50000) select count(*) as n from c',
          );
          await Future<void>.delayed(const Duration(milliseconds: 100));
          return {'both': true};
        });
        router.get('/asleep', (Request _) async {
          Future<Object?> sleep() => DB.select('select pg_sleep(0.1)');
          await Future.wait([sleep(), sleep()]);
          await Future<void>.delayed(const Duration(milliseconds: 150));
          return {'asleep': true};
        });
        router.post('/notes', (Request request) async {
          await DB.statement('insert into notes (body) values (?)', ['a note']);
          return {'notes': await DB.table('notes').count()};
        });
        router.get('/closed', (Request _) => abort(401));
        router.get('/me', me);
        router.get(
          '/who',
          (Request _) async => {'user': (await Auth.user())?.authIdentifier},
        );
        router.get('/hang', (Request _) {
          File('hang.pid').writeAsStringSync('$pid');
          while (_asked++ > 0) {}
          return {'hangs': false};
        });
        router.get(
          '/flaky',
          (Request _) => _asked++ % 3 == 2 ? abort(500) : {'fine': true},
        );
        router.get('/isolate', (Request _) async {
          return {'sum': await Isolate.run(() => burn(20000000))};
        });
        router.get('/many', (Request _) async {
          for (var i = 0; i < 200; i++) {
            await DB.select("select 'text ${_asked++} of a statement' as t");
          }
          return {'many': true};
        });
        router.post('/free', (Request _) => {'free': true});
        router.post('/first', (Request _) async {
          await DB.statement('create table if not exists firsts (n integer)');
          await DB.statement('insert into firsts values (1)');
          return {'first': true};
        });
        router.get('/guest', (Request _) => {'anybody': true});
        router.post('/after', (Request _) async {
          await Future<void>.delayed(const Duration(milliseconds: 20));
          // As a rollback, it comes when the route has answered.
          Timer.run(() => burn(20000000));
          return {'done': true};
        });
        router.get(
          '/stream',
          (Request _) => Response.stream(
            Stream.periodic(
              const Duration(milliseconds: 50),
              (n) => utf8.encode('$n\n'),
            ).take(4),
            contentType: 'text/plain',
          ),
        );
        router.get('/gone', (Request _) async {
          final database = Container.current.make<DatabaseManager>();
          await database.select('select 1', [], 'gone');
          await database.closeAll();
          Directory('gone').deleteSync(recursive: true);
          File('gone').writeAsStringSync('no directory any more');
          return {'gone': true};
        });
        router.get('/places', places);
        router.post('/commits', (Request _) async {
          await DB.statement('insert into notes (body) values (?)', ['kept']);
          await DB.unprepared('COMMIT');
          return {'commits': true};
        });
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
    // Its path has no link in it, as the working directory of a command never
    // has: macOS keeps its temporary directories behind one.
    project = Directory(
      Directory.systemTemp
          .createTempSync('daravel_profile_')
          .resolveSymbolicLinksSync(),
    );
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
    String? database,
    int? proxy,
  }) async {
    final shop = p.join(project.path, 'shop.sqlite');
    File(p.join(project.path, '.env')).writeAsStringSync(
      'APP_ENV=$environment\n'
      'APP_KEY=$key\n'
      '${database ?? 'DB_CONNECTION=sqlite\nDB_DATABASE=$shop\n'}',
    );
    final out = StringBuffer();
    final err = StringBuffer();
    Future<int> run() => IOOverrides.runZoned(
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
    final code = await (proxy == null
        ? run()
        : HttpOverrides.runZoned(
            run,
            findProxyFromEnvironment: (_, _) => 'PROXY 127.0.0.1:$proxy',
          ));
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
    double ms(String pattern) =>
        double.parse(RegExp(pattern).firstMatch(out)?[1] ?? '0');
    final burn = ms(
      r'\n  - `burn` \(lib/work\.dart:3\) computes ([\d.]+) ms of each answer '
      'itself',
    );
    expect(burn, isPositive, reason: out);
    // What a busy machine gives to others is outside the application, and is
    // named first where it is more than the function takes.
    final outside = ms(r'outside the application ([\d.]+) ms\n');
    const takes = r'^GET /api/burn\?token=\S+ takes [\d.]+ ms: ';
    expect(
      out.split('\n').first,
      matches(
        outside < burn
            ? '$takes'
                  r'[\d.]+ ms of it is CPU in burn \(lib/work\.dart:3\)\.$'
            : '$takes.*outside the application',
      ),
      reason: out,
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

  // What the first of the findings about waiting says, in milliseconds.
  double waits(String out) => double.parse(
    RegExp(
      r'The answer waits ([\d.]+) ms for something that is not the database',
    ).firstMatch(out)![1]!,
  );

  test('a query of SQLite takes nothing from what the answer waits for '
      'something else', () async {
    final (:code, :out, :err) = await profile([
      'GET',
      '/api/both',
      '--times=10',
    ]);
    expect(code, 0, reason: err);
    expect(waits(out), greaterThanOrEqualTo(98));
  });

  final postgres = Platform.environment['DARAVEL_TEST_PG'];
  test('two queries that a server runs at once are one wait for it', () async {
    final (:code, :out, :err) = await profile([
      'GET',
      '/api/asleep',
      '--times=10',
    ], database: 'DB_CONNECTION=pgsql\nDB_URL=$postgres\n');
    expect(code, 0, reason: err);
    expect(waits(out), inInclusiveRange(140, 200));
    expect(
      out.split('\n').first,
      matches(
        r'is waiting, and not for the database; the slowest query takes '
        r'\d+ ms in 2 runs\.$',
      ),
    );
  }, skip: postgres == null ? 'needs DARAVEL_TEST_PG' : false);

  test('a route that writes says how often it runs, and leaves nothing '
      'behind; outside local and testing it is refused', () async {
    final sent = await profile(['POST', '/api/notes', '--times=5']);
    expect(sent.code, 0, reason: sent.err);
    expect(sent.err, contains('POST /api/notes runs up to 11 times now'));
    expect(sent.err, contains('rolled back'));
    expect(sent.out, isNot(contains('rolled back')));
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

  test('only the command itself is answered, as the user it names; the '
      'application sees nothing of that, and the look-up is not the '
      "route's", () async {
    late Map<String, Object?> report;
    // A busy machine is outside the application too, now and then; a look-up
    // that counted would be there each time.
    for (var i = 0; i < 3; i++) {
      final (:code, :out, :err) = await profile([
        'GET',
        '/api/me',
        '--as=0012',
        '--times=5',
        '--json',
      ]);
      expect(code, 0, reason: err);
      report = jsonDecode(out) as Map<String, Object?>;
      if ((report['outside_ms']! as num) < 25) {
        break;
      }
    }
    final seen = jsonDecode(
      File(p.join(project.path, 'seen.json')).readAsStringSync(),
    ) as Map<String, Object?>;
    expect(seen['stranger'], [403, false]);
    expect(seen['user'], '0012');
    expect(seen['headers'], isNot(contains(contains('profile'))));
    expect(report['apart_ms'], greaterThan(25));
    expect(report['outside_ms'], lessThan(25));
  });

  test('no proxy of the environment sees a request', () async {
    var asked = 0;
    final proxy = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    proxy.listen((socket) {
      asked++;
      socket.destroy();
    });
    addTearDown(proxy.close);
    final (:code, out: _, :err) = await profile([
      'GET',
      '/api/burn',
      '--times=2',
    ], proxy: proxy.port);
    expect(asked, 0);
    expect(code, 0, reason: err);
  });

  test('answers of another kind than the first are counted on top, and the '
      'command fails', () async {
    final (:code, :out, :err) = await profile([
      'GET',
      '/api/flaky',
      '--times=30',
    ]);
    expect(code, 1, reason: err);
    expect(
      out.split('\n').first,
      matches(
        RegExp(
          r'^\d+ of \d+ requests were not answered like the first \(200\)',
        ),
      ),
    );
    expect(out, contains('median of 20'));
  });

  test('an application that hangs is stopped', () async {
    ProfileCommand.limit = const Duration(seconds: 4);
    addTearDown(() => ProfileCommand.limit = const Duration(minutes: 1));
    bool stopIt() => Process.killPid(
      int.parse(File(p.join(project.path, 'hang.pid')).readAsStringSync()),
      ProcessSignal.sigkill,
    );
    addTearDown(stopIt);
    final (:code, out: _, :err) = await profile(['GET', '/api/hang']);
    expect(code, 1);
    expect(err, contains('did not answer within 4 seconds'));
    expect(stopIt(), isFalse, reason: 'it still ran');
  }, timeout: const Timeout(Duration(seconds: 100)));

  test('a refused route that writes opens no database', () async {
    final untouched = p.join(project.path, 'untouched.sqlite');
    final (:code, :out, :err) = await profile(
      ['POST', '/api/notes', '--as=1'],
      environment: 'production',
      database: 'DB_CONNECTION=sqlite\nDB_DATABASE=$untouched\n',
    );
    expect(code, 1);
    expect(out, isEmpty);
    expect(err, contains('APP_ENV=production: pass --force'));
    expect(File(untouched).existsSync(), isFalse);
  });

  test('a database that does not answer ends it; without one a route that '
      'writes is asked once', () async {
    final closed = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = closed.port;
    await closed.close();
    final down = await profile(
      ['POST', '/api/free', '--times=3'],
      database:
          'DB_CONNECTION=pgsql\nDB_HOST=127.0.0.1\nDB_PORT=$port\n'
          'DB_DATABASE=shop\n',
    );
    expect(down.code, 1);
    expect(down.err, contains('the database [pgsql] cannot be reached'));
    expect(down.err, isNot(contains('runs')));

    final none = await profile(['POST', '/api/free'], database: '');
    expect(none.code, 0, reason: none.err);
    expect(none.err, contains('runs 1 time now, and what it writes stays'));
    expect(none.out, contains('median of 1'));
    expect(
      none.out,
      contains(
        '  Nothing was rolled back, as no database was found: what the route '
        'wrote stays.\n',
      ),
    );
  });

  test('what another isolate computes for the answer is not called its own, '
      'and is said', () async {
    final (:code, :out, :err) = await profile([
      'GET',
      '/api/isolate',
      '--times=10',
    ]);
    expect(code, 0, reason: err);
    expect(out, contains('cannot be attributed'));
  });

  test('what is recorded of 200 queries is not what the answer is made '
      'of', () async {
    // So many that a hundred samples say it: of 25 each is four percent.
    final (:code, :out, :err) = await profile([
      'GET',
      '/api/many',
      '--times=60',
      '--json',
    ]);
    expect(code, 0, reason: err);
    final report = jsonDecode(out) as Map<String, Object?>;
    final shares = report['cpu_shares']! as Map<String, Object?>;
    // `dartisan_cli` records them. With a stack for each query, and not only
    // for those of the first answer, that is two thirds of the CPU.
    expect(shares['packages'] ?? 0, lessThan(.35));
    expect(report['query_count'], 200);
  });

  test('a connection that only the code sets is a database, also before its '
      'file is there', () async {
    final flag = File(p.join(project.path, 'coded'))..createSync();
    addTearDown(flag.deleteSync);
    final (:code, out: _, :err) = await profile([
      'POST',
      '/api/first',
      '--times=3',
    ], database: '');
    expect(code, 0, reason: err);
    expect(err, contains('that is rolled back'));
    final database = sqlite3.open(p.join(project.path, 'coded.sqlite'));
    addTearDown(database.close);
    expect(
      database.select("select name from sqlite_master where name = 'firsts'"),
      isEmpty,
    );
  });

  test('a route that ends the transaction around it is asked once, and the '
      'command says that what it wrote stays', () async {
    final (:code, :out, :err) = await profile([
      'POST',
      '/api/commits',
      '--times=3',
    ]);
    expect(code, 1);
    expect(out, isEmpty);
    expect(err, contains('what it wrote stays'));
    // The route answers there as ever.
    expect(err, isNot(contains('`dartisan serve` shows the error')));
    final database = sqlite3.open(p.join(project.path, 'shop.sqlite'));
    addTearDown(database.close);
    final kept = database.select("select 1 from notes where body = 'kept'");
    expect(kept, hasLength(1));
  });

  test('a user who is gone meanwhile ends it: the others would be asked as a '
      'guest', () async {
    final (:code, :out, :err) = await profile([
      'GET',
      '/api/guest',
      '--as=leaving',
      '--times=5',
    ]);
    expect(code, 1);
    expect(out, isEmpty);
    expect(err, contains('the user of --as is not found any more'));
  });

  test('what the process does once a route that writes has answered is not '
      "the route's", () async {
    final (:code, :out, :err) = await profile([
      'POST',
      '/api/after',
      '--times=10',
      '--json',
    ]);
    expect(code, 0, reason: err);
    final report = jsonDecode(out) as Map<String, Object?>;
    final cpu =
        (report['cpu_ms']! as num) + (report['unattributed_ms']! as num);
    expect(cpu, lessThan(20));
    expect(report['functions'].toString(), isNot(contains('burn')));
  });

  test('an answer that is a stream is not measured, and it says so', () async {
    final (:code, :out, :err) = await profile([
      'GET',
      '/api/stream',
      '--times=2',
    ]);
    expect(code, 1);
    expect(out, isEmpty);
    expect(err, contains('answers with a stream, which is not measured'));
  });

  test('a recording that cannot be read ends it with a message', () async {
    final flag = File(p.join(project.path, 'coded'))..createSync();
    addTearDown(flag.deleteSync);
    final (:code, :out, :err) = await profile([
      'GET',
      '/api/gone',
      '--times=2',
    ]);
    expect(code, 1);
    expect(out, isEmpty);
    expect(err, contains('/api/gone cannot be profiled: it failed with'));
  });

  test('a statement of several places is that of the one that asks it most, '
      'and says that there is another', () async {
    final (:code, :out, :err) = await profile([
      'GET',
      '/api/places',
      '--times=5',
      '--json',
    ]);
    expect(code, 0, reason: err);
    final report = jsonDecode(out) as Map<String, Object?>;
    final query = (report['queries']! as List<Object?>).single! as Map;
    expect(query['count'], 25);
    expect(query['from'], 'bootstrap/app.dart:98');
    expect(query['other_places'], 1);
  });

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
