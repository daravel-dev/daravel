import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

final class _Later extends Job {
  const _Later();

  @override
  String get jobName => 'later';

  @override
  Map<String, Object?> toJson() => const {};

  @override
  Future<void> handle(JobContext ctx) async {}
}

/// `jobs.available_at` counts whole seconds. A delay with part of a second was
/// cut to whole ones, and so was the time it began: 1.9 s asked for could be
/// 0.1 s. It ends at the next whole second now, as that of a release does.
void main() {
  late DatabaseManager db;
  late DatabaseQueue queue;

  setUp(() async {
    db = DatabaseManager(
      const DatabaseConfig(
        defaultConnection: 'main',
        connections: {
          'main': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
        },
      ),
    );
    await const CreateJobsTable().up(SchemaBuilder(await db.executor()));
    queue = DatabaseQueue(db);
    Clock.fake(DateTime.fromMillisecondsSinceEpoch(1000900, isUtc: true));
  });
  tearDown(() async {
    Clock.restore();
    await db.closeAll();
  });

  Future<Object?> availableAt(Duration? delay) async {
    final id = await queue.push(
      JobPayload.forJob(const _Later()),
      queue: 'default',
      delay: delay,
    );
    return (await db.table('jobs').where('id', id).first())!['available_at'];
  }

  test('a job is never there before its delay has passed', () async {
    for (final (delay, second) in [
      (const Duration(milliseconds: 1900), 1003),
      (const Duration(milliseconds: 900), 1002),
      (const Duration(milliseconds: 100), 1001),
      (const Duration(microseconds: 1), 1001),
    ]) {
      expect(await availableAt(delay), second, reason: '$delay');
    }
  });

  test('whole seconds and no delay stay as Laravel has them', () async {
    for (final (delay, second) in [
      (null, 1000),
      (Duration.zero, 1000),
      (const Duration(seconds: -5), 995),
      (const Duration(seconds: 2), 1002),
    ]) {
      expect(await availableAt(delay), second, reason: '$delay');
    }
  });

  test('a time that has just passed is now', () async {
    expect(await availableAt(const Duration(milliseconds: -500)), 1000);
    final job = (await queue.pop('default'))!;
    await queue.release(job, const Duration(milliseconds: -500));
    expect(await queue.pop('default'), isNotNull);
  });

  test('a worker finds it then, not before', () async {
    await availableAt(const Duration(milliseconds: 1900));
    Clock.travel(const Duration(milliseconds: 1899));
    expect(await queue.pop('default'), isNull);
    Clock.travel(const Duration(milliseconds: 201));
    expect(await queue.pop('default'), isNotNull);
  });
}
