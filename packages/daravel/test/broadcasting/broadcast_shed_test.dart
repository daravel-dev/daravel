import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

/// The coordinator of one isolate, but the broadcast publish fails with
/// [failure] while one is set: as under a flood, where a worker's channel
/// sheds bulk calls or the coordinator does not answer in time.
final class _FailingBroadcasts implements TypedCoordinatorChannel {
  _FailingBroadcasts(this._inner);

  final LocalCoordinatorChannel _inner;
  Object? failure;

  /// Only the publish to this channel fails, when it is set.
  String? only;

  @override
  StateScope get scope => _inner.scope;

  @override
  bool get isRemote => _inner.isRemote;

  @override
  Future<Object?> call(
    String service,
    String op,
    Map<String, Object?> args, {
    Duration timeout = const Duration(seconds: 1),
  }) async {
    final error = failure;
    if (error != null &&
        service == 'broadcast' &&
        op == 'publish' &&
        (only == null || args['channel'] == only)) {
      throw error;
    }
    return _inner.call(service, op, args, timeout: timeout);
  }

  @override
  Future<Object?> callTyped(
    String service,
    Object message, {
    Duration timeout = const Duration(seconds: 1),
  }) => _inner.callTyped(service, message, timeout: timeout);
}

final class CreateNotesTable extends Migration {
  const CreateNotesTable();

  @override
  String get name => '2026_11_11_000000_create_notes_table';

  @override
  Future<void> up(SchemaBuilder schema) => schema.create('notes', (t) {
    t.id();
    t.string('text');
  });

  @override
  Future<void> down(SchemaBuilder schema) => schema.drop('notes');
}

/// A job that broadcasts.
final class Announce extends Job {
  const Announce();

  @override
  String get jobName => 'announce';

  @override
  Map<String, Object?> toJson() => const {};

  @override
  Future<void> handle(JobContext ctx) =>
      Broadcast.send('news', ['news'], {'n': 4});
}

void main() {
  late Application app;
  late TestClient client;
  late _FailingBroadcasts channel;
  final shed = <BroadcastShed>[];

  setUp(() async {
    shed.clear();
    channel = _FailingBroadcasts(
      LocalCoordinatorChannel(createStandardCoordinator()),
    );
    app =
        Application.configure(
              basePath: Directory.systemTemp
                  .createTempSync('daravel_shed_')
                  .path,
            )
            .withEnv(const {
              'APP_ENV': 'testing',
              'DB_DATABASE': ':memory:',
              'REVERB_APP_ID': '42',
              'REVERB_APP_KEY': 'daravel-key',
              'REVERB_APP_SECRET': 'daravel-secret',
              'METRICS_ENABLED': 'true',
            })
            .withLogLevel(LogLevel.critical)
            .withMigrations(const [CreateNotesTable()])
            .withJobs([JobDefinition('announce', (_) => const Announce())])
            .withBroadcasting()
            .withEvents((events) => events.listen<BroadcastShed>(shed.add))
            .withRouting(
              api: (r) => r
                ..post('/send', (request) async {
                  await Broadcast.send('news', ['news'], {'n': 1});
                  return Response.noContent();
                })
                ..post('/announce', (request) async {
                  // QUEUE_CONNECTION=sync (the default): run inline here.
                  await Queue.push(const Announce());
                  return Response.noContent();
                })
                ..post('/commit', (request) async {
                  await DB.transaction(() async {
                    await DB.table('notes').insert({'text': 'kept'});
                    await Broadcast.send('news', ['news'], {'n': 2});
                  });
                  return Response.noContent();
                }),
            )
            .create()
          ..coordinator = channel;
    await app.boot();
    await app.run(() => App.make<Migrator>().run());
    client = TestClient(app);
  });

  tearDown(() => app.shutdown());

  Future<String> metrics() => app.run(() => App.make<AppMetrics>().render());

  test('a broadcast the coordinator sheds does not fail the request: '
      'counted, logged and told as BroadcastShed', () async {
    channel.failure = const CoordinatorOverloaded('broadcast');
    final response = await client.post('/api/send');
    expect(response.status, 204);
    expect(
      await metrics(),
      contains('broadcast_shed_total{reason="overloaded"} 1'),
    );
    expect(shed, hasLength(1));
    expect(shed.single.event, 'news');
    expect(shed.single.channels, ['news']);
    expect(shed.single.reason, 'overloaded');
  });

  test('a coordinator that does not answer in time: the same, reason '
      'timeout', () async {
    channel.failure = CoordinatorTimeoutException(
      'broadcast',
      const Duration(seconds: 1),
    );
    expect((await client.post('/api/send')).status, 204);
    expect(shed.single.reason, 'timeout');
    expect(
      await metrics(),
      contains('broadcast_shed_total{reason="timeout"} 1'),
    );
  });

  test('of several channels only those that were dropped are told as '
      'such', () async {
    channel
      ..failure = const CoordinatorOverloaded('broadcast')
      ..only = 'orders.2';
    await app.run(() async {
      final got = <String>[];
      final orders = await App.make<Broadcaster>().subscribe('orders.1');
      orders.messages.listen(got.add);
      await Broadcast.send(
        'updated',
        ['orders.1', 'orders.2', 'orders.3'],
        {'n': 1},
      );
      await pumpEventQueue();
      expect(got, hasLength(1));
      await orders.cancel();
    });
    expect(shed.single.channels, ['orders.2']);
  });

  test('after commit: the data is committed and the request answers', () async {
    channel.failure = const CoordinatorOverloaded('broadcast');
    expect((await client.post('/api/commit')).status, 204);
    final rows = await app.run(() => DB.table('notes').get());
    expect(rows.map((r) => r['text']), ['kept']);
    expect(shed, hasLength(1));
  });

  test('in a job a worker runs it is raised, so the job is retried', () async {
    channel.failure = const CoordinatorOverloaded('broadcast');
    final outcome = await app.run(() async {
      final queues = App.make<QueueManager>();
      final memory = queues.connection('memory');
      await queues.push(
        const Announce(),
        connection: 'memory',
        queue: 'default',
      );
      final popped = (await memory.pop('default'))!;
      return queues.processor.process(memory, popped, tries: 3);
    });
    expect(outcome, JobOutcome.released, reason: 'failed, to be retried');
    expect(shed, isEmpty);
  });

  test('a sync job runs inline in the request and cannot be retried: '
      'dropped and told, as in the request', () async {
    channel.failure = const CoordinatorOverloaded('broadcast');
    expect((await client.post('/api/announce')).status, 204);
    expect(shed, hasLength(1));
  });

  test('any other error still fails the request', () async {
    channel.failure = StateError('a programming error');
    final response = await client.post('/api/send');
    expect(response.status, 500);
    expect(shed, isEmpty);
  });
}
