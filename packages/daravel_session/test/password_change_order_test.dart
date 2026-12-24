import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_session/daravel_session.dart';
import 'package:test/test.dart';

import '../../daravel/test/support/temp_directory.dart';

/// Two requests with one session cookie behind `auth.session`, one of which
/// stores a new password, in every order their accesses to the sessions and
/// the users can come in (with three interruptions at most). Afterwards
/// neither the old session id nor what the other request was answered is
/// logged in.
void main() {
  const others = [
    '/put',
    '/regenerate',
    '/regenerate-destroy',
    '/logout',
    '/login-admin',
    '/refresh',
    '/poll',
  ];
  for (final writes in _Writes.values) {
    test('the sessions are written ${writes.how}', () async {
      final world = await _World.start(writes);
      for (final change in ['/save', '/others']) {
        for (final other in others) {
          // Of the orders in which the password was changed.
          var (changed, stayed) = (0, 0);
          await world.inEveryOrder(change, other, (mine, its) async {
            if (_text(mine) != 'changed') {
              return;
            }
            changed++;
            final reason = '$change beside $other';
            expect(await world.who(const []), 'nobody', reason: reason);
            expect(await world.who([its]), 'nobody', reason: reason);
            if (await world.who([mine]) == 'user 1') {
              stayed++;
            }
          });
          // Else the two above say nothing.
          expect(changed, greaterThan(20), reason: '$change beside $other');
          expect(stayed, isPositive, reason: '$change beside $other');
        }
      }
    });
  }

  test('a session without a password hash is served when the hash cannot be '
      'saved', () async {
    final world = await _World.start(_Writes.atOnce);
    final sessions = world.sessions;
    final id = sessions.held.keys.single;
    final without = (jsonDecode(sessions.held[id]!) as Map)
      ..remove('password_hash_web');
    sessions.held[id] = jsonEncode(without);
    sessions.readOnly = true;
    expect(await world.who(const []), 'user 1');
    expect(sessions.held[id], jsonEncode(without));
    sessions.readOnly = false;
    expect(await world.who(const []), 'user 1');
    expect(sessions.held[id], contains('password_hash_web'));
  });

  test('a session whose password hash has the form of another version is '
      'served when the new form cannot be saved', () async {
    final world = await _World.start(_Writes.atOnce);
    final sessions = world.sessions;
    final id = sessions.held.keys.single;
    // The bare hash, as with COMPAT_LARAVEL_VERSION up to 11.
    final session = (jsonDecode(sessions.held[id]!) as Map)
      ..['password_hash_web'] = 'old';
    final older = sessions.held[id] = jsonEncode(session);
    sessions.readOnly = true;
    expect(await world.who(const []), 'user 1');
    expect(sessions.held[id], older);
    // What a route changed is lost all the same, a new password above all.
    for (final change in ['/put', '/others', '/save']) {
      expect((await world.send(change)).status, 503, reason: change);
    }
    expect(sessions.held[id], older);
  });

  test('the new form of a password hash is saved', () async {
    final world = await _World.start(_Writes.atOnce);
    final sessions = world.sessions;
    final id = sessions.held.keys.single;
    final session = jsonDecode(sessions.held[id]!) as Map;
    final written = session['password_hash_web'];
    sessions.held[id] = jsonEncode(session..['password_hash_web'] = 'old');
    expect(await world.who(const []), 'user 1');
    expect(
      (jsonDecode(sessions.held[id]!) as Map)['password_hash_web'],
      written,
    );
  });
}

/// How the store replaces a session.
enum _Writes {
  atOnce('at once'),

  /// As a file that is written in place: a reader can meet it empty.
  inPlace('in place'),

  /// As a file, seen from another process: it can come between the look and
  /// the write.
  inTwoSteps('after a look');

  const _Writes(this.how);

  final String how;
}

final class _World {
  _World._(this._app, this.sessions);

  /// With a browser that is logged in.
  static Future<_World> start(_Writes writes) async {
    final base = Directory.systemTemp.createTempSync('daravel_password_order');
    addTearDown(() => deleteTempDirectory(base));
    final sessions = _Sessions(writes);
    final app = _application(base.path, sessions);
    await app.boot();
    addTearDown(app.shutdown);
    await app.run(() async {
      await App.make<Migrator>().run();
      await DB.table('users').insert({'id': 1, ..._user});
    });
    final world = _World._(app, sessions);
    world._cookies.addAll(_cookiesOf(await world.send('/login')));
    return world;
  }

  static const _user = {'password': 'old', 'remember_token': 'token'};

  final Application _app;
  final _Sessions sessions;
  final Map<String, String> _cookies = {};

  /// Sends [path] with the cookies of the login, and those of [answers] since.
  Future<Response> send(String path, [List<Response> answers = const []]) =>
      _app.handle(
        Request.fake(
          path: path,
          headers: {
            'accept': 'application/json',
            'cookie': [
              for (final MapEntry(:key, :value) in {
                ..._cookies,
                for (final answer in answers) ..._cookiesOf(answer),
              }.entries)
                '$key=$value',
            ].join('; '),
          },
        ),
      );

  /// Whom a browser is logged in as that got [answers]. Any other failure than
  /// a `401` is not `nobody`: it says nothing about the login.
  Future<String> who(List<Response> answers) async {
    final response = await send('/who', answers);
    return switch (response.status) {
      200 => _text(response),
      401 => 'nobody',
      final status => 'status $status',
    };
  }

  /// Runs [change] and [other] in each order, from the same start, and
  /// [check] after each with their answers.
  Future<void> inEveryOrder(
    String change,
    String other,
    Future<void> Function(Response change, Response other) check,
  ) async {
    final start = {...sessions.held};
    // At every step: which of how many went on.
    final choices = <(int, int)>[];
    do {
      sessions.held = {...start};
      await _app.run(() => DB.table('users').where('id', 1).update(_user));
      final requests = [_Steps(), _Steps()];
      final answers = [
        for (final (i, path) in [change, other].indexed)
          requests[i].run(() => send(path)),
      ];
      _Steps? last;
      var left = 3;
      for (var step = 0; ; step++) {
        for (final request in requests) {
          await request.settled;
        }
        final open = [
          for (final request in requests)
            if (!request.ended) request,
        ];
        if (open.isEmpty) {
          break;
        }
        final goesOn = open.contains(last);
        if (goesOn && left == 0) {
          open.removeWhere((request) => request != last);
        }
        if (step == choices.length) {
          choices.add((0, open.length));
        }
        final next = open[choices[step].$1];
        if (goesOn && next != last) {
          left--;
        }
        (last = next).step();
      }
      await check(await answers[0], await answers[1]);
      while (choices.isNotEmpty && choices.last.$1 == choices.last.$2 - 1) {
        choices.removeLast();
      }
      if (choices.isNotEmpty) {
        final (choice, of) = choices.removeLast();
        choices.add((choice + 1, of));
      }
    } while (choices.isNotEmpty);
    sessions.held = start;
  }
}

/// A request that waits before each access to a store ([wait]).
final class _Steps {
  bool ended = false;
  Completer<void> _gate = Completer();
  Completer<void> _settled = Completer();

  /// Completes when it waits for its next [step], or has ended.
  Future<void> get settled => _settled.future;

  Future<Response> run(Future<Response> Function() request) => runZoned(
    () => request().whenComplete(() {
      ended = true;
      _settled.complete();
    }),
    zoneValues: {_Steps: this},
  );

  void step() {
    final gate = _gate;
    _gate = Completer();
    _settled = Completer();
    gate.complete();
  }

  static Future<void> wait() async {
    if (Zone.current[_Steps] case final _Steps request) {
      request._settled.complete();
      await request._gate.future;
    }
  }
}

final class _Sessions implements ReplacingSessionHandler {
  _Sessions(this._writes);

  final _Writes _writes;
  Map<String, String> held = {};

  /// Whether every write fails.
  bool readOnly = false;

  Future<void> _change() async {
    await _Steps.wait();
    if (readOnly) {
      throw const ServiceUnavailableHttpException();
    }
  }

  @override
  Future<String?> read(String id) async {
    await _Steps.wait();
    return held[id];
  }

  @override
  Future<void> write(String id, String payload, {Request? request}) async {
    await _change();
    held[id] = payload;
  }

  @override
  Future<bool> replace(String id, String payload, {Request? request}) async {
    await _change();
    if (!held.containsKey(id)) {
      return false;
    }
    switch (_writes) {
      case _Writes.atOnce:
        held[id] = payload;
      case _Writes.inPlace:
        held[id] = '';
        await _Steps.wait();
        // Else the file is deleted, and the rest goes nowhere.
        if (held.containsKey(id)) {
          held[id] = payload;
        }
      case _Writes.inTwoSteps:
        await _Steps.wait();
        held[id] = payload;
    }
    return true;
  }

  @override
  Future<void> destroy(String id) => remove(id);

  @override
  Future<bool> remove(String id) async {
    await _change();
    return held.remove(id) != null;
  }

  @override
  Future<void> gc(Duration lifetime) async {}
}

String _text(Response response) =>
    utf8.decode((response.body as BytesBody).bytes);

Map<String, String> _cookiesOf(Response response) => {
  for (final line in response.headers.all('set-cookie'))
    line.substring(0, line.indexOf('=')): line
        .substring(line.indexOf('=') + 1)
        .split(';')
        .first,
};

Application _application(String base, _Sessions sessions) =>
    Application.configure(basePath: base)
        .withEnv({
          'APP_ENV': 'testing',
          'APP_KEY': 'base64:AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=',
          'DB_DATABASE': ':memory:',
          'SESSION_DRIVER': 'array',
          'SESSION_SERIALIZATION': 'json',
        })
        .withLogLevel(LogLevel.emergency)
        .withSession(authenticateSessions: true)
        .withBindings(
          (container) =>
              container.make<SessionManager>().extend('array', (_) => sessions),
        )
        .withMigrations(const [_CreateUsers()])
        .withAuth(
          (auth) => auth
            ..session<_User>('web', _Users())
            ..session<_User>('admin', _Users()),
        )
        .withRouting(then: [_routes])
        .create();

void _routes(Router router) {
  SessionGuard<_User> guard([String name = 'web']) =>
      Auth.guard(name) as SessionGuard<_User>;
  Future<void> login(String name) async =>
      guard(name).login((await _User.definition.query().find(1))!);

  for (final MapEntry(key: path, value: action)
      in <String, Future<Object?> Function(Request)>{
        '/login': (_) async {
          await login('web');
          return 'in';
        },
        '/who': (_) async => switch (await guard().id()) {
          null => 'nobody',
          final id => 'user $id',
        },
        '/save': (_) async {
          final user = await guard().user();
          if (user == null) {
            return 'guest';
          }
          user.setAttr('password', 'new');
          await _Steps.wait();
          await user.save();
          return 'changed';
        },
        '/others': (_) async {
          if (await guard().user() == null) {
            return 'guest';
          }
          await guard().logoutOtherDevices('any');
          return 'changed';
        },
        '/put': (request) async {
          request.session.put('cart', 1);
          return 'put';
        },
        '/regenerate': (request) async {
          await request.session.regenerate();
          return 'new id';
        },
        '/regenerate-destroy': (request) async {
          await request.session.regenerate(destroy: true);
          return 'new id';
        },
        '/logout': (request) async {
          await guard().logout();
          await request.session.invalidate();
          return 'out';
        },
        '/login-admin': (_) async {
          await login('admin');
          return 'in';
        },
        '/refresh': (_) async {
          final user = await guard().user();
          await _Steps.wait();
          await user?.refresh();
          return 'read again';
        },
      }.entries) {
    router.get(path, action).middleware(['session', 'auth.session']);
  }
  router.get('/poll', (_) async => 'poll ${await guard().id()}').middleware([
    'session.read',
    'auth.session',
  ]);
}

/// Users whose every access is a step. Any password is theirs: hashing it
/// would take most of the time.
final class _Users implements UserProvider<_User> {
  final _users = ModelUserProvider<_User>(_User.definition);

  @override
  Future<_User?> retrieveById(Object id) async {
    await _Steps.wait();
    return _users.retrieveById(id);
  }

  @override
  Future<_User?> retrieveByToken(Object id, String token) async {
    await _Steps.wait();
    return _users.retrieveByToken(id, token);
  }

  @override
  Future<bool> validateCredentials(
    _User user,
    Map<String, Object?> credentials,
  ) async => true;

  @override
  Future<void> updateRememberToken(_User user, String token) async {
    await _Steps.wait();
    await _users.updateRememberToken(user, token);
  }

  @override
  Future<void> rehashPasswordIfRequired(
    _User user,
    Map<String, Object?> credentials, {
    bool force = false,
  }) async {
    user.setAttr('password', 'hashed again');
    await _Steps.wait();
    await user.save();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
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
    table.string('password');
    table.string('remember_token').nullable();
    table.timestamps();
  });

  @override
  Future<void> down(SchemaBuilder schema) => schema.dropIfExists('users');
}
