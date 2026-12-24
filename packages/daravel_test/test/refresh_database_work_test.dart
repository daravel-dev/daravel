import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

final class _CreateNotes extends Migration {
  const _CreateNotes();
  @override
  String get name => '2026_01_01_000000_create_notes';
  @override
  Future<void> up(SchemaBuilder schema) => schema.create('notes', (t) {
    t.id();
    t.string('title');
  });
  @override
  Future<void> down(SchemaBuilder schema) => schema.dropIfExists('notes');
}

/// Reads and writes, as most jobs do.
final class _CountNotes extends Job {
  const _CountNotes();
  @override
  String get jobName => 'count_notes';
  @override
  Map<String, Object?> toJson() => const {};
  @override
  Future<void> handle(JobContext context) => _note('job');
}

final class _NoteSaved {
  const _NoteSaved();
}

Future<void> _note(String who) async {
  final count = await DB.table('notes').count();
  await DB.table('notes').insert({'title': '$who saw $count'});
}

Application _create() =>
    Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'QUEUE_CONNECTION': 'sync',
        })
        .withLogLevel(LogLevel.warning)
        .withMigrations(const [_CreateNotes()])
        .withJobs([JobDefinition('count_notes', (_) => const _CountNotes())])
        .withEvents(
          (events) => events.listen<_NoteSaved>((_) => _note('listener')),
        )
        .create();

/// Work that runs at once in a test queries on the one connection that the
/// transaction of `refreshDatabase` holds: it must not wait for that one.
void main() {
  final db = refreshDatabase(_create);

  Future<List<Object?>> titles() async => [
    for (final row in await DB.table('notes').orderBy('id').get()) row['title'],
  ];

  const timeout = Timeout(Duration(seconds: 20));

  final works = <String, Future<void> Function()>{
    'a sync job': () => Queue.dispatch(const _CountNotes()),
    'an after-commit listener': () =>
        Event.dispatchAfterCommit(const _NoteSaved()),
    'an after-commit callback': () async =>
        DB.afterCommit(() => _note('callback')),
  };
  final who = {
    'a sync job': 'job',
    'an after-commit listener': 'listener',
    'an after-commit callback': 'callback',
  };
  for (final MapEntry(key: name, value: work) in works.entries) {
    db.test('$name that queries runs in a test', () async {
      await DB.table('notes').insert({'title': 'first'});
      await work();
      await pumpEventQueue();
      expect(await titles(), ['first', '${who[name]} saw 1']);
    }, timeout: timeout);

    for (final depth in [1, 2]) {
      db.test(
        '$name that queries runs once $depth transaction(s) of the test have '
        'committed',
        () async {
          Future<void> inside(int left) => DB.transaction(() async {
            if (left > 1) {
              await inside(left - 1);
            } else {
              await DB.table('notes').insert({'title': 'first'});
              await work();
            }
            expect(await titles(), ['first'], reason: 'not before the commit');
          });
          await inside(depth);
          await pumpEventQueue();
          expect(await titles(), ['first', '${who[name]} saw 1']);
        },
        timeout: timeout,
      );
    }
  }

  db.test('what they wrote is gone in the next test', () async {
    await assertDatabaseEmpty('notes');
  }, timeout: timeout);
}
