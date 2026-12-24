import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:daravel/daravel.dart';
import 'package:daravel_session/daravel_session.dart';
import 'package:test/test.dart';

import '../../daravel/test/support/temp_directory.dart';

/// How long work that goes on after its response may take to show what it
/// must not do: nothing tells when it has ended, and Windows is slower.
final _lateWork = Duration(milliseconds: Platform.isWindows ? 500 : 50);

/// How long a logout may go on after the `503` of its request.
const _logoutLimit = Duration(seconds: 10);

/// A session that ended while another request ran with it: the slower one
/// must not bring it back, and what worked for parallel requests before
/// still does. In every driver, and with a handler of the application's own;
/// what is kept in the database on PostgreSQL too, with `DARAVEL_TEST_PG`.
void main() {
  final pg = Platform.environment['DARAVEL_TEST_PG'];
  final drivers = <String, Map<String, String>>{
    'file': {'SESSION_DRIVER': 'file'},
    'database': {'SESSION_DRIVER': 'database'},
    'array': {'SESSION_DRIVER': 'array'},
    'cache, database store': {
      'SESSION_DRIVER': 'cache',
      'SESSION_STORE': 'database',
    },
    'cache, file store': {'SESSION_DRIVER': 'cache', 'SESSION_STORE': 'file'},
    'cache, memory store': {
      'SESSION_DRIVER': 'cache',
      'SESSION_STORE': 'memory',
    },
    'cache, process store': {
      'SESSION_DRIVER': 'cache',
      'SESSION_STORE': 'process',
    },
    'a handler that cannot replace': {'SESSION_DRIVER': 'plain'},
    if (pg != null && pg.isNotEmpty) ...{
      'database on PostgreSQL': {'SESSION_DRIVER': 'database', ..._onPg(pg)},
      'cache, database store on PostgreSQL': {
        'SESSION_DRIVER': 'cache',
        'SESSION_STORE': 'database',
        ..._onPg(pg),
      },
    },
  };

  for (final MapEntry(key: driver, value: env) in drivers.entries) {
    final onPg = env['DB_CONNECTION'] == 'pgsql';
    group(driver, tags: onPg ? 'integration' : null, () {
      late Application app;
      late Map<String, Completer<void>> gates;
      late Map<String, Completer<void>> entered;

      Future<void> start([Map<String, String> more = const {}]) async {
        gates = {};
        entered = {};
        final base = Directory.systemTemp.createTempSync('daravel_ended');
        addTearDown(() => deleteTempDirectory(base));
        final started = app = _app(base.path, {...env, ...more}, (gate) async {
          entered[gate]?.complete();
          await gates[gate]?.future;
        });
        await app.boot();
        addTearDown(started.shutdown);
        await started.run(() async {
          if (onPg) {
            addTearDown(
              () => started.run(
                () => DB.statement('DROP SCHEMA IF EXISTS $_schema CASCADE'),
              ),
            );
            await DB.statement('DROP SCHEMA IF EXISTS $_schema CASCADE');
            await DB.statement('CREATE SCHEMA $_schema');
          }
          await App.make<Migrator>().run();
          for (final name in ['Ann', 'Bob']) {
            await DB.table('users').insert({
              'name': name,
              'password': 'x',
              'remember_token': 'token-of-$name',
            });
          }
        });
      }

      setUp(start);

      Future<Response> get(String path, _Jar jar) => jar.send(app, path);

      Future<String> body(String path, _Jar jar) async =>
          text(await get(path, jar));

      /// Sends [path] as [jar] is now and returns once its route waits;
      /// calling the result lets it end.
      Future<Future<Response> Function()> slow(String path, _Jar jar) async {
        final gate = Uri.parse(path).queryParameters['gate']!;
        gates[gate] = Completer<void>();
        entered[gate] = Completer<void>();
        final response = jar.send(app, path);
        await entered[gate]!.future;
        return () {
          gates[gate]!.complete();
          return response;
        };
      }

      test('a slower request does not undo a logout', () async {
        for (final logout in ['/logout', '/logout-guard-only']) {
          final jar = _Jar();
          await get('/login?id=1', jar);
          final stolen = jar.copy();
          expect(await body('/who', jar), 'web 1');

          final finish = await slow('/slow?gate=a', jar);
          await get(logout, jar);
          final after = jar.copy();
          final late = await finish();

          expect(late.status, 200);
          expect(late.headers.all('set-cookie'), isEmpty, reason: logout);
          expect(await body('/who', stolen), 'guest', reason: logout);
          expect(await body('/who', after), 'guest', reason: logout);
        }
      });

      test('nor after a guest came with the old id', () async {
        final jar = _Jar();
        await get('/login?id=1', jar);
        final stolen = jar.copy();
        final finish = await slow('/slow?gate=a', jar);
        await get('/logout', jar);
        final guest = stolen.copy();
        expect(await body('/who', guest), 'guest');
        expect(guest.session, isNot(stolen.session));
        await finish();
        expect(await body('/who', stolen.copy()), 'guest');
      });

      test('nor under a new id of its own', () async {
        for (final path in ['/regenerate', '/regenerate-keep']) {
          final jar = _Jar();
          await get('/login?id=1', jar);
          final own = jar.copy();
          final finish = await slow('$path?gate=a', own);
          await get('/logout', jar);
          expect((await finish()).headers.all('set-cookie'), isEmpty);
          expect(await body('/who', own), 'guest', reason: path);
        }
      });

      test('nor when the session ends after it changed its id', () async {
        final jar = _Jar();
        await get('/login?id=1', jar);
        final own = jar.copy();
        final finish = await slow('/regenerate-then-wait?gate=a', own);
        await get('/logout', jar);
        await finish();
        expect(await body('/who', own), 'guest');
      });

      test('a login of its own stands, without the other user', () async {
        final jar = _Jar();
        await get('/login?id=1', jar);
        final own = jar.copy();
        final finish = await slow('/login-admin?id=2&gate=a', own);
        await get('/logout', jar);
        await finish();
        expect(await body('/who', own), 'admin 2');
      });

      test('two new ids at once: either response keeps the user', () async {
        for (final (path, who) in [
          ('/regenerate?', 'web 1'),
          ('/regenerate-keep?', 'web 1'),
          ('/login-admin?id=2&', 'web 1 admin 2'),
          ('/logout-admin?', 'web 1'),
        ]) {
          final jar = _Jar();
          await get('/login?id=1', jar);
          if (path.startsWith('/logout')) {
            await get('/login-admin?id=2', jar);
          }
          await get('/put?key=n&value=1', jar);
          final (first, second) = (jar.copy(), jar.copy());
          final finish = await slow('${path}gate=a', second);
          await get(path, first);
          await finish();
          for (final each in [first, second]) {
            expect(await body('/who-all', each), who, reason: path);
            expect(await body('/value?key=n', each), '1', reason: path);
          }
        }
      });

      test('nor do they once the first of them has logged out', () async {
        for (final path in ['/regenerate?', '/login-admin?id=2&']) {
          final jar = _Jar();
          await get('/login?id=1', jar);
          final (first, second) = (jar.copy(), jar.copy());
          final finish = await slow('${path}gate=a', second);
          await get('/regenerate', first);
          await get('/regenerate', first);
          await get('/logout', first);
          await finish();
          expect(await body('/who-all', second), isNot(contains('web')));
        }
      });

      test('a logout ends the session where it has moved meanwhile', () async {
        for (final logoutLast in [true, false]) {
          final jar = _Jar();
          await get('/login?id=1', jar);
          final (moving, out) = (jar.copy(), jar.copy());
          final logout = await slow('/logout?gate=a', out);
          final move = await slow('/regenerate-at-once?gate=b', moving);
          for (final finish in logoutLast ? [move, logout] : [logout, move]) {
            await finish();
          }
          expect(await body('/who', moving), 'guest', reason: '$logoutLast');
          expect(await body('/who', out), 'guest', reason: '$logoutLast');
        }
      });

      test('also with several guards, whose session moves meanwhile', () async {
        // One guard after the other, and `session.invalidate()` at the end
        // or alone.
        for (final path in ['/logout', '/logout-both', '/invalidate']) {
          for (final logoutLast in [true, false]) {
            final jar = _Jar();
            await get('/login?id=1', jar);
            await get('/login-admin?id=2', jar);
            expect(await body('/who-all', jar), 'web 1 admin 2');
            final (moving, out) = (jar.copy(), jar.copy());
            final logout = await slow('$path?gate=a', out);
            final move = await slow('/regenerate-at-once?gate=b', moving);
            for (final finish in logoutLast ? [move, logout] : [logout, move]) {
              expect((await finish()).status, 200);
            }
            final reason = '$path, logout last: $logoutLast';
            expect(await body('/who-all', moving), 'guest', reason: reason);
            expect(await body('/who-all', out), 'guest', reason: reason);
          }
        }
      });

      test('a guard that stays logged in keeps its session', () async {
        final jar = _Jar();
        await get('/login?id=1', jar);
        await get('/login-admin?id=2', jar);
        await get('/put?key=cart&value=full', jar);
        await get('/logout-guard-only', jar);
        expect(await body('/who-all', jar), 'admin 2');
        expect(await body('/value?key=cart', jar), 'full');
      });

      test('a new id in a transaction that rolls back', () async {
        // The store of the session is in the transaction: what the guide says
        // of the `database` driver and the `database` cache store.
        final undone = driver.contains('database');
        for (final (what, who) in [
          ('regenerate', 'web 1'),
          ('login', 'web 2'),
          ('invalidate', 'guest'),
        ]) {
          final jar = _Jar();
          await get('/login?id=1', jar);
          final old = jar.copy();
          final response = await get('/rolled-back?do=$what&id=2', jar);
          final lost = undone && what == 'regenerate';
          expect(
            response.headers.all('set-cookie'),
            lost ? isEmpty : isNotEmpty,
            reason: what,
          );
          expect(
            await body('/value?key=note', jar),
            lost ? 'none' : 'failed',
            reason: what,
          );
          expect(await body('/who-all', jar), who, reason: what);
          expect(
            await body('/who-all', old),
            undone ? 'web 1' : 'guest',
            reason: 'the old id after $what',
          );
        }
      });

      test('but not the login of another user there', () async {
        final jar = _Jar();
        await get('/login?id=1', jar);
        final (other, out) = (jar.copy(), jar.copy());
        final logout = await slow('/logout?gate=a', out);
        await get('/login-admin?id=2', other);
        await logout();
        expect(await body('/who-all', other), 'web 1 admin 2');
      });

      test('the place of the id before is no session', () async {
        final jar = _Jar();
        await get('/login?id=1', jar);
        final old = jar.session!;
        await get('/regenerate', jar);
        for (final id in [old, '${sha1.convert(utf8.encode('moved:$old'))}']) {
          final other = _Jar()..cookies[_cookie] = id;
          expect(await body('/all', other), '_token');
          expect(other.session, isNot(id));
        }
        expect(await body('/who', jar), 'web 1');
      });

      for (final mode in ['observe', 'enforce']) {
        test('a request that goes on after its timeout does not undo a logout '
            '(HTTP_CANCEL_ON_TIMEOUT=$mode)', () async {
          await start({'HTTP_CANCEL_ON_TIMEOUT': mode});
          for (final work in ['put', 'regenerate', 'regenerate-first']) {
            final jar = _Jar();
            await get('/login?id=1', jar);
            final stolen = jar.copy();
            final finish = await slow('/timed?gate=a&work=$work', jar.copy());
            // Answered while its work still waits.
            await Future<void>.delayed(const Duration(milliseconds: 350));
            await get('/logout', jar);
            final late = await finish();
            await Future<void>.delayed(_lateWork);

            expect(late.status, 503, reason: work);
            expect(late.headers.all('set-cookie'), isEmpty, reason: work);
            expect(await body('/who', stolen), 'guest', reason: work);
            expect(await body('/who', jar), 'guest', reason: work);
          }
        });

        test('a logout called after the timeout of its request does not '
            'happen (HTTP_CANCEL_ON_TIMEOUT=$mode)', () async {
          await start({'HTTP_CANCEL_ON_TIMEOUT': mode});
          final jar = _Jar();
          await get('/login?id=1', jar);
          final finish = await slow('/timed?gate=a&work=logout', jar);
          await Future<void>.delayed(const Duration(milliseconds: 350));
          final late = await finish();
          await Future<void>.delayed(_lateWork);

          expect(late.status, 503);
          expect(await body('/who', jar), 'web 1');
        });
      }

      for (final mode in ['observe', 'enforce']) {
        test('a logout that goes on after its timeout ends the session '
            '(HTTP_CANCEL_ON_TIMEOUT=$mode)', () async {
          await start({'HTTP_CANCEL_ON_TIMEOUT': mode});
          final jar = _Jar();
          await get('/login?id=1', jar);
          final stolen = jar.copy();
          final finish = await slow('/logout-timed?gate=token', jar);
          await Future<void>.delayed(const Duration(milliseconds: 350));
          expect((await finish()).status, 503);
          // The logout still runs. Each look is with the cookie from before.
          final waited = Stopwatch()..start();
          var who = await body('/who', stolen.copy());
          while (who != 'guest' && waited.elapsed < _logoutLimit) {
            await Future<void>.delayed(const Duration(milliseconds: 20));
            who = await body('/who', stolen.copy());
          }
          expect(who, 'guest');
        });
      }

      test('session.invalidate() ends the session for cancelled work '
          'too', () async {
        final jar = _Jar();
        await get('/login?id=1', jar);
        final stolen = jar.copy();
        await get('/invalidate-cancelled', jar);
        expect(await body('/who', stolen), 'guest');
      });

      if (env['SESSION_DRIVER'] == 'database') {
        test('one row per user is enough to change the id', () async {
          await app.run(
            () => DB.statement(
              'CREATE UNIQUE INDEX one_each ON sessions (user_id)',
            ),
          );
          final jar = _Jar();
          await get('/login?id=1', jar);
          for (final path in ['/regenerate', '/login-admin?id=2']) {
            final before = jar.session;
            await get(path, jar);
            expect(jar.session, isNot(before));
            expect(await body('/who', jar), startsWith('web 1'));
          }
        });

        test('nor when its rows are deleted after it changed its id', () async {
          final jar = _Jar();
          await get('/login?id=1', jar);
          final finish = await slow('/regenerate-at-once?gate=a', jar);
          await app.run(() async {
            final rows = await DB.table('sessions').get();
            expect(
              rows.map((row) => row['user_id']),
              unorderedEquals([1, null]),
            );
            await DB.table('sessions').where('user_id', 1).delete();
          });
          await finish();
          expect(await body('/who', jar), 'guest');
        });
      }

      test('a slower request does not undo a login', () async {
        final jar = _Jar();
        await get('/put?key=n&value=1', jar);
        final finish = await slow('/slow?gate=a', jar);
        await get('/login?id=1', jar);
        expect((await finish()).headers.all('set-cookie'), isEmpty);
        expect(await body('/who', jar), 'web 1');
      });

      test('two logins at once: either response is logged in', () async {
        final jar = _Jar();
        await get('/put?key=n&value=1', jar);
        final (first, second) = (jar.copy(), jar.copy());
        final finish = await slow('/login?id=1&gate=a', second);
        await get('/login?id=1', first);
        await finish();
        expect(await body('/who', first), 'web 1');
        expect(await body('/who', second), 'web 1');
        expect(await body('/value?key=n', second), '1');
      });

      test('two logouts at once leave a working guest', () async {
        final jar = _Jar();
        await get('/login?id=1', jar);
        final (first, second) = (jar.copy(), jar.copy());
        final finish = await slow('/logout?gate=a', second);
        await get('/logout', first);
        await finish();
        await get('/put?key=n&value=1', second);
        expect(await body('/value?key=n', second), '1');
        expect(await body('/who', second), 'guest');
      });

      test('two slow requests of one session stay logged in', () async {
        final jar = _Jar();
        await get('/login?id=1', jar);
        final id = jar.session;
        final one = await slow('/slow?gate=a', jar);
        final two = await slow('/slow?gate=b', jar);
        for (final finish in [two, one]) {
          final response = await finish();
          expect(response.headers.all('set-cookie'), hasLength(2));
          expect(jar.session, id);
        }
        expect(await body('/who', jar), 'web 1');
      });

      test('an unchanged session saved twice in a second is kept', () async {
        final jar = _Jar();
        await get('/login?id=1', jar);
        for (var i = 0; i < 4; i++) {
          final response = await get('/who', jar);
          expect(text(response), 'web 1');
          expect(response.headers.all('set-cookie'), hasLength(2));
        }
      });

      test('flash data beside a parallel request', () async {
        final jar = _Jar();
        await get('/login?id=1', jar);
        // One that loaded the message too and ends after the page showed it.
        await get('/flash?value=saved', jar);
        final reader = await slow('/slow?gate=a', jar);
        expect(await body('/value?key=status', jar), 'saved');
        await reader();
        expect(await body('/value?key=status', jar), 'none');
        // One that comes and goes while the message is being made.
        final writer = await slow('/flash?value=again&gate=b', jar);
        expect(await body('/who', jar), 'web 1');
        await writer();
        expect(await body('/value?key=status', jar), 'again');
        expect(await body('/value?key=status', jar), 'none');
        expect(await body('/who', jar), 'web 1');
      });

      test('an application may use any name in its session', () async {
        for (final key in ['_moved_to', '__daravel_moved_to']) {
          for (final value in ['checkout', 'M' * Session.idLength]) {
            final jar = _Jar();
            await get('/login?id=1', jar);
            await get('/put?key=$key&value=$value', jar);
            final id = jar.session;
            expect(await body('/value?key=$key', jar), value);
            expect(await body('/who', jar), 'web 1');
            expect(jar.session, id);
          }
        }
      });

      test('the remember cookie logs in once the session is gone', () async {
        final jar = _Jar();
        await get('/login?id=1&remember=1', jar);
        jar.cookies[_cookie] = 'Z' * Session.idLength;
        final (one, two) = (jar.copy(), jar.copy());
        final finish = await slow('/slow?gate=a', one);
        expect(await body('/who', two), 'web 1');
        await finish();
        for (final each in [one, two]) {
          each.cookies.removeWhere((name, _) => name.startsWith('remember'));
          expect(await body('/who', each), 'web 1');
        }
      });

      test('nor does it while a logout replaces its token', () async {
        final jar = _Jar();
        await get('/login?id=1&remember=1', jar);
        final other = jar.copy();
        gates['token'] = Completer<void>();
        entered['token'] = Completer<void>();
        final logout = get('/logout', jar);
        await entered['token']!.future;
        await get('/who', other);
        gates['token']!.complete();
        await logout;
        expect(await body('/who', other), 'guest');
      });

      test('an id the store does not know is not taken', () async {
        final jar = _Jar()..cookies[_cookie] = 'A' * Session.idLength;
        await get('/put?key=n&value=1', jar);
        expect(jar.session, isNot('A' * Session.idLength));
        expect(await body('/value?key=n', jar), '1');
      });
    });
  }

  // Servers of 1.29, 1.30 and 1.31 may share one store.
  test('the entry at the old id is the same in every version', () async {
    final login = 'login_web_${'a' * 40}';
    for (final (serialization, text) in [
      ('php', (String id) => 'a:1:{s:18:"__daravel_moved_to";s:40:"$id";}'),
      ('json', (String id) => '{"__daravel_moved_to":"$id"}'),
    ]) {
      final handler = ArraySessionHandler(lifetime: const Duration(minutes: 1));
      Session session([String? id]) => Session(
        name: 's',
        handler: handler,
        id: id,
        serialization: serialization,
      );
      final old = session();
      await old.start();
      old.put(login, 1);
      await old.save();
      final held = handler.payloads[old.id]!;
      final moving = session(old.id);
      await moving.start();
      await moving.regenerate(destroy: true);
      final place = '${sha1.convert(utf8.encode('moved:${old.id}'))}';
      expect(handler.payloads[place], text(moving.id));

      // Written by another version, in the other format too.
      for (final own in [
        text(moving.id),
        'a:1:{s:18:"__daravel_moved_to";s:40:"${moving.id}";}',
        '{"__daravel_moved_to":"${moving.id}"}',
      ]) {
        await handler.write(old.id, held);
        final other = session(old.id);
        await other.start();
        await handler.destroy(old.id);
        await handler.write(place, own);
        await other.regenerate(destroy: true);
        await other.save();
        expect(other.isGone, isFalse, reason: own);
        expect(handler.payloads, contains(other.id));
      }

      // What a logout leaves that finds its session gone.
      await handler.write(old.id, held);
      final leaving = session(old.id);
      await leaving.start();
      await handler.destroy(old.id);
      await leaving.invalidate();
      final mark = '${sha1.convert(utf8.encode('ended:${old.id}'))}';
      expect(handler.payloads[mark], text(leaving.id));
    }
  });

  test('a failed destroy can be recovered from as before', () async {
    // The runtime type of the future decides what the callback may return.
    final handlers = <SessionHandler>[
      ArraySessionHandler(lifetime: Duration.zero),
      FileSessionHandler('unused', lifetime: Duration.zero),
      DatabaseSessionHandler(lifetime: Duration.zero),
      CacheSessionHandler(
        CacheRepository(MemoryStore()),
        lifetime: Duration.zero,
      ),
    ];
    for (final handler in handlers) {
      final destroyed = handler.destroy('x' * Session.idLength);
      expect(destroyed, isNot(isA<Future<bool>>()), reason: '$handler');
      await destroyed.catchError((Object error) {});
    }
  });

  test('a row of the same user under another id is left alone', () async {
    final app = Application.configure(basePath: '.')
        .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withMigrations(const [CreateSessionsTable()])
        .withLogLevel(LogLevel.emergency)
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    await app.run(() async {
      await App.make<Migrator>().run();
      await DB.statement(
        'CREATE UNIQUE INDEX one_each ON sessions (user_agent)',
      );
      final handler = DatabaseSessionHandler(
        lifetime: const Duration(hours: 1),
      );
      final request = Request.fake(headers: {'user-agent': 'one'});
      await handler.write('a', 'first', request: request);
      await handler.write('b', 'second', request: request);
      expect(await handler.read('a'), 'first');
      expect(await handler.read('b'), isNull);
      await handler.write('a', 'third', request: request);
      expect(await handler.read('a'), 'third');
    });
  });

  test("a driver of the application's own keeps sessions", () async {
    final dir = Directory.systemTemp.createTempSync('daravel_driver');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = '${dir.path}/app.sqlite';
    final app = Application.configure(basePath: dir.path)
        .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': file})
        .withConfig<DatabaseConfig>(
          (env) =>
              DatabaseConfig.fromEnv(env, basePath: dir.path).withConnections({
                'own': ConnectionConfig(
                  driver: 'custom_sqlite',
                  database: file,
                ),
              }),
        )
        .withDatabaseDriver('custom_sqlite', SqliteDriver.fromConfig)
        .withMigrations(const [CreateSessionsTable()])
        .withLogLevel(LogLevel.emergency)
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    await app.run(() async {
      await App.make<Migrator>().run();
      final handler = DatabaseSessionHandler(
        connection: 'own',
        lifetime: const Duration(hours: 1),
      );
      await handler.write('a', 'one');
      await handler.write('a', 'two');
      expect(await handler.read('a'), 'two');
      expect(await handler.replace('a', 'three'), isTrue);
      expect(await handler.remove('a'), isTrue);
    });
  });

  test('a MySQL driver that names no errors keeps sessions', () async {
    final dir = Directory.systemTemp.createTempSync('daravel_driver');
    addTearDown(() => dir.deleteSync(recursive: true));
    final app = Application.configure(basePath: dir.path)
        .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': '${dir.path}/a.sqlite'})
        .withConfig<DatabaseConfig>(
          (env) =>
              DatabaseConfig.fromEnv(env, basePath: dir.path).withConnections({
                'own': ConnectionConfig(
                  driver: 'plain_mysql',
                  database: '${dir.path}/a.sqlite',
                ),
              }),
        )
        .withDatabaseDriver(
          'plain_mysql',
          (name, config) => _PlainMySql(SqliteDriver.fromConfig(name, config)),
        )
        .withMigrations(const [CreateSessionsTable()])
        .withLogLevel(LogLevel.emergency)
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    await app.run(() async {
      await App.make<Migrator>().run();
      final handler = DatabaseSessionHandler(
        connection: 'own',
        lifetime: const Duration(hours: 1),
      );
      await handler.write('a', 'one');
      await handler.write('a', 'two');
      expect(await handler.read('a'), 'two');

      await DB.statement('CREATE UNIQUE INDEX one_ip ON sessions (user_agent)');
      final request = Request.fake(headers: {'user-agent': 'one'});
      await handler.write('b', 'three', request: request);
      await expectLater(
        handler.write('c', 'four', request: request),
        throwsA(
          isA<QueryException>().having(
            (error) => error.sql.toLowerCase(),
            'sql',
            startsWith('insert'),
          ),
        ),
        reason: 'no row to update: the first error',
      );
      expect(await handler.read('b'), 'three');
    });
  });

  test('a session saved twice by the route is one session', () async {
    final handler = ArraySessionHandler(lifetime: const Duration(minutes: 1));
    final session = Session(name: 's', handler: handler);
    await session.start();
    session.put('n', 1);
    await session.save();
    session.put('n', 2);
    await session.save();
    expect(session.isGone, isFalse);
    expect(handler.payloads.keys, [session.id]);
    await handler.destroy(session.id);
    await session.save();
    expect(session.isGone, isTrue);
    expect(handler.payloads, isEmpty);
  });
}

/// A driver of an application that says it speaks MySQL, and nothing about
/// its errors ([QueryErrors]).
final class _PlainMySql implements DatabaseDriver {
  _PlainMySql(this._inner);

  final DatabaseDriver _inner;

  @override
  SqlDialect get dialect => SqlDialect.mysql;

  @override
  String get name => 'plain_mysql';

  @override
  bool get isConnected => _inner.isConnected;

  @override
  Future<void> connect() => _inner.connect();

  @override
  Future<void> close() => _inner.close();

  @override
  Future<List<Map<String, Object?>>> select(
    String sql, [
    List<Object?> bindings = const [],
  ]) => _inner.select(sql, bindings);

  @override
  Future<int> execute(String sql, [List<Object?> bindings = const []]) =>
      _inner.execute(sql, bindings);

  @override
  Future<Object?> insertGetId(
    String sql, [
    List<Object?> bindings = const [],
  ]) => _inner.insertGetId(sql, bindings);

  @override
  Future<T> transaction<T>(Future<T> Function(QueryExecutor tx) body) =>
      _inner.transaction(body);
}

String text(Response response) =>
    utf8.decode((response.body as BytesBody).bytes);

const String _cookie = 'my_app_session';

/// A browser's cookies.
final class _Jar {
  final Map<String, String> cookies = {};

  String? get session => cookies[_cookie];

  _Jar copy() => _Jar()..cookies.addAll(cookies);

  Future<Response> send(Application app, String path) async {
    final uri = Uri.parse(path);
    final response = await app.handle(
      Request.fake(
        path: uri.path,
        query: uri.queryParameters,
        headers: {
          'cookie': [
            for (final MapEntry(:key, :value) in cookies.entries) '$key=$value',
          ].join('; '),
        },
      ),
    );
    for (final line in response.headers.all('set-cookie')) {
      final pair = line.split(';').first;
      final cut = pair.indexOf('=');
      cookies[pair.substring(0, cut)] = pair.substring(cut + 1);
    }
    return response;
  }
}

/// A schema of its own: other test files use the same database.
const String _schema = 'daravel_ended_session';

Map<String, String> _onPg(String url) => {
  'DB_CONNECTION': 'pgsql',
  'DB_URL': url,
  'DB_SEARCH_PATH': _schema,
};

Application _app(
  String base,
  Map<String, String> env,
  Future<void> Function(String? gate) wait,
) => Application.configure(basePath: base)
    .withEnv({
      'APP_ENV': 'testing',
      'APP_NAME': 'My App',
      'AUTH_GUARD': 'web',
      'APP_KEY': 'base64:AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=',
      'DB_DATABASE': ':memory:',
      ...env,
    })
    .withLogLevel(LogLevel.emergency)
    .withSession()
    .withMigrations(const [
      CreateSessionsTable(),
      CreateCacheTable(),
      _CreateUsers(),
    ])
    .withProviders([_Plain()])
    .withAuth(
      (auth) => auth
        ..session<_User>('web', _Users(wait))
        ..session<_User>('admin', ModelUserProvider<_User>(_User.definition)),
    )
    .withRouting(
      // Without cookie encryption, for the ids to be seen.
      webMiddleware: const ['session', 'csrf'],
      web: (router) {
        StatefulGuard<_User> guard(String name) =>
            Auth.guard(name) as StatefulGuard<_User>;
        Future<_User> user(Request request) async =>
            (await _User.definition.query().find(request.queryInt('id')))!;
        router
          ..get('/login', (Request request) async {
            await wait(request.query['gate']);
            await guard('web').login(
              await user(request),
              remember: request.query['remember'] != null,
            );
            return 'in';
          })
          ..get('/login-admin', (Request request) async {
            await wait(request.query['gate']);
            await guard('admin').login(await user(request));
            return 'in';
          })
          ..get('/logout', (Request request) async {
            await wait(request.query['gate']);
            await guard('web').logout();
            await request.session.invalidate();
            request.session.regenerateToken();
            return 'out';
          })
          ..get('/rolled-back', (Request request) async {
            final session = request.session;
            await expectLater(
              DB.transaction(() async {
                await switch (request.query['do']) {
                  'regenerate' => session.regenerate(destroy: true),
                  'login' => guard('web').login(await user(request)),
                  _ => session.invalidate(),
                };
                throw StateError('rolls back');
              }),
              throwsStateError,
            );
            session.flash('note', 'failed');
            return 'done';
          })
          ..get('/logout-both', (Request request) async {
            await wait(request.query['gate']);
            await guard('web').logout();
            await guard('admin').logout();
            await request.session.invalidate();
            return 'out';
          })
          ..get('/invalidate', (Request request) async {
            await wait(request.query['gate']);
            await request.session.invalidate();
            return 'out';
          })
          ..get('/logout-timed', (_) async {
            await guard('web').logout();
            return 'out';
          }).timeout(const Duration(milliseconds: 300))
          ..get('/invalidate-cancelled', (Request request) async {
            final token = CancellationToken()..cancel('no longer wanted');
            await token.run(request.session.invalidate);
            return 'out';
          })
          ..get('/logout-guard-only', (_) async {
            await guard('web').logout();
            return 'out';
          })
          ..get('/slow', (Request request) async {
            final id = await Auth.guard('web').id();
            await wait(request.query['gate']);
            request.session.put('slow', request.query['gate']);
            return 'slow $id';
          })
          ..get('/timed', (Request request) async {
            final work = request.query['work'];
            await Auth.guard('web').id();
            if (work == 'regenerate-first') {
              await request.session.regenerate();
            }
            await wait(request.query['gate']);
            if (work == 'logout') {
              await guard('web').logout();
              await request.session.invalidate();
            }
            if (work == 'regenerate') {
              await request.session.regenerate(destroy: true);
            }
            request.session.put('slow', work);
            return 'late';
          }).timeout(const Duration(milliseconds: 300))
          ..get('/regenerate', (Request request) async {
            await wait(request.query['gate']);
            await request.session.regenerate(destroy: true);
            return 'new id';
          })
          ..get('/regenerate-at-once', (Request request) async {
            await request.session.regenerate(destroy: true);
            await wait(request.query['gate']);
            return 'new id';
          })
          ..get('/logout-admin', (Request request) async {
            await wait(request.query['gate']);
            await guard('admin').logout();
            return 'out';
          })
          ..get('/all', (Request request) => request.session.all.keys.join(' '))
          ..get('/who-all', (_) async {
            final ids = [
              for (final name in ['web', 'admin'])
                if (await Auth.guard(name).id() case final id?) '$name $id',
            ];
            return ids.isEmpty ? 'guest' : ids.join(' ');
          })
          ..get('/regenerate-keep', (Request request) async {
            await wait(request.query['gate']);
            await request.session.regenerate();
            return 'new id';
          })
          ..get('/regenerate-then-wait', (Request request) async {
            await request.session.regenerate();
            await wait(request.query['gate']);
            return 'new id';
          })
          ..get('/flash', (Request request) async {
            await wait(request.query['gate']);
            request.session.flash('status', request.query['value']);
            return 'flashed';
          })
          ..get('/put', (Request request) {
            request.session.put(request.query['key']!, request.query['value']);
            return 'put';
          })
          ..get(
            '/value',
            (Request request) =>
                '${request.session.get<Object>(request.query['key']!) ?? 'none'}',
          )
          ..get('/who', (_) async {
            for (final name in ['web', 'admin']) {
              if (await Auth.guard(name).id() case final id?) {
                return '$name $id';
              }
            }
            return 'guest';
          });
      },
    )
    .create();

/// `SESSION_DRIVER=plain`: a handler written against [SessionHandler] alone.
final class _Plain extends ServiceProvider {
  @override
  void boot(Container container) => container.make<SessionManager>().extend(
    'plain',
    (config) => _PlainHandler(ArraySessionHandler(lifetime: config.lifetime)),
  );
}

final class _PlainHandler implements SessionHandler {
  _PlainHandler(this._inner);

  final ArraySessionHandler _inner;

  @override
  Future<String?> read(String id) => _inner.read(id);

  @override
  Future<void> write(String id, String payload, {Request? request}) =>
      _inner.write(id, payload, request: request);

  @override
  Future<void> destroy(String id) => _inner.destroy(id);

  @override
  Future<void> gc(Duration lifetime) => _inner.gc(lifetime);
}

/// Waits before a new remember token is stored.
final class _Users implements UserProvider<_User> {
  _Users(this._wait);

  final Future<void> Function(String? gate) _wait;
  final _users = ModelUserProvider<_User>(_User.definition);

  @override
  Future<void> updateRememberToken(_User user, String token) async {
    await _wait('token');
    await _users.updateRememberToken(user, token);
  }

  @override
  Future<_User?> retrieveById(Object id) => _users.retrieveById(id);

  @override
  Future<_User?> retrieveByToken(Object id, String token) =>
      _users.retrieveByToken(id, token);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _User extends Model with AuthenticatableModel {
  static final ModelDefinition<_User> definition = ModelDefinition<_User>(
    table: 'users',
    factory: _User.new,
  );

  @override
  ModelDefinition<_User> get modelDefinition => definition;
}

final class _CreateUsers extends Migration {
  const _CreateUsers();

  @override
  String get name => '2026_01_01_000000_create_users';

  @override
  Future<void> up(SchemaBuilder schema) => schema.create('users', (table) {
    table.id();
    table.string('name');
    table.string('password');
    table.string('remember_token').nullable();
    table.timestamps();
  });

  @override
  Future<void> down(SchemaBuilder schema) => schema.dropIfExists('users');
}
