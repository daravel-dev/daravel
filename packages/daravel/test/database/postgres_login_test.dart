import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:daravel/src/database/postgres/pg_login.dart';
import 'package:postgres/postgres.dart' as pg;
import 'package:test/test.dart';

import 'support/fake_postgres.dart';

/// The login of Daravel's own PostgreSQL connection: what it answers, and
/// what it refuses.
void main() {
  PgLogin login({
    String? password = 'pencil',
    bool clearText = false,
    String? nonce = 'rOprNGfwEbeRWgbNEkqO',
  }) => PgLogin(
    username: 'user',
    password: password,
    clearText: clearText,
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
      final it = login();
      ask(it, 10, offer);
      final watch = Stopwatch()..start();
      final answer = asked(
        it,
        11,
        'r=rOprNGfwEbeRWgbNEkqOx,s=W22ZaJ0SNY7soEsUEjb6gQ==,i=300000',
      );
      expect(watch.elapsedMilliseconds, lessThan(100));
      expect(answer, isA<Future<Uint8List>>());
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
    final it = PgLogin(username: 'u', password: 'secret', clearText: false);
    expect(
      utf8.decode(ask(it, 5, [1, 2, 3, 4])!),
      'md5dffd2564502f75393b3854e1532b9fa6\x00',
    );
    expect(() => ask(login(), 5, [1, 2, 3]), refuses('broken'));
  });

  test('A password goes out in clear text only where that is allowed', () {
    expect(() => ask(login(), 3), refuses('Refused to send clear text'));
    expect(ask(login(clearText: true), 3), utf8.encode('pencil\x00'));
    expect(
      () => ask(login(password: 'a\x00b', clearText: true), 3),
      refuses('NUL'),
    );
  });

  test('Without a password it says so; other kinds are refused', () {
    for (final kind in [3, 5, 10]) {
      expect(
        () => ask(
          login(password: null, clearText: true),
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
