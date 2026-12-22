import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// The regular expression engine keeps a stack that grows with the text a
/// repeated class matches, and throws a [StackOverflowError] when that is
/// full: from about 4.2 million characters, and from fewer when the
/// pattern captures inside a repeat. The process never gets the 64 MiB of
/// that stack back, so the rules of the framework stay out of it, and
/// `regex` fails: a 422, not a 500. Each test here that reaches the limit
/// costs those 64 MiB, so there are three.
void main() {
  const long = 8000000;
  final letters = 'a' * long;

  Future<Map<String, List<String>>> errors(
    Object rules,
    String value, {
    Map<String, Object?> others = const {},
  }) => Validator({'v': value, ...others}, {'v': rules}).run();

  for (final rule in ['alpha', 'alpha_num', 'alpha_dash']) {
    test('$rule checks a value of any length', () async {
      expect(await errors(rule, letters), isEmpty);
      expect(await errors(rule, '$letters!'), contains('v'));
      // A letter of two code units at each place of the first slices.
      final wide = '\u{1D49C}' * 100000;
      expect(await errors(rule, wide), isEmpty);
      expect(await errors(rule, 'a$wide'), isEmpty);
      expect(await errors(rule, '${wide}a\uD835'), contains('v'));
      expect(await errors(rule, '${'a' * 65535}\uD835a'), contains('v'));
    });
  }

  test('alpha, alpha_num and alpha_dash accept what their patterns '
      'match', () async {
    const rules = {
      'alpha': AlphaRule(),
      'alpha_num': AlphaNumRule(),
      'alpha_dash': AlphaDashRule(),
    };
    for (final value in [
      ...['a', 'hello', 'h1', '1', 'a_b', 'a-b', 'a b', 'a\n', '!'],
      ...['m\u00FCller', 'e\u0301', '\u0301', '\u0661', '\u4E2D', '\u{1F600}'],
      // A letter outside the BMP, and the halves of one alone.
      ...['\u{1D49C}', 'a\u{1D49C}b', '\uD835', '\uDC9C', 'a\uD835', '\uDC9Ca'],
    ]) {
      expect(
        [
          for (final name in rules.keys)
            (await errors('present|$name', value)).isEmpty,
        ],
        [for (final rule in rules.values) rule.pattern.hasMatch(value)],
        reason: '${value.codeUnits}',
      );
    }
  });

  for (final (rule, value) in [
    ('date', '2026-01-01T00:00:00.${'0' * long}'),
    ('after:2025-01-01', '2026-01-01T00:00:00.${'0' * long}'),
    ('active_url', 'http://$letters'),
    ('active_url', '$letters://'),
  ]) {
    test('$rule fails for "${value.substring(0, 12)}..."', () async {
      expect((await errors(rule, value))['v'], hasLength(1));
    });
  }

  for (final rule in [
    r'regex:/^[a-z]+$/',
    // Nobody knows that the value has no match.
    r'not_regex:/^[a-z]+$/',
  ]) {
    test('$rule fails for a value the engine gives up on, with a '
        'warning', () async {
      final log = MemoryHandler();
      final container = Container()..instance<Logger>(Logger(handlers: [log]));
      final validator = Validator(
        {
          'items': [letters],
        },
        {'items.*': rule},
        container: container,
      );
      expect((await validator.run())['items.0'], hasLength(1));
      expect(
        log.matching(LogLevel.warning).single.message,
        allOf(contains('"items.*"'), contains('$long characters')),
      );
    });
  }

  test('a date compared with a field of such a length fails', () async {
    final failed = await errors(
      'after:other',
      '2026-01-01',
      others: {'other': '2025-01-01T00:00:00.${'0' * long}'},
    );
    expect(failed['v'], hasLength(1));
  });

  test('a value the engine can check is checked, also a long one', () async {
    final million = 'a' * 1000000;
    expect(await errors(r'alpha|regex:/^[a-z]+$/', million), isEmpty);
    expect(await errors(r'not_regex:/^[a-z]+$/', '${million}1'), isEmpty);
    expect(await errors(r'not_regex:/^[a-z]+$/', million), contains('v'));
    expect(await errors('date', '2026-01-01T00:00:00.123Z'), isEmpty);
  });

  test('a request within the default body limit gets a 422', () async {
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.emergency)
        .withRouting(
          apiPrefix: '',
          api: (router) => router.post('/words', (request) async {
            // Three captures for each character: the stack is full before
            // 1 MiB.
            await request.validate({
              'v': [Rules.regex(RegExp(r'^(?:([a-z])(-)?(_)?)+$'))],
            });
            return 'ok';
          }),
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    Future<Response> send(int length) => app.handle(
      Request.fake(
        method: 'POST',
        path: '/words',
        body: jsonEncode({'v': 'a' * length}),
        headers: {
          'content-type': 'application/json',
          'accept': 'application/json',
        },
      ),
    );
    expect((await send(1000)).status, 200);
    expect((await send(1040000)).status, 422);
  });
}
