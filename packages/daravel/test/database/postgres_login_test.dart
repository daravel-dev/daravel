import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/database/postgres/pg_auth.dart';
import 'package:daravel/src/database/postgres/pg_login.dart';
import 'package:postgres/postgres.dart' as pg;
import 'package:test/test.dart';

import '../support/own_time.dart';

import 'support/fake_postgres.dart';

/// The login of Daravel's own PostgreSQL connection: what it answers, and
/// what it refuses.
void main() {
  PgLogin login({
    String? password = 'pencil',
    bool isPrivate = false,
    Set<String>? accepted,
    String? nonce = 'rOprNGfwEbeRWgbNEkqO',
  }) => PgLogin(
    username: 'user',
    password: password,
    policy: PgAuthPolicy(accepted, isPrivate: isPrivate),
    nonce: nonce,
  );

  FutureOr<Uint8List>? asked(
    PgLogin login,
    int kind, [
    Object body = const <int>[],
  ]) {
    final message = Reply.authentication(
      kind,
      body is String ? utf8.encode(body) : body as List<int>,
    );
    return login.answer(message, 5, message.length);
  }

  Uint8List? ask(PgLogin login, int kind, [Object body = const <int>[]]) =>
      asked(login, kind, body) as Uint8List?;

  Matcher refuses(String why) => throwsA(
    isA<pg.PgException>()
        .having((e) => e.message, 'message', contains(why))
        .having((e) => e.severity, 'severity', pg.Severity.fatal),
  );

  const offer = 'SCRAM-SHA-256-PLUS\x00SCRAM-SHA-256\x00\x00';
  const challenge =
      r'r=rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0,'
      's=W22ZaJ0SNY7soEsUEjb6gQ==,i=4096';

  test('SCRAM-SHA-256 is that of RFC 7677', () {
    final it = login();
    expect(
      utf8.decode(ask(it, 10, offer)!),
      'SCRAM-SHA-256\x00\x00\x00\x00\x20n,,n=user,r=rOprNGfwEbeRWgbNEkqO',
    );
    expect(
      utf8.decode(ask(it, 11, challenge)!),
      r'c=biws,r=rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0,'
      'p=dHzbZapWIk4jUhN+Ute9ytag9zjfMHgsqmmiz7AndVQ=',
    );
    expect(it.isDone, isFalse);
    expect(ask(it, 12, 'v=6rriTRBi23WpRR/wtup+mMhUZUn/dB5nLTJRsjl95G4='), null);
    expect(ask(it, 0), null);
    expect(it.isDone, isTrue);
  });

  group('SCRAM works out only once what a password and a salt give', () {
    FutureOr<Uint8List>? challenged({
      String password = 'pencil',
      String salt = 'AAAAAAAAAAAAAAAAAAAAAA==',
      int rounds = 300000,
    }) {
      final it = login(password: password);
      ask(it, 10, offer);
      return asked(it, 11, 'r=rOprNGfwEbeRWgbNEkqOx,s=$salt,i=$rounds');
    }

    test('for the logins after it', () async {
      final first = challenged();
      expect(first, isA<Future<Uint8List>>());
      final answer = await first;
      expect(challenged(), answer);
      // Anything else is work of its own, and another answer.
      for (final other in [
        challenged(password: 'pencils'),
        challenged(salt: 'AAAAAAAAAAAAAAAAAAAAAQ=='),
        challenged(rounds: 300001),
      ]) {
        expect(other, isA<Future<Uint8List>>());
        expect(await other, isNot(answer));
      }
    });

    test('for the logins beside it', () async {
      final answers = <Uint8List>[];
      final all = [
        for (var i = 0; i < 4; i++)
          (challenged(salt: 'AAAAAAAAAAAAAAAAAAAAAg==')! as Future<Uint8List>)
              .then(answers.add),
      ];
      await Future.any(all);
      // Four isolates would answer in four turns of the event loop.
      for (var i = 0; i < 20; i++) {
        await Future<void>.value();
      }
      expect(answers, hasLength(4));
      expect(answers.toSet().map(utf8.decode).toSet(), hasLength(1));
    });

    test('and keeps no more than a few', () async {
      const salt = 'AAAAAAAAAAAAAAAAAAAAAw==';
      await challenged(salt: salt);
      expect(challenged(salt: salt), isA<Uint8List>());
      // A server may name another salt each time.
      for (var i = 0; i < 40; i++) {
        await challenged(salt: base64.encode([i, 1, 2, 3]), rounds: 1);
      }
      expect(challenged(salt: salt), isA<Future<Uint8List>>());
    });
  });

  group('SCRAM refuses a server that', () {
    test('does not know the password', () {
      for (final last in [
        'v=6rriTRBi23WpRR/wtup+mMhUZUn/dB5nLTJRsjl95G5=',
        'v=6rriTRBi23WpRR/wtup+mMhUZUn/dB5nLTJRsjl9',
        'v=',
        '',
      ]) {
        final it = login();
        ask(it, 10, offer);
        ask(it, 11, challenge);
        expect(() => ask(it, 12, last), refuses(''), reason: last);
      }
    });

    test('lets the client in without showing that it does', () {
      final early = login();
      ask(early, 10, offer);
      expect(() => ask(early, 0), refuses('without proving'));
      final late = login();
      ask(late, 10, offer);
      ask(late, 11, challenge);
      expect(() => ask(late, 0), refuses('without proving'));
      expect(late.isDone, isFalse);
    });

    test('answers with another nonce, or only the one it was given', () {
      for (final nonce in ['other', 'rOprNGfwEbeRWgbNEkqO']) {
        final it = login();
        ask(it, 10, offer);
        expect(
          () => ask(it, 11, 'r=$nonce,s=W22ZaJ0SNY7soEsUEjb6gQ==,i=4096'),
          refuses('nonce'),
        );
      }
    });

    test('asks for an extension this client does not know', () {
      final it = login();
      ask(it, 10, offer);
      expect(() => ask(it, 11, 'm=x,$challenge'), refuses('extension'));
    });

    test('asks for no rounds, or for more than anybody needs', () {
      for (final rounds in ['0', '-1', 'x', '', '2147483647']) {
        final it = login();
        ask(it, 10, offer);
        expect(
          () => ask(
            it,
            11,
            'r=rOprNGfwEbeRWgbNEkqOx,s=W22ZaJ0SNY7soEsUEjb6gQ==,i=$rounds',
          ),
          refuses('iteration'),
          reason: rounds,
        );
      }
    });

    test('asks for many rounds holds nothing up', () async {
      late PgLogin it;
      late FutureOr<Uint8List>? answer;
      final clock = Stopwatch()..start();
      var tries = 0;
      do {
        it = login();
        ask(it, 10, offer);
        clock.reset();
        // What this isolate does itself: the rounds are two seconds of work.
        final time = OwnTime();
        answer = asked(
          it,
          11,
          // The client keeps what it worked out for a salt.
          'r=rOprNGfwEbeRWgbNEkqOx,s=${base64.encode([7, tries])},i=300000',
        );
        expect(time.elapsedMicroseconds, lessThan(100000));
        expect(answer, isA<Future<Uint8List>>());
        // Nor does it wait here for somebody else to do it, which takes no
        // processor time. A machine that halts holds up one, not all of ten.
      } while (clock.elapsedMilliseconds >= 100 && ++tries < 10);
      expect(tries, lessThan(10), reason: 'each was held up for 100 ms');
      // Nor may it go on while that is worked out.
      expect(() => ask(it, 12, 'v='), refuses('out of turn'));
      expect(() => ask(it, 0), refuses('without proving'));
      expect(
        utf8.decode(await answer!),
        startsWith('c=biws,r=rOprNGfwEbeRWgbNEkqOx,p='),
      );
    });

    test('goes out of turn', () {
      expect(() => ask(login(), 11, challenge), refuses('not begun'));
      expect(() => ask(login(), 12, 'v='), refuses('not begun'));
      final it = login();
      ask(it, 10, offer);
      expect(() => ask(it, 12, 'v='), refuses('out of turn'));
      ask(it, 11, challenge);
      expect(() => ask(it, 11, challenge), refuses('second'));
      // SCRAM first, then the password itself.
      expect(() => ask(it, 3), refuses('second login'));
      expect(() => ask(it, 5, [1, 2, 3, 4]), refuses('second login'));
    });

    test('offers nothing it knows', () {
      expect(
        () => ask(login(), 10, 'SCRAM-SHA-1\x00\x00'),
        refuses('SCRAM-SHA-1'),
      );
    });
  });

  test('md5 is the digest of PostgreSQL', () {
    final it = PgLogin(
      username: 'u',
      password: 'secret',
      policy: const PgAuthPolicy(null, isPrivate: false),
    );
    expect(
      utf8.decode(ask(it, 5, [1, 2, 3, 4])!),
      'md5dffd2564502f75393b3854e1532b9fa6\x00',
    );
    expect(() => ask(login(), 5, [1, 2, 3]), refuses('broken'));
  });

  test('A password goes out in clear text only where that is allowed', () {
    expect(
      () => ask(login(), 3),
      refuses(
        'DB_SSLMODE=require or verify-full), or allow it with '
        'DB_REQUIRE_AUTH=password',
      ),
    );
    expect(ask(login(isPrivate: true), 3), utf8.encode('pencil\x00'));
    expect(ask(login(accepted: {'password'}), 3), utf8.encode('pencil\x00'));
    expect(
      () => ask(login(password: 'a\x00b', isPrivate: true), 3),
      refuses('NUL'),
    );
  });

  test('A connection that others cannot read has TLS or stays on this '
      'machine', () {
    bool isPrivate(
      String host, {
      pg.SslMode sslMode = pg.SslMode.disable,
      bool isUnixSocket = false,
    }) => PgAuthPolicy.of(
      pg.Endpoint(host: host, database: 'd', isUnixSocket: isUnixSocket),
      sslMode,
    ).isPrivate;
    for (final host in [
      'localhost',
      'LocalHost',
      '127.0.0.1',
      '127.9.9.9',
      '::1',
    ]) {
      expect(isPrivate(host), isTrue, reason: host);
    }
    for (final host in [
      '10.0.0.1',
      '0.0.0.0',
      'db',
      'localhost.example.com',
      '127.0.0.1.example.com',
      '',
    ]) {
      expect(isPrivate(host), isFalse, reason: host);
      expect(isPrivate(host, sslMode: pg.SslMode.require), isTrue);
    }
    expect(
      isPrivate('/run/postgresql/.s.PGSQL.5432', isUnixSocket: true),
      isTrue,
    );
  });

  test('DB_REQUIRE_AUTH takes what it names and nothing else', () {
    const asks = {'scram-sha-256': 10, 'md5': 5, 'password': 3, 'none': 0};
    for (final allowed in asks.keys) {
      for (final MapEntry(key: method, value: kind) in asks.entries) {
        // Over TLS as well.
        final it = login(accepted: {allowed}, isPrivate: true);
        Uint8List? answer() => ask(
          it,
          kind,
          kind == 10
              ? offer
              : [
                  if (kind == 5) ...[1, 2, 3, 4],
                ],
        );
        if (method == allowed) {
          answer();
          expect(it.isDone, kind == 0);
        } else {
          expect(answer, refuses('allows only $allowed'), reason: method);
          expect(it.isDone, isFalse);
        }
      }
    }
    final several = {'scram-sha-256', 'md5'};
    ask(login(accepted: several), 5, [1, 2, 3, 4]);
    ask(login(accepted: several), 10, offer);
    // After a login that was asked for, `none` is not needed.
    final it = login(accepted: {'md5'});
    ask(it, 5, [1, 2, 3, 4]);
    ask(it, 0);
    expect(it.isDone, isTrue);
  });

  test('DB_REQUIRE_AUTH is read strictly', () {
    expect(PostgresDriver.requireAuthOption(null), isNull);
    expect(PostgresDriver.requireAuthOption(' '), isNull);
    expect(PostgresDriver.requireAuthOption(' SCRAM-SHA-256,md5 '), {
      'scram-sha-256',
      'md5',
    });
    for (final wrong in [
      ',',
      ' , ',
      'scram',
      '!password',
      'md5 password',
      'gss',
    ]) {
      expect(
        () => PostgresDriver.requireAuthOption(wrong),
        throwsA(isA<ConfigException>()),
        reason: wrong,
      );
    }
    expect(
      () => PostgresDriver(
        host: 'h',
        database: 'd',
        client: PostgresClient.package,
        requireAuth: {'scram-sha-256'},
      ),
      throwsA(
        isA<ConfigException>().having(
          (e) => '$e',
          'message',
          contains('DB_PGSQL_CLIENT=package'),
        ),
      ),
    );
  });

  // Whatever opens a connection has the same rules: the pool, LISTEN and the
  // migration lock, the last two through package:postgres.
  group('A server that asks for the password', () {
    final ways = <String, Future<void> Function(PostgresDriver)>{
      'the pool': (driver) async {
        await driver.connect();
        await driver.select('select 1');
      },
      'LISTEN': (driver) => driver.listen('news').drain<void>(),
      'the migration lock': (driver) =>
          driver.advisoryLock('m', wait: const Duration(seconds: 1)),
    };

    Future<(PostgresDriver, List<int>)> against(
      List<int> request, {
      String host = '127.0.0.1',
      Set<String>? accepted,
    }) async {
      final sent = <int>[];
      final server = await FakePostgres.start(
        onBatch: (session, last) {
          if (last == '') {
            session.send(request);
            return;
          }
          sent.addAll(session.messages.last.$2);
          session.send(Reply.error('28P01', 'wrong', severity: 'FATAL'));
        },
      );
      addTearDown(server.stop);
      final driver = PostgresDriver(
        host: host,
        port: server.port,
        database: 'd',
        username: 'u',
        password: 'pencil',
        client: PostgresClient.daravel,
        requireAuth: accepted,
        connectTimeout: const Duration(seconds: 3),
      );
      addTearDown(driver.close);
      return (driver, sent);
    }

    Matcher says(String why) => throwsA(
      isA<pg.PgException>().having((e) => e.message, 'message', contains(why)),
    );

    for (final MapEntry(key: way, value: open) in ways.entries) {
      test('in clear text does not get it over a network, for $way', () async {
        // Not a loopback address, and yet this machine.
        final (driver, sent) = await against(
          Reply.authentication(3),
          host: '0.0.0.0',
        );
        await expectLater(open(driver), says('DB_REQUIRE_AUTH=password'));
        expect(sent, isEmpty);
      }, testOn: '!windows');

      test('in clear text gets it where that is allowed, for $way', () async {
        for (final (host, accepted) in [
          ('127.0.0.1', null),
          ('0.0.0.0', {'password'}),
        ]) {
          final (driver, sent) = await against(
            Reply.authentication(3),
            host: host,
            accepted: accepted,
          );
          await expectLater(open(driver), throwsA(isA<pg.ServerException>()));
          expect(sent, utf8.encode('pencil\x00'));
        }
      }, testOn: '!windows');

      test(
        'with md5 does not get it when SCRAM is demanded, for $way',
        () async {
          final (driver, sent) = await against(
            Reply.authentication(5, [1, 2, 3, 4]),
            accepted: {'scram-sha-256'},
          );
          await expectLater(open(driver), says('allows only scram-sha-256'));
          expect(sent, isEmpty);
        },
      );

      test('for nothing is not taken for one that does, for $way', () async {
        final (driver, _) = await against(
          Reply.trusted,
          accepted: {'scram-sha-256'},
        );
        await expectLater(open(driver), says('asked for no login'));
      });
    }
  });

  test('Without a password it says so; other kinds are refused', () {
    for (final kind in [3, 5, 10]) {
      expect(
        () => ask(
          login(password: null, isPrivate: true),
          kind,
          kind == 10 ? offer : [1, 2, 3, 4].sublist(kind == 5 ? 0 : 4),
        ),
        refuses('no password was provided'),
      );
    }
    for (final kind in [1, 2, 6, 7, 8, 9, 13, -1]) {
      expect(() => ask(login(), kind), refuses('Unsupported'));
    }
    expect(() => login().answer(Uint8List(3), 0, 3), refuses('broken'));
  });
}
