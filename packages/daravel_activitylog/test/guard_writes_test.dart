import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_activitylog/daravel_activitylog.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

/// A guard that writes a logged model while it finds the user (single
/// sign-on that makes the account at the first visit): looking the causer
/// up before that write asks the same guard again.
void main() {
  late Directory dir;
  late Application app;
  late TestClient client;
  late int resolves;

  /// Finds the user of the request, as the test says.
  late Future<User?> Function() find;

  Future<User?> resolve(Request request) {
    // Instead of a test that never ends.
    if (++resolves > 20) {
      throw StateError('the guard asks itself without end');
    }
    return find();
  }

  Future<void> boot(Guard<User> guard) async {
    app = Application.configure(basePath: dir.path)
        .withActivityLog()
        .withEnv({
          'APP_ENV': 'testing',
          'APP_KEY': 'base64:AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=',
          'DB_DATABASE': '${dir.path}/app.sqlite',
          'AUTH_GUARD': 'sso',
        })
        .withMigrations(const [CreateTables(), CreateActivityLogTable()])
        .withAuth((auth) => auth.register('sso', guard))
        .withLogLevel(LogLevel.emergency)
        .withRouting(
          apiPrefix: '',
          api: (router) {
            router.get('/me', (_) => {'ok': true}).middleware(const ['auth']);
            router.post('/orders', (_) async {
              await Order.definition.query().create({'item': 'tea'});
              return {'ok': true};
            });
          },
        )
        .create();
    await app.boot();
    await app.run(() => App.make<Migrator>().run());
    client = TestClient(app);
  }

  setUp(() {
    dir = Directory.systemTemp.createTempSync('daravel_sso_');
    resolves = 0;
  });

  tearDown(() async {
    await app.shutdown();
    dir.deleteSync(recursive: true);
  });

  Future<List<String>> log() => app.run(
    () async => [
      for (final row in await DB.table('activity_log').orderBy('id').get())
        '${row['subject_type']} ${row['event']} by ${row['causer_id']}'
            .split(r'\')
            .last,
    ],
  );

  Future<int> users() => app.run(() => DB.table('users').count());

  for (final (name, guard) in [
    (
      'a closure guard',
      () => ClosureGuard<User>(name: 'sso', resolver: resolve),
    ),
    ('a guard that keeps nothing', () => _Direct(resolve)),
  ]) {
    group(name, () {
      test('makes the account at the first visit, once', () async {
        find = () => User.definition.query().firstOrCreate({'name': 'Ana'});
        await boot(guard());
        (await client.get('/me')).assertOk();
        expect(await users(), 1);
        expect(await log(), ['User created by 1']);
      });

      test('also when a logged write is what asks for the user', () async {
        find = () => User.definition.query().firstOrCreate({'name': 'Ana'});
        await boot(guard());
        (await client.post('/orders')).assertOk();
        expect(await users(), 1);
        expect(await log(), ['User created by 1', 'Order created by 1']);
      });

      test('without a unique index: no second row', () async {
        find = () async =>
            await User.definition.query().where('name', 'Ana').first() ??
            await User.definition.query().create({'name': 'Ana'});
        await boot(guard());
        (await client.get('/me')).assertOk();
        expect(await users(), 1);
      });

      test('notes each visit in a column that is not logged', () async {
        await boot(guard());
        await app.run(() => User.definition.query().create({'name': 'Ana'}));
        final before = await log();
        resolves = 0;
        var visit = 0;
        find = () async {
          final user = (await User.definition.query().first())!;
          await user.update({'visits': ++visit});
          return user;
        };
        (await client.get('/me')).assertOk();
        expect(await log(), before);
      });

      test('that cannot read the user still stops the write', () async {
        find = () => throw const ServiceUnavailableHttpException();
        await boot(guard());
        (await client.post('/orders')).assertStatus(503);
        expect(await app.run(() => DB.table('orders').count()), 0);
      });
    });
  }
}

final class _Direct implements Guard<User> {
  _Direct(this.resolve);

  final Future<User?> Function(Request request) resolve;

  @override
  String get name => 'sso';

  @override
  Future<User?> user() async {
    final request = AuthScope.request();
    return request == null ? null : resolve(request);
  }

  @override
  Future<bool> check() async => await user() != null;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class User extends Model with AuthenticatableModel, LogsActivity {
  static final ModelDefinition<User> definition = ModelDefinition<User>(
    table: 'users',
    factory: User.new,
    fillable: ['name', 'visits'],
    timestamps: false,
    observers: [ActivityLogObserver<User>()],
  );

  @override
  ModelDefinition<User> get modelDefinition => definition;

  @override
  LogOptions get activitylogOptions => LogOptions.defaults()
      .logOnly(['name'])
      .logOnlyDirty()
      .dontSubmitEmptyLogs();
}

final class Order extends Model with LogsActivity {
  static final ModelDefinition<Order> definition = ModelDefinition<Order>(
    table: 'orders',
    factory: Order.new,
    fillable: ['item'],
    timestamps: false,
    observers: [ActivityLogObserver<Order>()],
  );

  @override
  ModelDefinition<Order> get modelDefinition => definition;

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
      table.integer('visits').defaultTo(0);
    });
    await schema.create('orders', (table) {
      table.id();
      table.string('item');
    });
  }

  @override
  Future<void> down(SchemaBuilder schema) async {}
}
