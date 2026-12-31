import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_session/daravel_session.dart';
import 'package:test/test.dart';

/// A key that is text stays text on its way through the remember cookie, also
/// one of digits (a staff or an identity number).
void main() {
  for (final key in ['0019800101', '198001012005011001', 'jo']) {
    test('the remember cookie of the user "$key" logs them in', () async {
      final base = Directory.systemTemp.createTempSync('daravel_text_key');
      addTearDown(() => base.deleteSync(recursive: true));
      SessionGuard<_Staff> guard() => Auth.guard('web') as SessionGuard<_Staff>;
      final asked = <Object?>[];
      final app = Application.configure(basePath: base.path)
          .withEnv({
            'APP_ENV': 'testing',
            'APP_KEY': 'base64:AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=',
            'DB_DATABASE': ':memory:',
            'SESSION_DRIVER': 'array',
          })
          .withLogLevel(LogLevel.critical)
          .withSession()
          .withMigrations(const [_CreateStaff()])
          .withAuth(
            (auth) => auth.session<_Staff>(
              'web',
              ModelUserProvider<_Staff>(_Staff.definition),
            ),
          )
          .withRouting(
            web: (router) => router
              ..get('/login', (_) async {
                final staff = await _Staff.definition.query().find(key);
                await guard().login(staff!, remember: true);
                return 'in';
              })
              ..get(
                '/me',
                (_) async => '${(await guard().user())?.authIdentifier}',
              ),
          )
          .create();
      await app.boot();
      addTearDown(app.shutdown);
      await app.run(() async {
        await App.make<Migrator>().run();
        await DB.table('staff').insert({'number': key, 'password': 'hash'});
      });

      final login = await app.handle(Request.fake(path: '/login'));
      final remember = login.headers
          .all('set-cookie')
          .firstWhere((line) => line.startsWith('remember_web_'))
          .split(';')
          .first;
      app.container.make<DatabaseManager>().listen((query) {
        if (query.sql.toLowerCase().startsWith('select') &&
            query.sql.contains('staff')) {
          asked.addAll(query.bindings.whereType<Object>().take(1));
        }
      });
      // The session is over; the browser has the remember cookie only.
      final me = await app.handle(
        Request.fake(path: '/me', headers: {'cookie': remember}),
      );
      expect(utf8.decode((me.body as BytesBody).bytes), key);
      // As text: a database need not compare it with a number.
      expect(asked, [key]);
    });
  }
}

final class _Staff extends Model with AuthenticatableModel {
  static final ModelDefinition<_Staff> definition = ModelDefinition<_Staff>(
    table: 'staff',
    factory: _Staff.new,
    primaryKey: 'number',
    keyType: KeyType.string,
    timestamps: false,
  );

  @override
  ModelDefinition<_Staff> get modelDefinition => _Staff.definition;
}

final class _CreateStaff extends Migration {
  const _CreateStaff();

  @override
  String get name => '2026_01_01_000000_create_staff';

  @override
  Future<void> up(SchemaBuilder schema) => schema.create('staff', (table) {
    table.string('number').primary();
    table.string('password');
    table.string('remember_token').nullable();
  });

  @override
  Future<void> down(SchemaBuilder schema) => schema.dropIfExists('staff');
}
