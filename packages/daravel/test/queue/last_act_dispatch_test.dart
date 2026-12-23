import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

final class Plain extends Job {
  const Plain();
  @override
  String get jobName => 'plain';
  @override
  Map<String, Object?> toJson() => const {};
  @override
  Future<void> handle(JobContext ctx) async {}
}

final class PlainMail extends Mailable with ShouldQueue {
  @override
  Envelope envelope() => const Envelope(subject: 'Plain');
  @override
  MailContent content() => const MailContent(text: 'plain');
}

/// Two mails to each: the second is pushed when the first one is.
final class Shipped extends Notification with ShouldQueue {
  const Shipped();
  @override
  List<String> via(Object notifiable) => const ['mail'];
  @override
  NotificationMail toMail(Object notifiable) =>
      NotificationMail().subject('Shipped').line('On its way.');
}

final class OrderPlaced {
  const OrderPlaced(this.id);
  final int id;
}

final class Warehouse extends QueuedListener<OrderPlaced> {
  const Warehouse();
  @override
  Future<void> handle(OrderPlaced event) async {}
  @override
  Map<String, Object?> eventToJson(OrderPlaced event) => {'id': event.id};
  @override
  OrderPlaced eventFromJson(Map<String, Object?> json) =>
      OrderPlaced(json['id']! as int);
}

final class OrderPaid {
  const OrderPaid();
}

/// Behind plain listeners.
final class Bookkeeping extends QueuedListener<OrderPaid> {
  const Bookkeeping();
  @override
  Future<void> handle(OrderPaid event) async {}
  @override
  Map<String, Object?> eventToJson(OrderPaid event) => const {};
  @override
  OrderPaid eventFromJson(Map<String, Object?> json) => const OrderPaid();
}

final class Moved with ShouldBroadcast {
  @override
  List<String> broadcastOn() => ['orders'];
}

/// What an application dispatches without `await` as the last act of a
/// transaction is on the queue when that has committed, whether the push waits
/// for the commit or not, and not when it has rolled back.
void main() {
  final acts = <String, (int, Future<void> Function())>{
    'a job': (1, () async => Queue.dispatch(const Plain())),
    'two jobs': (
      2,
      () => Future.wait([
        Queue.dispatch(const Plain()),
        Queue.dispatch(const Plain()),
      ]),
    ),
    'Queue.push': (1, () => Queue.push(const Plain())),
    'a mail': (1, () => Mail.to('teo@shop.test').send(PlainMail())),
    'a notification to two': (
      2,
      () => Notifications.send([
        Notifications.route('mail', 'a@shop.test'),
        Notifications.route('mail', 'b@shop.test'),
      ], const Shipped()),
    ),
    'an event with a queued listener': (
      1,
      () => Event.dispatch(const OrderPlaced(1)),
    ),
    'an event with a queued listener behind plain ones': (
      1,
      () => Event.dispatch(const OrderPaid()),
    ),
  };

  for (final afterCommit in [true, false]) {
    group('QUEUE_AFTER_COMMIT=$afterCommit:', () {
      late Application app;

      setUp(() async {
        app = Application.configure(basePath: Directory.systemTemp.path)
            .withEnv({
              'APP_ENV': 'testing',
              'DB_DATABASE': ':memory:',
              'QUEUE_CONNECTION': 'database',
              'QUEUE_AFTER_COMMIT': '$afterCommit',
              'MAIL_FROM_ADDRESS': 'shop@shop.test',
            })
            .withMigrations(const [CreateJobsTable()])
            .create();
        await app.boot();
        await app.container.make<Migrator>().run();
        app.container.make<EventDispatcher>()
          ..listenQueued<OrderPlaced>(const Warehouse())
          ..listenQueued<OrderPaid>(const Bookkeeping())
          ..listen<OrderPaid>((_) {})
          ..listen<OrderPaid>((_) => DB.select('SELECT 1 AS x'))
          ..listen<OrderPaid>((_) async {});
      });

      tearDown(() => app.shutdown());

      for (final MapEntry(key: name, value: (count, act)) in acts.entries) {
        test(
          name,
          () => app.run(() async {
            for (final nested in [false, true]) {
              await DB.table('jobs').delete();
              Future<void> body() async => unawaited(act());
              await DB.transaction(
                () => nested ? DB.transaction(body) : body(),
              );
              // A push that waits for the commit is no part of it.
              await Future<void>.delayed(const Duration(milliseconds: 20));
              expect(
                await DB.table('jobs').count(),
                count,
                reason: nested ? 'nested' : 'flat',
              );

              await DB.table('jobs').delete();
              await expectLater(
                DB.transaction(() async {
                  await (nested ? DB.transaction(body) : body());
                  await Future<void>.delayed(const Duration(milliseconds: 5));
                  throw StateError('mine');
                }),
                throwsStateError,
              );
              await Future<void>.delayed(const Duration(milliseconds: 20));
              expect(await DB.table('jobs').count(), 0);
            }
          }),
        );
      }

      if (!afterCommit) {
        for (final MapEntry(key: name, value: (_, act)) in acts.entries) {
          if (name.contains('job')) {
            continue; // Queue.dispatch: an ignored error is a handled one.
          }
          test(
            '$name that cannot be queued',
            () => app.run(() async {
              await DB.statement('ALTER TABLE jobs RENAME TO other_jobs');
              await DB.statement('CREATE TABLE marks (id integer)');
              for (final nested in [false, true]) {
                Future<void> body() async {
                  await DB.statement('INSERT INTO marks VALUES (1)');
                  // Its error has nobody to go to but the transaction.
                  act().ignore();
                }

                await expectLater(
                  DB.transaction(() => nested ? DB.transaction(body) : body()),
                  throwsA(isA<QueryException>()),
                );
                expect(await DB.table('marks').count(), 0);
              }
            }),
          );
        }

        test(
          'an error the body has caught does not count',
          () => app.run(() async {
            await DB.statement('ALTER TABLE jobs RENAME TO other_jobs');
            await DB.statement('CREATE TABLE marks (id integer)');
            await DB.transaction(() async {
              await DB.statement('INSERT INTO marks VALUES (1)');
              for (final push in [
                () async => Queue.push(const Plain()),
                () async => Mail.to('teo@shop.test').send(PlainMail()),
                () async => Queue.dispatch(const Plain()),
              ]) {
                await expectLater(push(), throwsA(isA<QueryException>()));
              }
            });
            expect(await DB.table('marks').count(), 1);
          }),
        );
      }

      test(
        'a broadcast',
        () => app.run(() async {
          final fake = Broadcast.fake();
          for (final nested in [false, true]) {
            fake.broadcasts.clear();
            Future<void> body() async => unawaited(Event.dispatch(Moved()));
            await DB.transaction(() => nested ? DB.transaction(body) : body());
            await Future<void>.delayed(const Duration(milliseconds: 20));
            expect(fake.broadcasts, hasLength(1));
          }
        }),
      );
    });
  }
}
