import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart' as crypto;
import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import '../support/by_chance.dart';

/// Who a bearer token is, and how often somebody may ask, against a list of
/// tokens and windows that this file keeps itself: while tokens expire and go,
/// users leave and come back, and the clock moves by odd steps.
void main() {
  late Application app;

  setUpAll(() async {
    app = _application();
    await app.boot();
    await app.run(() async {
      await DB.statement('CREATE TABLE users (id INTEGER PRIMARY KEY, n TEXT)');
      await DB.statement(
        'CREATE TABLE admins (id INTEGER PRIMARY KEY, n TEXT)',
      );
      await const CreatePersonalAccessTokensTable().up(await Schema.builder());
    });
  });

  tearDown(Clock.restore);
  tearDownAll(() => app.shutdown());

  byChance(
    'a bearer token is the one in the table, as it is now',
    20,
    (r) => app.run(() => _Tokens(app, r).run()),
  );

  byChance(
    'a request is counted once in each of its limits',
    60,
    (r) => app.run(() => _limits(app, r)),
  );
}

final class _User extends Model with AuthenticatableModel {
  _User();

  static final ModelDefinition<_User> definition = ModelDefinition<_User>(
    table: 'users',
    factory: _User.new,
    timestamps: false,
  );

  @override
  ModelDefinition<_User> get modelDefinition => definition;
}

final class _Admin extends Model with AuthenticatableModel {
  _Admin();

  static final ModelDefinition<_Admin> definition = ModelDefinition<_Admin>(
    table: 'admins',
    factory: _Admin.new,
    timestamps: false,
  );

  @override
  ModelDefinition<_Admin> get modelDefinition => definition;
}

final _users = ModelUserProvider<_User>(_User.definition);
final _admins = ModelUserProvider<_Admin>(_Admin.definition);

/// What the limits of `throttle:a` and the others are for the case that runs.
final _limited = <String, List<Limit>>{};

/// The layers of `/0`, `/1` and so on, from the outside in.
const _layers = [
  ['a'], ['b'], ['a', 'b'], ['b', 'a', 'c'], ['3,1', 'a'], ['c', '3,1'], //
];

/// The guards of `/token`, `/staff` and so on.
const _guards = ['token', 'staff', 'brief', 'staff,token', 'brief,staff'];

Application _application() => Application.configure()
    .withEnv(const {
      'APP_ENV': 'testing',
      'LOG_CHANNEL': 'null',
      'DB_DATABASE': ':memory:',
    })
    .withAuth((auth) {
      auth
        ..token<_User>('token', _users)
        ..token<_Admin>('staff', _admins)
        ..register(
          'brief',
          TokenGuard<_User>(
            name: 'brief',
            provider: _users,
            expiration: const Duration(minutes: 30),
            lastUsedDebounce: Duration.zero,
          ),
        );
    })
    .withRateLimits((limits) {
      for (final name in ['a', 'b', 'c']) {
        limits.define(
          name,
          // At once, or later.
          (request) =>
              name == 'b' ? Future(() => _limited[name]) : _limited[name],
        );
      }
    })
    .withRouting(
      apiPrefix: '',
      api: (router) {
        for (final guards in _guards) {
          router
              .get('/$guards', (request) async {
                final user = await Auth.user<Authenticatable>();
                final guard = Auth.manager.guard();
                return {
                  'guard': guard.name,
                  'user': user?.authIdentifier,
                  'same': identical(user, await guard.user()),
                  'writes': await (guard as TokenGuard).tokenCan('write'),
                };
              })
              .middleware(['auth:$guards']);
        }
        for (final (i, layers) in _layers.indexed) {
          router.get('/$i', (_) => 'in').middleware([
            for (final layer in layers) 'throttle:$layer',
          ]);
        }
      },
    )
    .create();

typedef _Token = ({
  int id,
  String type,
  int owner,
  String secret,
  bool writes,
  DateTime? created,
  DateTime? expires,
});

final class _Tokens {
  _Tokens(this.app, this.r);

  final Application app;
  final Random r;
  final tokens = <int, _Token>{};
  final used = <int, DateTime?>{};
  final alive = {
    'users': {1, 2},
    'admins': {1},
  };
  final done = <String>[];
  DateTime now = DateTime.utc(2026, 5, 6, 7, 8, 9);

  Future<void> add(int id) async {
    DateTime? at(List<int?> minutes) => switch (oneOf(r, minutes)) {
      null => null,
      final minutes => now.add(Duration(minutes: minutes)),
    };
    final token = (
      id: id,
      type: oneOf(r, [
        _users.morphClass,
        _users.morphClass,
        _admins.morphClass,
      ]),
      owner: 1 + r.nextInt(3),
      secret: oneOf(r, ['secret$id', 'p|$id', 'x' * 40 + '$id']),
      writes: r.nextBool(),
      created: at([0, -10, -29, -31, null]),
      expires: at([null, null, 5, 60, -1]),
    );
    tokens[id] = token;
    used[id] = at([null, 0, -2]);
    await DB.table('personal_access_tokens').insert({
      'id': id,
      'tokenable_type': token.type,
      'tokenable_id': token.owner,
      'name': 'token $id',
      'token': '${crypto.sha256.convert(utf8.encode(token.secret))}',
      'abilities': token.writes
          ? oneOf(r, ['["*"]', '["read","write"]'])
          : oneOf(r, ['["read"]', '[]', null]),
      'last_used_at': used[id],
      'expires_at': token.expires,
      'created_at': token.created,
    });
    done.add('$now: $token');
  }

  /// Whom [guard] takes [bearer] for.
  _Token? owner(String guard, String bearer) {
    final bar = bearer.indexOf('|');
    final token = bar < 0
        ? tokens.values.where((token) => token.secret == bearer).firstOrNull
        : tokens[int.tryParse(bearer.substring(0, bar))];
    final isStaff = guard == 'staff';
    return token != null &&
            (bar < 0 || token.secret == bearer.substring(bar + 1)) &&
            token.type == (isStaff ? _admins : _users).morphClass &&
            (token.expires?.isAfter(now) ?? true) &&
            (guard != 'brief' ||
                (token.created == null ||
                    now.difference(token.created!).inMinutes < 30)) &&
            alive[isStaff ? 'admins' : 'users']!.contains(token.owner)
        ? token
        : null;
  }

  Future<void> ask() async {
    final guards = oneOf(r, _guards);
    final id = 1 + r.nextInt(5), secret = tokens[id]?.secret ?? 'gone';
    final bearer = switch (r.nextInt(8)) {
      0 when !secret.contains('|') => secret,
      1 => '$id|${secret}x',
      2 => '${id + 1}|$secret',
      _ => '$id|$secret',
    };
    done.add('$now: $guards asked for $bearer');
    Map<String, Object?>? wanted;
    for (final guard in guards.split(',')) {
      if (owner(guard, bearer) case final token?) {
        wanted = {
          'guard': guard,
          'user': token.owner,
          'same': true,
          'writes': token.writes,
        };
        final last = used[token.id];
        final debounce = Duration(minutes: guard == 'brief' ? 0 : 1);
        if (last == null || now.difference(last) >= debounce) {
          used[token.id] = now;
        }
        break;
      }
    }
    final response = await app.handle(
      Request.fake(
        path: '/$guards',
        headers: {
          'accept': 'application/json',
          'authorization': 'Bearer $bearer',
        },
      ),
    );
    final said = await response.bodyText();
    expect(response.status, wanted == null ? 401 : 200, reason: '$said\n$log');
    if (wanted != null) {
      expect(jsonDecode(said), wanted, reason: log);
    }
  }

  String get log => done.join('\n');

  Future<void> run() async {
    Clock.travelTo(now);
    await DB.table('personal_access_tokens').delete();
    for (final MapEntry(key: table, value: ids) in alive.entries) {
      await DB.table(table).delete();
      for (final id in ids) {
        await DB.table(table).insert({'id': id, 'n': '$id'});
      }
    }
    for (var id = 1; id <= 4; id++) {
      await add(id);
    }
    for (var i = 0; i < 25; i++) {
      switch (r.nextInt(8)) {
        case 0:
          now = now.add(Duration(seconds: oneOf(r, [1, 59, 60, 299, 1740])));
          Clock.travelTo(now);
        case 1:
          final id = 1 + r.nextInt(5);
          await DB.table('personal_access_tokens').where('id', id).delete();
          used.remove(id);
          if (tokens.remove(id) == null) await add(id);
        case 2:
          final table = oneOf(r, ['users', 'admins']), id = 1 + r.nextInt(2);
          final goes = alive[table]!.remove(id);
          done.add('$table $id ${goes ? 'goes' : 'comes'}');
          if (goes) {
            await DB.table(table).where('id', id).delete();
          } else {
            alive[table]!.add(id);
            await DB.table(table).insert({'id': id, 'n': '$id'});
          }
        default:
          await ask();
      }
      final rows = await DB.table('personal_access_tokens').orderBy('id').get();
      expect(
        {
          for (final row in rows)
            row['id']: parseDbDateTime(row['last_used_at']),
        },
        used,
        reason: log,
      );
    }
  }
}

Future<void> _limits(Application app, Random r) async {
  var now = DateTime.utc(2026, 5, 6, 7, 8, 9, 0, r.nextInt(1000));
  Clock.travelTo(now);
  await app.container.make<RateLimiter>().store.flush();
  final done = <String>[];
  // Without a key it is the address that is counted.
  final said = <String, List<(int max, int seconds, String? key)>>{};
  for (final name in ['a', 'b', 'c']) {
    said[name] = [
      for (var i = r.nextInt(4); i > 0; i--)
        (
          oneOf(r, [1, 2, 3, 100]),
          oneOf(r, [1, 60, 90]),
          oneOf(r, [null, 'k', 'k', 'm']),
        ),
    ];
    _limited[name] = [
      for (final (max, seconds, key) in said[name]!)
        key == null
            ? Limit.perSecond(max, seconds)
            : Limit.perSecond(max, seconds).by(key),
    ];
  }
  final windows = <String, (DateTime end, int count)>{};
  final route = r.nextInt(_layers.length);
  for (var i = 0; i < 20; i++) {
    if (r.nextInt(3) == 0) {
      now = now.add(
        Duration(
          microseconds: oneOf(r, [1, 999999, 1000000, 59999999, 60000000]),
        ),
      );
      Clock.travelTo(now);
    }
    final ip = oneOf(r, ['10.0.0.1', '10.0.0.1', '10.0.0.2']);
    done.add('$now: $ip');
    int? refused;
    (int, int)? told;
    for (final layer in _layers[route]) {
      final limits = said[layer] ?? [(3, 60, null)];
      (int, int)? least;
      for (final (max, seconds, key) in limits) {
        // Two of one name that count the same have a window each.
        final isAlone =
            limits.length == 1 ||
            key != null && limits.where((limit) => limit.$3 == key).length == 1;
        final window =
            '${said.containsKey(layer) ? layer : ''} ${key ?? ip} '
            '${isAlone ? '' : '$max in $seconds'}';
        var (end, count) = windows[window] ?? (now, 0);
        if (!now.isBefore(end)) {
          (end, count) = (now.add(Duration(seconds: seconds)), 0);
        }
        if (count >= max) {
          refused = (end.difference(now).inMicroseconds / 1000000).ceil();
          told ??= (max, 0);
          break;
        }
        windows[window] = (end, count + 1);
        final left = max - count - 1;
        if (least == null || left < least.$2) least = (max, left);
      }
      if (refused != null) break;
      // The outermost that has a limit tells its count.
      told ??= least;
    }
    final response = await app.handle(Request.fake(path: '/$route', ip: ip));
    String? header(String name) => response.headers.first(name);
    expect(
      [
        response.status,
        header('x-ratelimit-limit'),
        header('x-ratelimit-remaining'),
        header('retry-after'),
      ],
      [
        refused == null ? 200 : 429,
        told == null ? null : '${told.$1}',
        told == null ? null : '${told.$2}',
        refused == null ? null : '$refused',
      ],
      reason: '${_layers[route]} $said\n${done.join('\n')}',
    );
  }
}
