import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_activitylog/daravel_activitylog.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

/// While the user of the request cannot be read, a write that would be
/// logged fails before the row is written: a client that tries again after
/// the 503 must not make a second order.
void main() {
  late Directory dir;
  late Application app;
  late TestClient user;
  late bool down;
  late int asked;
  late Future<void> Function() handler;

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('daravel_causer_');
    down = false;
    asked = 0;
    app = Application.configure(basePath: dir.path)
        .withActivityLog()
        .withEnv({
          'APP_ENV': 'testing',
          'APP_KEY': 'base64:AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=',
          'DB_DATABASE': '${dir.path}/app.sqlite',
        })
        .withMigrations(const [CreateTables(), CreateActivityLogTable()])
        .withAuth(
          (auth) => auth.register(
            'token',
            _Tokens(() {
              asked++;
              if (down) {
                throw const ServiceUnavailableHttpException();
              }
            }),
          ),
        )
        .withLogLevel(LogLevel.emergency)
        .withRouting(
          apiPrefix: '',
          api: (router) => router.post('/run', (_) async {
            await handler();
            return {'ok': true};
          }),
        )
        .create();
    await app.boot();
    await app.run(() async {
      await App.make<Migrator>().run();
      await User.definition.query().create({'name': 'Ana'});
    });
    user = TestClient(app).withToken('1');
  });

  tearDown(() async {
    await app.shutdown();
    dir.deleteSync(recursive: true);
  });

  /// The orders as the table holds them, and the events logged.
  Future<({List<Object?> orders, List<Object?> log})> state() => app.run(
    () async {
      final orders = await DB.table('orders').orderBy('id').get();
      final log = await DB.table('activity_log').orderBy('id').get();
      return (
        orders: [
          for (final row in orders)
            [row['item'], row['amount'], row['deleted_at'] != null],
        ],
        log: [for (final row in log) '${row['event']} by ${row['causer_id']}'],
      );
    },
  );

  Future<int> run(Future<void> Function() body) async {
    handler = body;
    return (await user.post('/run')).status;
  }

  Future<Order> order() async =>
      (await Order.definition.query().withTrashed().orderBy('id').first())!;

  final writes = <String, Future<void> Function()>{
    'create': () => Order.definition.query().create({'item': 'tea'}),
    'update': () async => (await order()).update({'amount': 5}),
    'increment': () async => (await order()).increment('amount'),
    'delete': () async => (await order()).delete(),
    'restore': () async => (await order()).restore(),
    'hard delete': () async =>
        (await Invoice.definition.query().first())!.delete(),
    'each of a list': () async {
      for (final item in ['tea', 'milk']) {
        await Order.definition.query().create({'item': item});
      }
    },
  };
  for (final MapEntry(key: name, value: write) in writes.entries) {
    test('$name: 503, and nothing is written', () async {
      await app.run(() async {
        final first = await Order.definition.query().create({'item': 'rice'});
        if (name == 'restore') {
          await first.delete();
        }
        await Invoice.definition.query().create({'item': 'paper'});
      });
      final before = await state();
      final invoices = await app.run(() => DB.table('invoices').count());

      down = true;
      expect(await run(write), 503);
      expect(await run(write), 503);
      final after = await state();
      expect(after.orders, before.orders);
      expect(after.log, before.log);
      expect(await app.run(() => DB.table('invoices').count()), invoices);

      down = false;
      expect(await run(write), 200);
      final logged = (await state()).log.skip(before.log.length);
      expect(logged, isNotEmpty);
      expect(logged, everyElement(endsWith('by 1')));
    });
  }

  test('inside a transaction, also when the handler goes on', () async {
    down = true;
    expect(
      await run(
        () => DB.transaction(() async {
          await DB.table('notes').insert({'item': 'unlogged'});
          await Order.definition.query().create({'item': 'tea'});
        }),
      ),
      503,
    );
    expect(await app.run(() => DB.table('notes').count()), 0);
    expect(
      await run(
        () => DB.transaction(() async {
          await DB.table('notes').insert({'item': 'unlogged'});
          try {
            await Order.definition.query().create({'item': 'tea'});
          } on ServiceUnavailableHttpException {
            // The order is not needed here.
          }
        }),
      ),
      200,
    );
    expect(await app.run(() => DB.table('notes').count()), 1);
    expect((await state()).orders, isEmpty);
  });

  test('a write that logs nothing does not ask for the user', () async {
    down = true;
    expect(
      await run(() async {
        await DB.table('orders').insert([
          {'item': 'bulk', 'amount': 1},
        ]);
        await Order.definition.query().update({'amount': 2});
        final row = await order();
        await row.updateQuietly({'amount': 3});
        await row.update({'seen': 1});
        row.disableLogging();
        await row.update({'amount': 4});
        await ActivityLog.withoutLogs(
          () => Order.definition.query().create({'item': 'silent'}),
        );
        await Order.definition.query().delete();
      }),
      200,
    );
    expect(asked, 0);
    final after = await state();
    expect(after.orders, [
      ['bulk', 4, true],
      ['silent', 0, true],
    ]);
    expect(after.log, isEmpty);
  });

  test('a causer that was chosen needs no user', () async {
    down = true;
    expect(
      await run(
        () => ActivityLog.causedBy(
          User()..setAttr('id', 9),
          () => Order.definition.query().create({'item': 'tea'}),
        ),
      ),
      200,
    );
    expect(asked, 0);
    expect((await state()).log, ['created by 9']);
  });

  test('the user is asked for once, by a guard that keeps nothing', () async {
    expect(
      await run(() async {
        final order = await Order.definition.query().create({'item': 'tea'});
        expect(asked, 1);
        await order.update({'amount': 5});
        expect(asked, 2);
        await order.delete();
        expect(asked, 3);
      }),
      200,
    );
    expect((await state()).log, [
      'created by 1',
      'updated by 1',
      'deleted by 1',
    ]);
  });

  test('any error of the guard stops the write, a guest does not', () async {
    down = true;
    final guest = TestClient(app);
    handler = writes['create']!;
    (await guest.post('/run')).assertOk();
    expect((await state()).log, ['created by null']);
    expect(jsonDecode((await user.post('/run')).body), isNot({'ok': true}));
  });
}

/// A guard of an application that reads the user at each call, so a second
/// question after the write could fail where the first did not.
final class _Tokens implements Guard<User> {
  _Tokens(this.read);

  final void Function() read;

  @override
  String get name => 'token';

  @override
  Future<User?> user() async {
    if (AuthScope.request()?.bearerToken() == null) {
      return null;
    }
    read();
    return User()..setAttr('id', 1);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class User extends Model with AuthenticatableModel {
  static final ModelDefinition<User> definition = ModelDefinition<User>(
    table: 'users',
    factory: User.new,
    fillable: ['name'],
    timestamps: false,
  );

  @override
  ModelDefinition<User> get modelDefinition => definition;
}

final class Order extends Model with LogsActivity {
  static final ModelDefinition<Order> definition = ModelDefinition<Order>(
    table: 'orders',
    factory: Order.new,
    fillable: ['item', 'amount', 'seen'],
    timestamps: false,
    softDeletes: true,
    observers: [ActivityLogObserver<Order>()],
  );

  @override
  ModelDefinition<Order> get modelDefinition => definition;

  @override
  LogOptions get activitylogOptions => LogOptions.defaults()
      .logOnly(['item', 'amount'])
      .dontLogIfAttributesChangedOnly(['seen']);
}

final class Invoice extends Model with LogsActivity {
  static final ModelDefinition<Invoice> definition = ModelDefinition<Invoice>(
    table: 'invoices',
    factory: Invoice.new,
    fillable: ['item'],
    observers: [ActivityLogObserver<Invoice>()],
  );

  @override
  ModelDefinition<Invoice> get modelDefinition => definition;

  @override
  LogOptions get activitylogOptions => LogOptions.defaults().logOnly(['item']);
}

final class CreateTables extends Migration {
  const CreateTables();

  @override
  String get name => '2026_01_01_000000_create_test_tables';

  @override
  Future<void> up(SchemaBuilder schema) async {
    await schema.create('users', (table) {
      table.id();
      table.string('name');
    });
    await schema.create('orders', (table) {
      table.id();
      table.string('item');
      table.integer('amount').defaultTo(0);
      table.integer('seen').defaultTo(0);
      table.softDeletes();
    });
    await schema.create('invoices', (table) {
      table.id();
      table.string('item');
      table.timestamps();
    });
    await schema.create('notes', (table) {
      table.id();
      table.string('item');
    });
  }

  @override
  Future<void> down(SchemaBuilder schema) async {}
}
