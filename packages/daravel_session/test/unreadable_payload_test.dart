import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_session/daravel_session.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// PHP keeps bytes: `substr($title, 0, 20)` can cut a character in half, and
/// Laravel stores the session with it. That is no text here, and the session
/// starts empty, as any that cannot be read; it was an error on every request
/// of that visitor.
void main() {
  const id = 'SessionWrittenByLaravelOfFortyCharacters';
  final payload = [
    ...utf8.encode('a:2:{s:6:"_token";s:1:"t";s:5:"title";s:3:"ca'),
    0xc3, // The first half of an é.
    ...utf8.encode('";}'),
  ];

  late Application app;
  late Directory base;

  setUp(() async {
    base = Directory.systemTemp.createTempSync('daravel_unreadable');
    addTearDown(() => base.deleteSync(recursive: true));
    app = Application.configure(basePath: base.path)
        .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withMigrations(const [CreateSessionsTable()])
        .create();
    await app.boot();
    addTearDown(app.shutdown);
  });

  Future<void> startsEmpty(SessionHandler handler) async {
    final session = Session(name: 's', handler: handler, id: id);
    await session.start();
    expect(session.has('title'), isFalse);
    session.put('name', 'Jo');
    await session.save();

    final next = Session(name: 's', handler: handler, id: session.id);
    await next.start();
    expect(next.get<String>('name'), 'Jo');
  }

  test('in the table', () async {
    await app.run(() async {
      await App.make<Migrator>().run();
      await DB.table('sessions').insert({
        'id': id,
        'payload': base64.encode(payload),
        'last_activity': Clock.now().millisecondsSinceEpoch ~/ 1000,
      });
      await startsEmpty(
        DatabaseSessionHandler(lifetime: const Duration(hours: 1)),
      );
    });
  });

  test('that is no base64, in the table', () async {
    await app.run(() async {
      await App.make<Migrator>().run();
      await DB.table('sessions').insert({
        'id': id,
        'payload': 'a:0:{}',
        'last_activity': Clock.now().millisecondsSinceEpoch ~/ 1000,
      });
      await startsEmpty(
        DatabaseSessionHandler(lifetime: const Duration(hours: 1)),
      );
    });
  });

  // JSON says no length, and this PHP says three bytes, as many as U+FFFD has.
  for (final (name, before, bytes, after) in const [
    ('JSON', '{"_token":"t","title":"ca', [0xc3], '"}'),
    (
      'PHP, an emoji without its last byte',
      'a:2:{s:6:"_token";s:1:"t";s:5:"title";s:3:"',
      [0xf0, 0x9f, 0x98],
      '";}',
    ),
  ]) {
    test(
      'that would pass with another character in its place: $name',
      () async {
        File(p.join(base.path, id)).writeAsBytesSync([
          ...utf8.encode(before),
          ...bytes,
          ...utf8.encode(after),
        ]);
        await startsEmpty(
          FileSessionHandler(base.path, lifetime: const Duration(hours: 1)),
        );
      },
    );
  }

  test('in a file', () async {
    File(p.join(base.path, id)).writeAsBytesSync(payload);
    await startsEmpty(
      FileSessionHandler(base.path, lifetime: const Duration(hours: 1)),
    );
  });
}
