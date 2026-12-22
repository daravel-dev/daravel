import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// The regular expression engine keeps a stack that grows with the text a
/// repeated class matches, and throws a [StackOverflowError] when that is
/// full: from about 4.2 million characters, and from fewer when the
/// pattern captures inside a repeat. A value it cannot check fails the
/// rule: a 422, not a 500.
void main() {
  const long = 8000000;
  final letters = 'a' * long;

  Future<Map<String, List<String>>> errors(
    Object rules,
    String value, {
    Map<String, Object?> others = const {},
  }) => Validator({'v': value, ...others}, {'v': rules}).run();

  test('the engine still gives up on such a value', () {
    // When this fails, the engine has changed: see whether the rest of
    // this file still shows anything.
    expect(
      () => RegExp(r'^[a-z]+$').hasMatch(letters),
      throwsA(isA<StackOverflowError>()),
    );
  });

  for (final (rule, value) in [
    ('alpha', letters),
    ('alpha_num', letters),
    ('alpha_dash', letters),
    (r'regex:/^[a-z]+$/', letters),
    ('date', '2026-01-01T00:00:00.${'0' * long}'),
    ('after:2025-01-01', '2026-01-01T00:00:00.${'0' * long}'),
    ('active_url', 'http://$letters'),
    ('active_url', '$letters://example.com'),
  ]) {
    final name = rule.split(':').first;
    test('$rule fails for "${value.substring(0, 12)}..."', () async {
      expect((await errors(rule, value))['v'], hasLength(1), reason: name);
    });
  }

  test('not_regex fails too: nobody knows that the value has no '
      'match', () async {
    expect((await errors(r'not_regex:/^[a-z]+$/', letters))['v'], hasLength(1));
    expect(
      (await errors([Rules.notRegex(RegExp(r'^[a-z]+$'))], letters))['v'],
      hasLength(1),
    );
  });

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
