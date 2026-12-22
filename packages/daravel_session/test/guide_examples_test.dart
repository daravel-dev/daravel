// The regions between `// #region name` and `// #endregion name` are copied
// into docs/guide/sessions.md by `dart run tool/docs/generate.dart`: they
// compile and run here, so the guide never shows code that does not work.
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_session/daravel_session.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

final class User extends Model with AuthenticatableModel {
  static final ModelDefinition<User> definition = ModelDefinition<User>(
    table: 'users',
    factory: User.new,
    fillable: ['name', 'email', 'password'],
  );

  @override
  ModelDefinition<User> get modelDefinition => User.definition;
}

final class CreateUsers extends Migration {
  const CreateUsers();

  @override
  String get name => '2026_01_01_000000_create_users';

  @override
  Future<void> up(SchemaBuilder schema) => schema.create('users', (table) {
    table.id();
    table.string('name');
    table.string('email').unique();
    table.string('password');
    table.string('remember_token').nullable();
    table.timestamps();
  });

  @override
  Future<void> down(SchemaBuilder schema) => schema.dropIfExists('users');
}

// #region session-login
// lib/app/http/controllers/login_controller.dart
final class LoginController {
  SessionGuard<User> get guard => Auth.guard('web') as SessionGuard<User>;

  Future<Object?> store(Request request) async {
    final data = await request.validate({
      'email': Rules.required().email(),
      'password': Rules.required().string(),
    });
    // A login gives the session a new id and CSRF token (Laravel's
    // regenerate()), so an id fixed before it is worthless after it.
    final loggedIn = await guard.attempt({
      'email': data.string('email'),
      'password': data.string('password'),
    });
    if (!loggedIn) {
      throw ValidationException.withMessages({
        'email': ['These credentials do not match our records.'],
      });
    }
    return Response.redirect('/dashboard');
  }

  Future<Object?> destroy(Request request) async {
    await guard.logout();
    await request.session.invalidate();
    request.session.regenerateToken();
    return Response.redirect('/');
  }
}
// #endregion session-login

// #region session-password
// lib/app/http/controllers/password_controller.dart
final class PasswordController {
  Future<Object?> update(Request request) async {
    final data = await request.validate({
      'current_password': Rules.required().currentPassword(guard: 'web'),
      'password': Rules.required().string().min(8).confirmed(),
    });
    final user = (await Auth.guard('web').user())! as User;
    user
      ..setAttr('password', await Hash.make(data.string('password')))
      // "Remember me" cookies of every device.
      ..setAttr('remember_token', Str.random(60));
    await user.save();
    // Every other device: SESSION_DRIVER=database.
    await DB
        .table('sessions')
        .where('user_id', user.authIdentifier)
        .where('id', '!=', request.session.id)
        .delete();
    return Response.back(request);
  }
}
// #endregion session-password

void webRoutes(Router router) {
  final login = LoginController();

  router.group((router) {
    router.post('/login', login.store);
    router.post('/password', PasswordController().update).middleware([
      Mw.auth(['web']),
    ]);
    router.post('/logout', login.destroy).middleware([
      Mw.auth(['web']),
    ]);
    router.get('/dashboard', (request) => {'ok': true}).middleware([
      Mw.auth(['web']),
    ]);
    router.get(
      '/session',
      (request) => {'id': request.session.id, 'token': request.session.token},
    );
  }, middleware: const ['web']);
}

void main() {
  late Directory base;
  late Application app;

  setUp(() async {
    base = Directory.systemTemp.createTempSync('daravel_session_guide_');
    app = Application.configure(basePath: base.path)
        .withEnv({
          'APP_ENV': 'testing',
          'APP_KEY': Encrypter.generateKey(),
          'DB_DATABASE': ':memory:',
          'SESSION_DRIVER': 'database',
        })
        .withLogLevel(LogLevel.critical)
        .withSession()
        .withMigrations(const [CreateUsers(), CreateSessionsTable()])
        .withAuth(
          (auth) =>
              auth.session<User>('web', ModelUserProvider(User.definition)),
        )
        .withRouting(web: webRoutes)
        .create();
    await app.boot();
    await app.run(() async {
      await App.make<Migrator>().run();
      await User.definition.query().create({
        'name': 'Ana',
        'email': 'ana@example.com',
        'password': await Hash.make('secret'),
      });
    });
  });

  tearDown(() async {
    await app.shutdown();
    base.deleteSync(recursive: true);
  });

  test('the login renews the session; the logout ends it', () async {
    final browser = TestClient(app).browser();
    Future<Map<String, Object?>> session() async =>
        (await browser.get('/session')).jsonMap;
    final guest = await session();

    // A wrong password goes back with an error, and logs nobody in.
    (await browser.post(
      '/login',
      form: {'email': 'ana@example.com', 'password': 'wrong'},
    )).assertSessionHasErrors(['email']).assertGuest(guard: 'web');

    // Without the CSRF token the form is refused, as in Laravel.
    (await TestClient(app).post(
      '/login',
      form: {'email': 'ana@example.com', 'password': 'secret'},
    )).assertStatus(419);

    (await browser.post(
      '/login',
      form: {'email': 'ana@example.com', 'password': 'secret'},
    )).assertRedirect('/dashboard').assertAuthenticated(guard: 'web');
    final user = await session();
    expect(user['id'], isNot(guest['id']));
    expect(user['token'], isNot(guest['token']));
    (await browser.get('/dashboard')).assertOk();

    (await browser.post('/logout')).assertRedirect('/');
    final after = await session();
    expect(after['id'], isNot(user['id']));
    expect(after['token'], isNot(user['token']));
    (await browser.get('/dashboard')).assertUnauthorized();
  });

  test('a changed password ends the sessions of the other devices', () async {
    Future<TestClient> device() async {
      final browser = TestClient(app).browser();
      await browser.get('/session'); // the CSRF token
      (await browser.post(
        '/login',
        form: {'email': 'ana@example.com', 'password': 'secret'},
      )).assertRedirect('/dashboard');
      return browser;
    }

    final (phone, laptop) = (await device(), await device());
    (await laptop.post(
      '/password',
      form: {
        'current_password': 'wrong',
        'password': 'a new secret',
        'password_confirmation': 'a new secret',
      },
    )).assertSessionHasErrors(['current_password']);
    (await phone.get('/dashboard')).assertOk();

    (await laptop.post(
      '/password',
      form: {
        'current_password': 'secret',
        'password': 'a new secret',
        'password_confirmation': 'a new secret',
      },
    )).assertStatus(302);
    (await laptop.get('/dashboard')).assertOk();
    (await phone.get('/dashboard')).assertUnauthorized();
  });
}
