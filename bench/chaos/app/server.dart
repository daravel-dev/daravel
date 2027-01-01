import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_redis/daravel_redis.dart';
import 'package:dartisan_cli/dartisan_cli.dart';

/// How many accounts there are, and what each has at the start.
const int accountCount = 20, startBalance = 100000;

/// Faults that the judge has to find (`CHAOS_PLANT`, several with a comma):
/// `not-idempotent`, `not-unique`, `before-commit`, `no-forget`.
final Set<String> _planted = {
  ...?Platform.environment['CHAOS_PLANT']?.split(','),
};

/// What the guide says for money (`routing.md`, "It is not exactly-once"): the
/// key in a column with a unique index, in the transaction of the transfer.
final bool _uniqueKey = Platform.environment['CHAOS_UNIQUE_KEY'] == 'true';

/// How long a balance may be read from the cache. A reader that computed it
/// just before a write ended may store it just after that write forgot it.
const Duration balanceTtl = Duration(seconds: 3);

final class CreateChaosTables extends Migration {
  const CreateChaosTables();

  @override
  String get name => '2027_01_01_000000_create_chaos_tables';

  // No index but those of the guide is unique: what was written twice has to
  // show, not to fail.
  @override
  Future<void> up(SchemaBuilder schema) async {
    await schema.create('accounts', (t) {
      t.id();
      t.bigInteger('balance');
      t.bigInteger('version');
    });
    await schema.create('transfers', (t) {
      t.id();
      t.string('key').index();
      t.bigInteger('source');
      t.bigInteger('target');
      t.bigInteger('amount');
    });
    await schema.create('transfer_keys', (t) {
      t.string('key').unique();
      t.bigInteger('transfer_id');
    });
    await schema.create('orders', (t) {
      t.id();
      t.string('key').index();
      t.boolean('booked');
      t.bigInteger('at_ms');
    });
    for (final table in ['bookings', 'booking_runs', 'mails']) {
      await schema.create(table, (t) {
        t.id();
        t.bigInteger('order_id').index();
        t.bigInteger('at_ms');
      });
    }
    await schema.create('minutes', (t) {
      t.id();
      t.bigInteger('minute').index();
      t.bigInteger('pid');
      t.bigInteger('at_ms');
    });
  }

  @override
  Future<void> down(SchemaBuilder schema) async {}
}

int _now() => DateTime.now().millisecondsSinceEpoch;

/// Books an order once. A second run finds the booking and leaves it.
final class BookOrder extends Job {
  const BookOrder(this.orderId);

  final int orderId;

  @override
  String get jobName => 'book-order';

  @override
  String? get uniqueId => _planted.contains('not-unique') ? null : '$orderId';

  @override
  Duration get uniqueFor => const Duration(seconds: 30);

  @override
  int get tries => 20;

  @override
  Duration get timeout => const Duration(seconds: 5);

  @override
  Map<String, Object?> toJson() => {'order_id': orderId};

  @override
  Future<void> handle(JobContext ctx) async {
    await DB.table('booking_runs').insert({
      'order_id': orderId,
      'at_ms': _now(),
    });
    // What a booking takes. The second dispatch of the order comes meanwhile.
    await Future<void>.delayed(const Duration(milliseconds: 40));
    await DB.transaction(() async {
      final order = await DB
          .table('orders')
          .where('id', orderId)
          .lockForUpdate()
          .first();
      if (order?['booked'] == true) {
        return;
      }
      await DB.table('bookings').insert({'order_id': orderId, 'at_ms': _now()});
      await DB.table('orders').where('id', orderId).update({'booked': true});
    });
  }
}

/// Counts a mail of an order; twice is no harm.
final class CountMail extends Job {
  const CountMail(this.orderId);

  final int orderId;

  @override
  String get jobName => 'count-mail';

  @override
  int get tries => 20;

  @override
  Duration get timeout => const Duration(seconds: 5);

  @override
  Map<String, Object?> toJson() => {'order_id': orderId};

  @override
  Future<void> handle(JobContext ctx) =>
      DB.table('mails').insert({'order_id': orderId, 'at_ms': _now()});
}

/// The application of the chaos run: what must not be lost or doubled, as the
/// guide says to write it.
Application createChaosApp() =>
    Application.configure(basePath: Directory.current.path)
        .withRedis()
        .withMigrations(const [
          CreateChaosTables(),
          CreateCacheTable(),
          CreateJobsTable(),
        ])
        .withJobs([
          JobDefinition(
            'book-order',
            (json) => BookOrder(json['order_id']! as int),
          ),
          JobDefinition(
            'count-mail',
            (json) => CountMail(json['order_id']! as int),
          ),
        ])
        .withSchedule((schedule) {
          schedule
              .call(
                () => DB.table('minutes').insert({
                  'minute': _now() ~/ 60000,
                  'pid': pid,
                  'at_ms': _now(),
                }),
              )
              .named('minute')
              .everyMinute()
              .onOneServer();
          // A process that dies between the commit and the push loses the job
          // (background.md, "Attempts, timeouts and retry_after"), so an order
          // without its booking is dispatched again.
          schedule.call(_sweep).named('sweep').everyTenSeconds();
        })
        .withRouting(health: '/up', web: _routes)
        .create();

Future<void> _sweep() async {
  final late = await DB
      .table('orders')
      .where('booked', false)
      .where('at_ms', '<', _now() - 5000)
      .orderBy('id')
      .limit(200)
      .get();
  for (final order in late) {
    await Queue.dispatch(BookOrder(order['id']! as int));
  }
}

void _routes(Router r) {
  final transfers = r.post('/transfers', _transfer);
  final orders = r.post('/orders', _order);
  if (!_planted.contains('not-idempotent')) {
    // Shorter than the default of 30 seconds, so that a run of some minutes
    // sees the key of a killed process come free.
    transfers.idempotent(required: true, lockFor: const Duration(seconds: 5));
    orders.idempotent(required: true, lockFor: const Duration(seconds: 5));
  }
  r.get('/accounts/{id}', (req) async {
    final id = req.param<int>('id');
    return Cache.remember<Map<String, Object?>>(
      'account:$id',
      balanceTtl,
      () async => (await DB.table('accounts').where('id', id).first())!,
    );
  });
}

Future<Object?> _transfer(Request req) async {
  final data = (await req.validate({
    'source': 'required|integer',
    'target': 'required|integer',
    'amount': 'required|integer|min:1',
  })).toMap();
  final key = req.header('Idempotency-Key')!;
  final source = data['source']! as int, target = data['target']! as int;
  final amount = data['amount']! as int;
  final result = await DB.transaction(() async {
    final versions = <String, Object?>{};
    // In the order of their ids, so that two transfers wait for each other.
    for (final id in [source, target]..sort()) {
      final row = (await DB
          .table('accounts')
          .where('id', id)
          .lockForUpdate()
          .first())!;
      final version = (row['version']! as int) + 1;
      await DB.table('accounts').where('id', id).update({
        'balance': (row['balance']! as int) + (id == source ? -amount : amount),
        'version': version,
      });
      versions['$id'] = version;
    }
    final id = await DB.table('transfers').insertGetId({
      'key': key,
      'source': source,
      'target': target,
      'amount': amount,
    });
    if (_uniqueKey) {
      await DB.table('transfer_keys').insert({'key': key, 'transfer_id': id});
    }
    return {'id': id, 'versions': versions};
  });
  if (!_planted.contains('no-forget')) {
    try {
      await Cache.forget('account:$source');
      await Cache.forget('account:$target');
    } on Object catch (error) {
      // The transfer is done: the cached balance ends with its time.
      Log.warning('The balances of a transfer stay cached.', {
        'error': '$error',
      });
    }
  }
  return Response.json(result, status: 201);
}

Future<Object?> _order(Request req) async {
  final data = (await req.validate({'undo': 'sometimes|boolean'})).toMap();
  final key = req.header('Idempotency-Key')!;
  final id = await DB.transaction(() async {
    final id =
        (await DB.table('orders').insertGetId({
              'key': key,
              'booked': false,
              'at_ms': _now(),
            }))!
            as int;
    // Twice, as from a second click: the job is unique.
    for (final job in [BookOrder(id), CountMail(id), BookOrder(id)]) {
      final dispatch = Queue.dispatch(job);
      await (_planted.contains('before-commit')
          ? dispatch.beforeCommit()
          : dispatch);
    }
    if (data['undo'] == true) {
      throw const HttpException(422, 'Undone.');
    }
    return id;
  });
  return Response.json({'id': id}, status: 201);
}

Future<void> main(List<String> args) async {
  if (args.firstOrNull == 'dartisan') {
    exitCode = await DartisanRunner(createChaosApp).execute(args.sublist(1));
    return;
  }
  if (args.firstOrNull == 'seed') {
    final app = createChaosApp();
    await app.boot();
    await app.run(() async {
      await App.make<Migrator>().run();
      for (var id = 1; id <= accountCount; id++) {
        await DB.table('accounts').insert({
          'id': id,
          'balance': startBalance,
          'version': 1,
        });
      }
    });
    await app.shutdown();
    exit(0);
  }
  exitCode = await Application.serveWith(createChaosApp, arguments: args);
}
