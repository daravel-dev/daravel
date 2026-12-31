import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_session/daravel_session.dart';
import 'package:test/test.dart';

import '../../daravel/test/support/temp_directory.dart';

/// One browser with a remember cookie, and with or without a session, over
/// two and three requests: every kind of route, with the password changed on
/// another device before, during or between them, and with the sessions or
/// the users out of reach in one. Who is logged in at the end on a route with
/// `auth.session` is nobody after a change, and the user without one.
void main() {
  // 8 to 11 write a hash in one form, 12 and 13 in the other.
  for (final compat in ['8', '11', '12', '13']) {
    // One start at a time: a cell is some milliseconds of work, half of it
    // hashes, and all of them together came near the limit on a busy machine.
    for (final start in _Start.values) {
      test('COMPAT_LARAVEL_VERSION=$compat, ${start.name}', () async {
        final world = await _World.start(compat);
        final wrong = <String, int>{};
        final examples = <String>[];
        var cells = 0;
        for (final cell in _cells(start)) {
          cells++;
          for (final fault in await world.run(cell)) {
            wrong[fault] = (wrong[fault] ?? 0) + 1;
            if (examples.length < 40) {
              examples.add('$cell: $fault');
            }
          }
        }
        // When a kind of cell goes or comes, say so here.
        expect(cells, 1662);
        expect(wrong, isEmpty, reason: '$cells cells\n${examples.join('\n')}');
      }, timeout: const Timeout(Duration(minutes: 2)));
    }
  }
}

/// What the browser has at first besides the remember cookie.
enum _Start { cookieOnly, session, sessionOfPlainLogin }

enum _Route {
  plain('/plain'),
  plainRead('/plain-read'),
  checked('/checked'),
  checkedRead('/checked-read'),
  authFirst('/auth-first'),
  authFirstRead('/auth-first-read');

  const _Route(this.path);

  final String path;

  /// Whether `auth.session` runs on it.
  bool get checks => this != plain && this != plainRead;
}

/// How another device changes the password.
enum _Change { save, logoutOthers }

/// Where in a request it does.
enum _When { before, asUserIsRead, inRoute }

enum _Down { sessions, users }

/// The requests of the browser before the last one, which is [_Route.checked].
/// The change comes at request [at]; `at == routes.length` is just before the
/// last one, null never.
typedef _Cell = ({
  _Start start,
  List<_Route> routes,
  _Change? change,
  int? at,
  _When when,
  _Down? down,
  int? downAt,
});

Iterable<_Cell> _cells(_Start start) sync* {
  final lists = [
    for (final a in _Route.values) ...[
      [a],
      for (final b in _Route.values) [a, b],
    ],
  ];
  for (final routes in lists) {
    final outages = <(_Down?, int?)>[
      (null, null),
      for (final down in _Down.values)
        for (var i = 0; i < routes.length; i++) (down, i),
    ];
    for (final (down, downAt) in outages) {
      yield (
        start: start,
        routes: routes,
        change: null,
        at: null,
        when: _When.before,
        down: down,
        downAt: downAt,
      );
      for (final change in _Change.values) {
        for (var at = 0; at <= routes.length; at++) {
          for (final when in _When.values) {
            // The last request is not one to change it during. With an outage
            // before or after them only: that is what an outage meets.
            if (when != _When.before && (at == routes.length || down != null)) {
              continue;
            }
            yield (
              start: start,
              routes: routes,
              change: change,
              at: at,
              when: when,
              down: down,
              downAt: downAt,
            );
          }
        }
      }
    }
  }
}

final class _World {
  _World._(this.app, this.users, this.sessions, this._gate);

  static Future<_World> start(String compat) async {
    final base = Directory.systemTemp.createTempSync('daravel_remember_table');
    addTearDown(() => deleteTempDirectory(base));
    final gate = _Gate();
    final users = _Users(gate);
    final sessions = _Sessions();
    final app = _app(base.path, compat, users, sessions, gate);
    await app.boot();
    addTearDown(app.shutdown);
    final world = _World._(app, users, sessions, gate);
    await app.run(() async {
      await App.make<Migrator>().run();
      world._hash = await Hash.make('secret');
      await DB.table('users').insert({
        'id': 1,
        'name': 'Ann',
        'password': world._hash,
        'remember_token': 'token',
      });
    });
    return world;
  }

  final Application app;
  final _Users users;
  final _Sessions sessions;
  final _Gate _gate;
  late final String _hash;

  /// The logins every cell starts with, made once for each.
  final _starts = <_Start, (_Browser, _Browser, Map<String, String>)>{};

  Future<(_Browser, _Browser)> _begin(_Start start) async {
    if (_starts[start] == null) {
      sessions.payloads = {};
      final (browser, other) = (_Browser(), _Browser());
      final login = start == _Start.sessionOfPlainLogin
          ? '/login-plain'
          : '/login';
      expect((await browser.get(app, login)).$1, 200);
      if (start == _Start.cookieOnly) {
        browser.cookies.removeWhere((name, _) => !name.startsWith('remember_'));
      }
      expect((await other.get(app, '/login')).$1, 200);
      _starts[start] = (browser, other, sessions.payloads);
    }
    final (browser, other, payloads) = _starts[start]!;
    sessions.payloads = payloads;
    return (browser.copy(), other.copy());
  }

  /// What went wrong in [cell].
  Future<List<String>> run(_Cell cell) async {
    await app.run(
      () => DB.table('users').where('id', 1).update({
        'password': _hash,
        'remember_token': 'token',
      }),
    );
    final (browser, other) = await _begin(cell.start);
    final faults = <String>[];
    var changed = false;
    Future<void> change() async {
      final path = cell.change == _Change.save ? '/save' : '/others';
      expect((await other.get(app, path)).$2, 'changed');
      changed = true;
    }

    Future<void> request(_Route route, {_Down? down, _When? during}) async {
      final before = changed;
      users.down = down == _Down.users;
      sessions.down = down == _Down.sessions;
      final (int, String) answer;
      if (during == null) {
        answer = await browser.get(app, route.path);
      } else {
        final waits = _gate.close(during);
        final running = browser.get(app, route.path);
        await Future.any([waits, running]);
        _gate.pass();
        await change();
        _gate.open();
        answer = await running;
      }
      users.down = sessions.down = false;
      final (status, body) = answer;
      if (before && route.checks && body == 'user 1') {
        faults.add('${route.name} let the old password in');
      }
      if (!changed && down == null && body != 'user 1') {
        faults.add('${route.name} refused the right password ($status)');
      }
      if (status >= 500 && down == null) {
        faults.add('${route.name} answered $status');
      }
    }

    for (final (i, route) in cell.routes.indexed) {
      if (cell.at == i && cell.when == _When.before) {
        await change();
      }
      await request(
        route,
        down: cell.downAt == i ? cell.down : null,
        during: cell.at == i && cell.when != _When.before ? cell.when : null,
      );
    }
    if (cell.at == cell.routes.length) {
      await change();
    }
    await request(_Route.checked);
    // The device that changed the password is not logged out by it.
    if ((await other.get(app, '/checked')).$2 != 'user 1') {
      faults.add('the other device was logged out');
    }
    return faults;
  }
}

/// A browser.
final class _Browser {
  final Map<String, String> cookies = {};

  _Browser copy() => _Browser()..cookies.addAll(cookies);

  Future<(int, String)> get(Application app, String path) async {
    final response = await app.handle(
      Request.fake(
        path: path,
        headers: {
          'accept': 'application/json',
          'cookie': [
            for (final MapEntry(:key, :value) in cookies.entries) '$key=$value',
          ].join('; '),
        },
      ),
    );
    for (final line in response.headers.all('set-cookie')) {
      final pair = line.split(';').first;
      final cut = pair.indexOf('=');
      final (name, value) = (pair.substring(0, cut), pair.substring(cut + 1));
      value.isEmpty ? cookies.remove(name) : cookies[name] = value;
    }
    return (response.status, utf8.decode((response.body as BytesBody).bytes));
  }
}

/// Where one request waits while the password changes.
final class _Gate {
  _When? _at;
  Completer<void> _reached = Completer<void>();
  Completer<void> _opened = Completer<void>();

  Future<void> close(_When at) {
    _at = at;
    _reached = Completer<void>();
    _opened = Completer<void>();
    return _reached.future;
  }

  /// The one that waits is there; no other waits.
  void pass() => _at = null;

  void open() => _opened.complete();

  Future<void> wait(_When at) async {
    if (_at == at) {
      _at = null;
      _reached.complete();
      await _opened.future;
    }
  }
}

Application _app(
  String base,
  String compat,
  _Users users,
  _Sessions sessions,
  _Gate gate,
) => Application.configure(basePath: base)
    .withEnv({
      'APP_ENV': 'testing',
      'APP_KEY': 'base64:AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=',
      'COMPAT_LARAVEL_VERSION': compat,
      'DB_DATABASE': ':memory:',
      'SESSION_DRIVER': 'array',
    })
    .withLogLevel(LogLevel.emergency)
    .withSession(authenticateSessions: true)
    .withBindings(
      (container) =>
          container.make<SessionManager>().extend('array', (_) => sessions),
    )
    .withMigrations(const [_CreateUsers()])
    .withAuth((auth) => auth.session<_User>('web', users))
    .withRouting(
      then: [
        (router) {
          // Made once: what it takes is not what this is about.
          late final newHash = Hash.make('new');
          SessionGuard<_User> guard() =>
              Auth.guard('web') as SessionGuard<_User>;
          Future<Object?> page(Request request) async {
            final id = await guard().id();
            await gate.wait(_When.inRoute);
            return id == null ? 'guest' : 'user $id';
          }

          // One that reads the user again has the new password in its hands.
          Future<Object?> pageThatRefreshes(Request request) async {
            final body = await page(request);
            await (await guard().user())?.refresh();
            return body;
          }

          Future<Object?> login(Request request) async {
            await guard().login(
              (await _User.definition.query().find(1))!,
              remember: true,
            );
            return 'in';
          }

          const check = 'auth.session';
          for (final (path, action, middleware) in [
            ('/plain', page, ['session']),
            ('/plain-read', page, ['session.read']),
            ('/checked', pageThatRefreshes, ['session', check]),
            ('/checked-read', page, ['session.read', check]),
            ('/auth-first', page, ['session', 'auth:web', check]),
            ('/auth-first-read', page, ['session.read', 'auth:web', check]),
            ('/login', login, ['session', check]),
            ('/login-plain', login, ['session']),
            (
              '/save',
              (Request request) async {
                final user = (await guard().user())!
                  ..setAttr('password', await newHash);
                await user.save();
                return 'changed';
              },
              ['session', check],
            ),
            (
              '/others',
              (Request request) async {
                await guard().logoutOtherDevices('secret');
                return 'changed';
              },
              ['session', check],
            ),
          ]) {
            router.get(path, action).middleware(middleware);
          }
        },
      ],
    )
    .create();

/// Users that can wait, or be out of reach.
final class _Users implements UserProvider<_User> {
  _Users(this._gate);

  final _Gate _gate;
  final _users = ModelUserProvider<_User>(_User.definition);

  bool down = false;

  Future<_User?> _read(Future<_User?> Function() read) async {
    if (down) {
      throw const SocketException('refused');
    }
    final user = await read();
    await _gate.wait(_When.asUserIsRead);
    return user;
  }

  @override
  Future<_User?> retrieveById(Object id) =>
      _read(() => _users.retrieveById(id));

  @override
  Future<_User?> retrieveByToken(Object id, String token) =>
      _read(() => _users.retrieveByToken(id, token));

  @override
  Future<bool> validateCredentials(_User user, Map<String, Object?> given) =>
      _users.validateCredentials(user, given);

  @override
  Future<void> updateRememberToken(_User user, String token) =>
      _users.updateRememberToken(user, token);

  @override
  Future<void> rehashPasswordIfRequired(
    _User user,
    Map<String, Object?> credentials, {
    bool force = false,
  }) => _users.rehashPasswordIfRequired(user, credentials, force: force);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Sessions in memory that can be out of reach.
final class _Sessions implements ReplacingSessionHandler {
  Map<String, String> _payloads = {};

  Map<String, String> get payloads => {..._payloads};
  set payloads(Map<String, String> payloads) => _payloads = {...payloads};

  bool down = false;

  Map<String, String> get _store => down
      ? throw ServiceUnavailableHttpException('The sessions are gone')
      : _payloads;

  @override
  Future<String?> read(String id) async => _store[id];

  @override
  Future<void> write(String id, String payload, {Request? request}) async =>
      _store[id] = payload;

  @override
  Future<bool> replace(String id, String payload, {Request? request}) async {
    if (!_store.containsKey(id)) {
      return false;
    }
    _store[id] = payload;
    return true;
  }

  @override
  Future<void> destroy(String id) => remove(id);

  @override
  Future<bool> remove(String id) async => _store.remove(id) != null;

  @override
  Future<void> gc(Duration lifetime) async {}
}

final class _User extends Model with AuthenticatableModel {
  static final ModelDefinition<_User> definition = ModelDefinition<_User>(
    table: 'users',
    factory: _User.new,
  );

  @override
  ModelDefinition<_User> get modelDefinition => definition;
}

final class _CreateUsers extends Migration {
  const _CreateUsers();

  @override
  String get name => '2026_01_01_000000_create_users';

  @override
  Future<void> up(SchemaBuilder schema) => schema.create('users', (table) {
    table.id();
    table.string('name');
    table.string('password');
    table.string('remember_token').nullable();
    table.timestamps();
  });

  @override
  Future<void> down(SchemaBuilder schema) => schema.dropIfExists('users');
}
