import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart' show sha256;
import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:daravel_native/daravel_native.dart';
import 'package:daravel_redis/daravel_redis.dart';
import 'package:daravel_session/daravel_session.dart';

/// The password of every seeded user.
const String stormPassword = 'storm-password';

/// How many users and notes the seed writes. Both tables stay as they are
/// under load: what the load writes goes to `entries` and `job_runs`, so a
/// longer storm does not make the reads slower.
const int userCount = 100, noteCount = 1000;

final class User extends Model with AuthenticatableModel {
  static final ModelDefinition<User> definition = ModelDefinition<User>(
    table: 'users',
    factory: User.new,
    fillable: ['name', 'email', 'password'],
    hidden: ['password'],
  );

  @override
  ModelDefinition<User> get modelDefinition => User.definition;
}

final class Note extends Model {
  static final ModelDefinition<Note> definition = ModelDefinition<Note>(
    table: 'notes',
    factory: Note.new,
    timestamps: false,
    relations: {
      'author': () =>
          BelongsTo<User>(() => User.definition, foreignKey: 'user_id'),
    },
  );

  @override
  ModelDefinition<Note> get modelDefinition => Note.definition;
}

final class CreateStormTables extends Migration {
  const CreateStormTables();

  @override
  String get name => '2026_12_23_000000_create_storm_tables';

  @override
  Future<void> up(SchemaBuilder schema) async {
    await schema.create('users', (t) {
      t.id();
      t.string('name');
      t.string('email').unique();
      t.string('password');
      t.timestamps();
    });
    await schema.create('notes', (t) {
      t.id();
      t.foreignId('user_id');
      t.string('title');
      t.string('body');
    });
    // `k` is the client's number of the write. The index is not unique on
    // purpose: a write that ran twice has to show, not to fail.
    await schema.create('entries', (t) {
      t.id();
      t.bigInteger('k').index();
      t.string('kind');
      t.string('body');
    });
    await schema.create('job_runs', (t) {
      t.id();
      t.bigInteger('k').index();
    });
  }

  @override
  Future<void> down(SchemaBuilder schema) async {
    for (final table in ['job_runs', 'entries', 'notes', 'users']) {
      await schema.dropIfExists(table);
    }
  }
}

final class RecordRun extends Job {
  const RecordRun(this.k);

  final int k;

  @override
  String get jobName => 'record-run';

  @override
  Map<String, Object?> toJson() => {'k': k};

  @override
  Future<void> handle(JobContext ctx) async {
    await DB.table('job_runs').insert({'k': k});
  }
}

/// The application of the storm: what a small product does, on every engine
/// (`DARAVEL_ENGINE`), with sessions, cache and rate limits in Redis and the
/// queue in the database.
Application createStormApp() =>
    Application.configure(basePath: Directory.current.path)
        .withNativeEngine()
        .withDatabaseDriver('mysql', MySqlDriver.fromConfig)
        .withDatabaseDriver('mariadb', MySqlDriver.fromConfig)
        .withMigrations(const [CreateStormTables(), CreateJobsTable()])
        .withJobs([
          JobDefinition('record-run', (json) => RecordRun(json['k']! as int)),
        ])
        .withRedis()
        .withSession(csrfExcept: const ['login'])
        .withAuth(
          (auth) => auth
            ..session<User>('web', ModelUserProvider<User>(User.definition))
            ..jwt<User>('jwt', ModelUserProvider<User>(User.definition)),
        )
        .withRateLimits(
          (limiter) => limiter.define(
            'storm',
            (request) => Limit.perMinute(1 << 30).by(request.ip),
          ),
        )
        .withMiddleware((middleware) {
          if (Platform.environment['STORM_PLANT'] case final names?) {
            middleware.use([Planted(names)]);
          }
        })
        .withRouting(health: '/up', apiPrefix: '/api', web: _web, api: _api)
        .create();

/// Faults that a soak has to find (`STORM_PLANT`, several with a comma): each
/// request leaves an entry in a `map` or a `listener` on a stream, every
/// thousandth leaves open one of the `files` or one of the `connections` of the
/// database, or a request takes a microsecond longer (`latency`) for each ten
/// before it.
final class Planted implements Middleware {
  Planted(String names) : _names = names.split(',').toSet();

  final Set<String> _names;
  final Map<int, int> _map = {};
  // ignore: close_sinks, it is there as long as the server
  final StreamController<int> _events = StreamController.broadcast();
  final List<Object> _open = [];
  int _requests = 0;

  @override
  Future<Response> handle(Request request, Next next) async {
    final number = _requests++;
    if (_names.contains('map')) {
      _map[number] = number;
    }
    if (_names.contains('listener')) {
      _events.stream.listen((_) {});
    }
    if (number % 1000 == 999) {
      if (_names.contains('files')) {
        _open.add(await File(Platform.resolvedExecutable).open());
      }
      if (_names.contains('connections')) {
        // PostgreSQL alone: its image lets everybody in from this address.
        final socket = await Socket.connect('127.0.0.1', 5432);
        const names = 'user\x00postgres\x00database\x00storm\x00\x00';
        socket.add([0, 0, 0, 8 + names.length, 0, 3, 0, 0, ...names.codeUnits]);
        _open.add(socket..listen((_) {}));
      }
    }
    if (_names.contains('latency')) {
      await Future<void>.delayed(Duration(microseconds: number ~/ 10));
    }
    return next(request);
  }
}

void _web(Router r) {
  r.post('/login', (req) async {
    final data = await req.validate({
      'email': 'required|email',
      'password': 'required|string',
    });
    final guard = Auth.guard('web') as SessionGuard<User>;
    return await guard.attempt(data.toMap())
        ? Response.noContent()
        : Response.json({'message': 'Invalid credentials.'}, status: 422);
  });
  r
      .get('/me', (_) async => _me(await Auth.user<User>(guard: 'web')))
      .middleware(const ['auth:web']);
}

void _api(Router r) {
  r.post('/login', (req) async {
    final data = await req.validate({
      'email': 'required|email',
      'password': 'required|string',
    });
    final user = await Auth.retrieveByCredentials<User>(
      data.toMap(),
      guard: 'jwt',
    );
    return user == null
        ? Response.json({'message': 'Invalid credentials.'}, status: 422)
        : {'token': await (Auth.guard('jwt') as JwtGuard<User>).issue(user)};
  });
  r.get(
    '/notes',
    (_) => Note.definition
        .query()
        .with_(const ['author'])
        .orderByDesc('id')
        .paginate(perPage: 50),
  );
  r.get(
    '/notes/{id}',
    (req) => Note.definition.query().findOrFail(req.param<int>('id')),
  );
  // For the slow readers: more than the socket buffers hold.
  final large = 'x' * (8 << 20);
  r.get('/large', (_) => Response.text(large));
  r.ws('/echo', (socket, _) => socket.listen(socket.add));
  r.group((r) {
    r.get('/me', (_) async => _me(await Auth.user<User>(guard: 'jwt')));
    r.post('/entries', (req) async {
      final data = await req.validate({
        'k': 'required|integer',
        'body': 'required|string|max:255',
      });
      await DB.transaction(
        () => DB.table('entries').insert({...data.toMap(), 'kind': 'note'}),
      );
      return Response.json({'k': data.toMap()['k']}, status: 201);
    });
    r.post('/uploads', (req) async {
      final file = (await req.file('file'))!;
      await DB.table('entries').insert({
        // The file's name carries the number of the write.
        'k': int.parse(file.clientName.split('.').first),
        'kind': 'upload',
        'body': '${sha256.convert(await file.bytes())}',
      });
      return Response.json({'ok': true}, status: 201);
    });
    r.post('/jobs', (req) async {
      final data = await req.validate({'k': 'required|integer'});
      await Queue.dispatch(RecordRun(data.toMap()['k']! as int));
      return Response.json({'queued': true}, status: 202);
    });
  }, middleware: const ['auth:jwt', 'throttle:storm']);
  // Scene 4: ends the isolate that took this request, as a crash would.
  if (Platform.environment['STORM_KILL_ROUTE'] == 'true') {
    r.post('/kill-isolate', (_) {
      Isolate.current.kill(priority: Isolate.immediate);
      return Completer<Object?>().future;
    });
  }
}

Map<String, Object?> _me(User? user) => {
  'id': user!['id'],
  'name': user['name'],
};

/// Creates the tables and the rows the reads need.
Future<void> seedStorm(Application app) => app.run(() async {
  await App.make<Migrator>().reset();
  await App.make<Migrator>().run();
  final password = await Hash.make(stormPassword, driver: .bcrypt);
  await DB.transaction(() async {
    for (var i = 1; i <= userCount; i++) {
      await DB.table('users').insert({
        'name': 'User $i',
        'email': 'user$i@storm.test',
        'password': password,
      });
    }
    for (var i = 1; i <= noteCount; i++) {
      await DB.table('notes').insert({
        'user_id': 1 + i % userCount,
        'title': 'Note $i',
        'body': 'The text of note $i, long enough to be a sentence. ' * 3,
      });
    }
  });
});
