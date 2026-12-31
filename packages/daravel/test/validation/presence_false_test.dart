import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// `exists` and `unique` ask the database for `false` as for any other
/// value, as the text `0` (Laravel's
/// `DatabasePresenceVerifier::prepareValue`), and `NULL` in place of the
/// column is the name of the field (`getQueryColumn`).
void main() {
  late Directory base;
  late Application app;

  setUpAll(() async {
    base = Directory.systemTemp.createTempSync('daravel_presence_false');
    app = Application.configure(basePath: base.path)
        .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.critical)
        .create();
    await app.boot();
    await app.run(() async {
      await Schema.create('flags', (table) {
        table
          ..id()
          ..boolean('enabled')
          ..string('word');
      });
      await DB.table('flags').insert([
        {'enabled': false, 'word': 'zero'},
        {'enabled': false, 'word': 'one'},
      ]);
    });
  });

  tearDownAll(() async {
    await app.shutdown();
    base.deleteSync(recursive: true);
  });

  Future<List<String>> failed(String field, Object? value, String rule) =>
      app.run(() async {
        final validator = Validator(
          {field: value},
          {field: rule},
          container: Container.current,
        );
        await validator.run();
        return validator.failed()[field] ?? const [];
      });

  test(
    'false is found where a row holds it, and true where none does',
    () async {
      const exists = 'boolean:strict|exists:flags,enabled';
      const unique = 'boolean:strict|unique:flags,enabled';
      expect(await failed('enabled', false, exists), isEmpty);
      expect(await failed('enabled', false, unique), ['unique']);
      expect(await failed('enabled', true, exists), ['exists']);
      expect(await failed('enabled', true, unique), isEmpty);
    },
  );

  test('in a list too', () async {
    expect(await failed('all', [false], 'exists:flags,enabled'), isEmpty);
    expect(await failed('all', [false, true], 'exists:flags,enabled'), [
      'exists',
    ]);
    expect(await failed('all', [false], 'unique:flags,enabled'), ['unique']);
    expect(await failed('all', [null], 'exists:flags,enabled'), ['exists']);
  });

  test('in a list false is 0 and nothing else, in any order', () async {
    for (final (list, held) in const [
      ([false, 0], true),
      ([0, false], true),
      ([false, '0'], true),
      ([false, null], false),
      ([null, false], false),
      ([false, ''], false),
      (['', false], false),
    ]) {
      expect(
        await failed('all', list, 'exists:flags,enabled'),
        held ? isEmpty : ['exists'],
        reason: '$list',
      );
    }
  });

  test('false is no key and no word', () async {
    expect(await failed('id', false, 'exists:flags,id'), ['exists']);
    expect(await failed('id', false, 'unique:flags,id'), isEmpty);
    expect(await failed('word', false, 'exists:flags,word'), ['exists']);
  });

  test('NULL as the column of exists is the name of the field', () async {
    expect(await failed('word', 'zero', 'exists:flags,NULL'), isEmpty);
    expect(await failed('word', 'zero', 'exists:flags,NULL,id,1'), isEmpty);
    expect(await failed('word', 'zero', 'exists:flags,NULL,id,2'), ['exists']);
    expect(await failed('word', 'two', 'exists:flags,NULL'), ['exists']);
  });
}
