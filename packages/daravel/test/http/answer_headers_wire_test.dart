import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/engine.dart';

/// What goes over the wire for the headers of an answer: the ones the
/// framework adds without checking them again, the ones it writes as whole
/// lines, and everything an application puts beside them, in their place, or
/// takes away.
void main() {
  late ServerEngine engine;
  late Map<String, Response Function(Request request)> answers;

  setUp(() async {
    answers = {};
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withRouting(
          apiPrefix: '',
          api: (router) => router.get(
            '/{name}',
            (Request request) => answers[request.path.substring(1)]!(request),
          ),
        )
        .withMiddleware(
          (middleware) => middleware.use(const [
            RequestIdMiddleware(),
            SecurityHeadersMiddleware(),
          ]),
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    engine = ServerEngine(
      app,
      const ServeOptions(host: '127.0.0.1', port: 0, handleSignals: false),
      kernel: app.kernel,
      logger: Logger(handlers: []),
    );
    await engine.start();
    addTearDown(engine.stop);
  });

  /// The answers to [requests], all on one connection.
  Future<List<_Wire>> ask(
    List<({String name, bool authorized})> requests,
  ) async {
    final socket = await Socket.connect('127.0.0.1', engine.port!);
    addTearDown(socket.destroy);
    for (final (index, request) in requests.indexed) {
      socket.write(
        'GET /${request.name} HTTP/1.1\r\nhost: x\r\n'
        '${request.authorized ? 'authorization: Bearer t\r\n' : ''}'
        '${index == requests.length - 1 ? 'connection: close\r\n' : ''}\r\n',
      );
    }
    final all = BytesBuilder(copy: false);
    await socket.forEach(all.add).timeout(const Duration(seconds: 30));
    return _Wire.all(all.takeBytes());
  }

  test(
    'generated answers: every header once, in order, as it was set',
    () async {
      const seed = 133;
      for (var round = 0; round < 25; round++) {
        final cases = [
          for (var i = 0; i < 40; i++) _Case(Random(seed + round * 40 + i)),
        ];
        answers = {
          for (final (index, it) in cases.indexed)
            'c$index': (_) => it.answer(),
        };
        final got = await ask([
          for (final (index, it) in cases.indexed)
            (name: 'c$index', authorized: it.authorized),
        ]);
        expect(got, hasLength(cases.length), reason: 'round $round');
        for (final (index, it) in cases.indexed) {
          final reason = 'round $round, case $index: ${it.steps}';
          final wire = got[index];
          expect(wire.status, it.status, reason: reason);
          final wanted = it.lines();
          final lines = [
            for (final line in wire.lines)
              if (!line.startsWith('content-length: ') &&
                  !line.startsWith('date: ') &&
                  line != 'connection: close' &&
                  line != 'connection: keep-alive')
                line.startsWith('x-request-id: ')
                    ? 'x-request-id: ${_idOf(line)}'
                    : line,
          ];
          if (onNativeCore) {
            expect(lines, wanted, reason: reason);
          } else {
            // The other engines keep names in an order of their own, and may
            // put the values of one name on one line; those keep theirs.
            expect(_byName(lines), _byName(wanted), reason: reason);
          }
        }
      }
    },
  );

  group('refused, and nothing of it sent', () {
    final bad = {
      'a line of its own': 'a\r\nx-smuggled: 1',
      'LF': 'a\nx-smuggled: 1',
      'CR': 'a\rx-smuggled: 1',
      'NUL': 'a\x00x-smuggled',
      'a control character': 'a\x01x-smuggled',
      'DEL': 'a\x7fx-smuggled',
      'beyond Latin-1': 'aĀx-smuggled',
    };
    final ways = <String, Response Function(String name, String value)>{
      'in the constructor': (name, value) =>
          Response.json(const {}, headers: {name: value}),
      'withHeader': (name, value) =>
          Response.json(const {}).withHeader(name, value),
      'set on it': (name, value) =>
          Response.json(const {})..headers.set(name, value),
      'added to it': (name, value) =>
          Response.json(const {})..headers.add(name, value),
      'put in a list handed out': (name, value) {
        final response = Response.json(const {})..headers.set(name, 'fine');
        response.headers.entries.last.value[0] = value;
        return response;
      },
    };
    for (final MapEntry(key: what, value: value) in bad.entries) {
      final sent = what == 'DEL' && !onNativeCore;
      test(what, skip: sent ? 'only the own core refuses it' : null, () async {
        final names = ['x-mine', 'x-content-type-options', 'referrer-policy'];
        answers = {
          'fine': (_) => Response.json(const {'fine': true}),
          for (final (w, way) in ways.values.indexed)
            for (final (n, name) in names.indexed)
              'w$w-$n': (_) => way(name, value),
        };
        for (final name in answers.keys.skip(1)) {
          // Alone on its connection, which may close after an answer that
          // could not be written.
          final got = await ask([(name: name, authorized: false)]);
          final reason = '${ways.keys.elementAt(int.parse(name[1]))}, $name';
          // `Headers` refuses it before there is an answer. What only the
          // engine sees may end the connection without one.
          if (!name.startsWith('w4') && RegExp('[\r\n\x00]').hasMatch(value)) {
            expect(got, hasLength(1), reason: reason);
          }
          for (final answer in got) {
            expect(answer.status, 500, reason: reason);
            expect(answer.text, isNot(contains('smuggled')), reason: reason);
          }
        }
        final after = await ask([(name: 'fine', authorized: false)]);
        expect(after.single.status, 200);
      });
    }
  });

  test('an answer that ends the connection says so once', () async {
    answers = {
      // The rest of a body that was too large is not waited for.
      'large': (_) => Response.json(
        const {},
        status: 413,
        headers: const {'connection': 'keep-alive', 'x-mine': '1'},
      ),
      'close': (_) => Response.json(
        const {},
        headers: const {'connection': 'close', 'x-mine': '1'},
      ),
    };
    for (final name in ['large', 'close']) {
      final got = await ask([
        (name: name, authorized: false),
        (name: 'close', authorized: false),
      ]);
      if (name == 'large' && !onNativeCore) continue;
      expect(got, hasLength(1), reason: name);
      expect(
        [
          for (final line in got.single.lines)
            if (line.startsWith('connection:')) line,
        ],
        ['connection: close'],
        reason: name,
      );
      expect(got.single.lines, contains('x-mine: 1'), reason: name);
    }
  });

  test('a value that reads like a constant and one that nearly does', () async {
    // Not the constants themselves: made as an application makes them.
    String made(String text) => String.fromCharCodes(text.codeUnits);
    answers = {
      'same': (_) =>
          Response.json(const {})
            ..headers.set(made('x-content-type-options'), made('nosniff')),
      'near': (_) => Response.json(const {})
        ..headers.set('x-content-type-options', made('nosniff '))
        ..headers.set('content-type', made('application/json; v=1')),
      'other': (_) => Response.json(const {})
        ..headers.set('x-mine', 'nosniff')
        ..headers.set('referrer-policy', 'nosniff'),
    };
    final got = await ask([
      for (final name in answers.keys) (name: name, authorized: false),
    ]);
    expect(got[0].lines, contains('x-content-type-options: nosniff'));
    expect(got[0].lines, contains('content-type: application/json'));
    expect(
      got[1].lines,
      contains(matches(RegExp(r'^x-content-type-options: nosniff ?$'))),
    );
    expect(got[1].lines, contains('content-type: application/json; v=1'));
    expect(got[2].lines, contains('x-mine: nosniff'));
    expect(got[2].lines, contains('referrer-policy: nosniff'));
  });
}

String _idOf(String line) =>
    RegExp(r'^x-request-id: [0-9a-f]{24}$').hasMatch(line) ? 'own' : line;

Map<String, String> _byName(List<String> lines) {
  final result = SplayTreeMap<String, String>();
  for (final line in lines) {
    final colon = line.indexOf(': ');
    final value = line.substring(colon + 2);
    result.update(
      line.substring(0, colon),
      (before) => '$before, $value',
      ifAbsent: () => value,
    );
  }
  return result;
}

/// One answer as it came.
final class _Wire {
  _Wire(this.status, this.lines, this.text);

  static List<_Wire> all(Uint8List bytes) {
    final text = latin1.decode(bytes);
    final result = <_Wire>[];
    for (var at = 0; at < text.length;) {
      final end = text.indexOf('\r\n\r\n', at);
      final head = text.substring(at, end).split('\r\n');
      final length = int.parse(
        head
            .firstWhere((line) => line.startsWith('content-length: '))
            .substring(16),
      );
      final next = end + 4 + length;
      result.add(
        _Wire(
          int.parse(head.first.split(' ')[1]),
          head.sublist(1),
          text.substring(at, next),
        ),
      );
      at = next;
    }
    return result;
  }

  final int status;
  final List<String> lines;
  final String text;
}

/// A generated answer, and what it has to be on the wire by a model that
/// knows nothing of [Headers].
final class _Case {
  _Case(Random random)
    : authorized = random.nextInt(4) == 0,
      status = const [200, 201, 404, 422][random.nextInt(4)] {
    T one<T>(List<T> of) => of[random.nextInt(of.length)];
    String value(String name) =>
        random.nextInt(3) == 0 ? one(_values) : one(_own[name] ?? _values);
    kind = one(const ['json', 'text', 'html', 'bytes']);
    for (var i = random.nextInt(3); i > 0; i--) {
      final name = one(_names);
      given[name] = value(name.toLowerCase());
    }
    for (var i = random.nextInt(6); i > 0; i--) {
      final name = one(_names);
      steps.add((
        // Two of a type are for each engine to make sense of.
        name.toLowerCase() == 'content-type'
            ? one(const ['set', 'remove', 'with'])
            : one(const ['set', 'add', 'remove', 'with', 'withList', 'cookie']),
        name,
        value(name.toLowerCase()),
      ));
    }
  }

  static const _names = [
    'content-type', 'Content-Type', 'x-content-type-options', //
    'X-Content-Type-Options', 'referrer-policy', 'Referrer-Policy',
    'x-frame-options', 'X-Frame-Options', 'cache-control', 'Cache-Control',
    'x-request-id', 'x-mine', 'X-Mine', 'vary', 'Set-Cookie', 'x-made-up',
  ];
  static const _own = {
    'content-type': ['application/json', 'text/html; charset=utf-8'],
    'x-content-type-options': ['nosniff'],
    'referrer-policy': ['strict-origin-when-cross-origin', 'no-referrer'],
    'x-frame-options': ['DENY', 'SAMEORIGIN'],
    'cache-control': ['no-store', 'no-cache, private'],
  };
  static const _values = [
    'a',
    'nosniff',
    'A b',
    'a, b',
    'a\tb',
    '"q";x=1',
    '1',
  ];

  final bool authorized;
  final int status;
  late final String kind;
  final Map<String, String> given = {};
  final List<(String, String, String)> steps = [];

  Response answer() {
    var response = switch (kind) {
      'json' => Response.json(const {'a': 1}, status: status, headers: given),
      'text' => Response.text('text', status: status, headers: given),
      'html' => Response.html('<p>', status: status, headers: given),
      _ => Response.bytes(
        const [1, 2],
        contentType: 'image/png',
        status: status,
        headers: given,
      ),
    };
    for (final (what, name, value) in steps) {
      switch (what) {
        case 'set':
          response.headers.set(name, value);
        case 'add':
          response.headers.add(name, value);
        case 'remove':
          response.headers.remove(name);
        case 'with':
          response = response.withHeader(name, value);
        case 'withList':
          response = response.withHeaderList(name, [value, 'second']);
        case 'cookie':
          response = response.withCookie('c${value.length}', 'v');
      }
    }
    return response;
  }

  List<String> lines() {
    final all = <String, List<String>>{};
    given.forEach((name, value) => all[name.toLowerCase()] = [value]);
    all['content-type'] = [
      switch (kind) {
        'json' => 'application/json',
        'text' => 'text/plain; charset=utf-8',
        'html' => 'text/html; charset=utf-8',
        _ => 'image/png',
      },
    ];
    for (final (what, name, value) in steps) {
      final key = name.toLowerCase();
      switch (what) {
        case 'set' || 'with':
          all[key] = [value];
        case 'add':
          (all[key] ??= []).add(value);
        case 'remove':
          all.remove(key);
        case 'withList':
          all.remove(key);
          all[key] = [value, 'second'];
        case 'cookie':
          (all['set-cookie'] ??= []).add(
            'c${value.length}=v; path=/; httponly; samesite=lax',
          );
      }
    }
    // The inner of the two middlewares first.
    all['x-content-type-options'] ??= ['nosniff'];
    all['referrer-policy'] ??= ['strict-origin-when-cross-origin'];
    if (all['content-type']?.first.contains('text/html') ?? false) {
      all['x-frame-options'] ??= ['DENY'];
    }
    if (authorized) all['cache-control'] ??= ['no-store'];
    // One of the application's is replaced, where it is.
    all['x-request-id'] = ['own'];
    return [
      for (final MapEntry(key: name, value: values) in all.entries)
        for (final value in values) '$name: $value',
    ];
  }
}
