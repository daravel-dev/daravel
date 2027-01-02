// The Daravel side of bench/interop/laravel_tables.sh: one step per run, on
// the SQLite database a Laravel 8 to 13 application uses too. The settings
// (APP_KEY, DB_*, QUEUE_CONNECTION, CACHE_*) come from the environment.
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:dartisan_cli/dartisan_cli.dart';

final class User extends Model with AuthenticatableModel {
  static final ModelDefinition<User> definition = ModelDefinition<User>(
    table: 'users',
    factory: User.new,
    morphClass: r'App\Models\User',
  );

  @override
  ModelDefinition<User> get modelDefinition => User.definition;
}

/// The Laravel side's `TablesNote`.
final class Note extends Model {
  static final ModelDefinition<Note> definition = ModelDefinition<Note>(
    table: 'notes',
    factory: Note.new,
    softDeletes: true,
    guarded: const [],
    casts: {
      'secret': Cast.encrypted,
      'secrets': Cast.encryptedJson,
      'options': Cast.json,
      'done': Cast.boolean,
      'price': Cast.decimalString(2),
      'due_at': Cast.dateTime,
      'day': Cast.date,
    },
  );

  @override
  ModelDefinition<Note> get modelDefinition => Note.definition;
}

enum Level { low, high }

/// The Laravel side's `TablesVisit`, for the zone it is asked with.
final class Visit extends Model {
  static late final String zone;
  static final ModelDefinition<Visit> definition = ModelDefinition<Visit>(
    table: 'visits',
    factory: Visit.new,
    timestamps: false,
    guarded: const [],
    casts: {
      'at': Cast.dateTimeIn(zone),
      'day': Cast.dateIn(zone),
      'level': Cast.enumeration(Level.values),
    },
  );

  @override
  ModelDefinition<Visit> get modelDefinition => Visit.definition;
}

/// Fails until the table `runs` has a row of the side `mended`.
final class TablesJob extends Job {
  TablesJob(this.n, {this.fails = false});

  factory TablesJob.fromJson(Map<String, Object?> json) => TablesJob(
    (json['n']! as num).toInt(),
    fails: json['fails'] as bool? ?? false,
  );

  final int n;
  final bool fails;

  @override
  String get jobName => 'tables';

  @override
  Map<String, Object?> toJson() => {'n': n, 'fails': fails};

  @override
  Future<void> handle(JobContext context) async {
    if (fails && !await DB.table('runs').where('side', 'mended').exists()) {
      throw StateError("Daravel's job $n failed: é");
    }
    await DB.table('runs').insert({'side': 'daravel', 'n': n});
  }
}

/// A job without data: its `data` is an empty JSON object.
final class EmptyJob extends Job {
  EmptyJob();

  @override
  String get jobName => 'empty';

  @override
  Map<String, Object?> toJson() => const {};

  @override
  Future<void> handle(JobContext context) =>
      TablesJob(0, fails: true).handle(context);
}

final class TablesNotification extends Notification {
  const TablesNotification(this.data);

  final Map<String, Object?> data;

  @override
  List<String> via(Object notifiable) => const ['database'];

  @override
  Map<String, Object?> toArray(Object notifiable) => data;

  @override
  String databaseType(Object notifiable) => 'TablesNotificationOfDaravel';
}

/// A table of this application's own, beside Laravel's.
final class CreatePagesTable extends Migration {
  const CreatePagesTable();

  @override
  String get name => '2026_01_02_000000_create_pages_table';

  @override
  Future<void> up(SchemaBuilder schema) async {
    await schema.create('pages', (table) {
      table.id();
      table.dateTime('day').nullable();
    });
    for (var id = 1; id <= 5; id++) {
      await DB.table('pages').insert({
        'id': id,
        'day': '2026-01-0${id < 4 ? 2 : 1} 03:04:05',
      });
    }
  }

  @override
  Future<void> down(SchemaBuilder schema) => schema.dropIfExists('pages');
}

Application createApp() => Application.configure(basePath: '/shared/daravel')
    .withLogLevel(LogLevel.critical)
    .withMigrations(const [
      CreateCacheTable(),
      CreateJobsTable(),
      CreateNotificationsTable(),
      CreatePersonalAccessTokensTable(),
      CreatePagesTable(),
    ])
    .withAuth(
      (auth) => auth.token<User>(
        'sanctum',
        ModelUserProvider<User>(
          User.definition,
          morphClass: r'App\Models\User',
        ),
      ),
    )
    .withJobs([
      JobDefinition('tables', TablesJob.fromJson),
      JobDefinition('empty', (_) => EmptyJob()),
    ])
    .withRouting(
      web: (router) {
        router
            .get(
              '/signed/{name}',
              (request) =>
                  router.signer!.verify(request.uri) ? 'valid' : 'invalid',
            )
            .name('signed');
        router
            .get('/whoami', (_) async {
              final guard = Auth.tokenGuard('sanctum');
              return {
                'user': (await guard.user())?.authIdentifier,
                'can': await guard.tokenCan('posts:read'),
                'cannot': await guard.tokenCan('posts:write'),
              };
            })
            .middleware(['auth:sanctum']);
        router.get('/open', (_) => 'open');
        router.get('/free/{page}', (_) => 'free');
      },
    )
    .create();

Future<void> main(List<String> args) async {
  if (args.first == 'dartisan') {
    final code = await DartisanRunner(createApp).execute(args.skip(1).toList());
    stdout.writeln(' exit=$code');
    exitCode = code;
    return;
  }
  final app = createApp();
  await app.boot();
  final out = await app.run(() => _step(app, args));
  await app.shutdown();
  stdout.writeln(out is String ? out : jsonEncode(out));
}

Future<Object?> _step(Application app, List<String> args) async {
  Future<User> user() async => (await User.definition.query().find(7))!;
  Future<Note?> note({bool trashed = false}) {
    final query = Note.definition.query().where('title', args[1]);
    return (trashed ? query.onlyTrashed() : query).first();
  }

  switch (args.first) {
    case 'push': // <n> [seconds it waits]
      await Queue.dispatch(TablesJob(int.parse(args[1])))
          .delay(Duration(seconds: args.length > 2 ? int.parse(args[2]) : 0));
      return 'pushed';
    case 'push-failing': // <n>
      await Queue.dispatch(TablesJob(int.parse(args[1]), fails: true));
      return 'pushed';
    case 'push-empty':
      await Queue.dispatch(EmptyJob());
      return 'pushed';
    case 'token-write':
      final issued = await Auth.tokenGuard('sanctum')
          .issue(await user(), 'tablet', abilities: const ['posts:read']);
      return {'plain': issued.plainTextToken};
    case 'token-read': // <plain token>
      final response = await TestClient(app)
          .get('/whoami', headers: {'authorization': 'Bearer ${args[1]}'});
      return response.body;
    case 'lock': // <seconds>
      final lock = Cache.lock(
        'report',
        ttl: Duration(seconds: int.parse(args[1])),
      );
      return {'got': await lock.acquire(), 'owner': lock.owner};
    case 'unlock': // <owner>
      return {
        'released': await Cache.store().store.releaseLock(
          '${Cache.store().prefix}report',
          args[1],
        ),
      };
    case 'cache-get':
      return {'visits': await Cache.get<Object?>('visits')};
    case 'notify':
      final ana = await user();
      await ana.notify(
        const TablesNotification({'from': 'Daravel', 'n': 1.5, 'text': 'é/'}),
      );
      await ana.notify(const TablesNotification({}));
      return 'sent';
    case 'notifications': // [read]: and marks them read.
      final ana = await user();
      final all = await ana.notifications(unreadOnly: true);
      if (args.length > 1) {
        await App.make<NotificationManager>().markAsRead(ana);
      }
      return [
        for (final one in all)
          {'type': one.type, 'data': one.data, 'read': one.read},
      ];
    case 'sign': // <seconds until it expires, or 0>
      return App.make<Router>().signedUrl(
        'signed',
        params: {'name': 'a b'},
        query: {
          'q': 'é & +',
          'list': ['x', 'y z'],
        },
        expires: args[1] == '0' ? null : Duration(seconds: int.parse(args[1])),
        absolute: false,
      );
    case 'request': // <uri> [cookie]
      final response = await TestClient(app).get(
        args[1],
        headers: {
          'accept': 'application/json',
          if (args.length > 2) 'cookie': args[2],
        },
      );
      return {
        'status': response.status,
        'retry': response.headers['retry-after'],
        'refresh': response.headers['refresh'],
        'cookies': [
          for (final line in response.headers.all('set-cookie'))
            line.split(';').first,
        ].join('; '),
        'body': response.body,
      };
    case 'note-write':
      final written = Note()
        ..forceFill({
          'title': 'D',
          'secret': 'rahasia é',
          'secrets': {
            'a': 1,
            'b': ['c'],
          },
          'options': {'x': null, 'y': 'é/'},
          'done': true,
          'price': '12.5',
          'due_at': DateTime.utc(2026, 3, 1, 8, 9, 10),
          'day': DateTime.utc(2026, 3, 2),
        });
      await written.save();
      final gone = Note()..forceFill({'title': 'D deleted'});
      await gone.save();
      await gone.delete();
      return {'id': written.key};
    case 'note-read': // <title>
      return (await note())?.toJson()
        ?..remove('id')
        ..remove('created_at')
        ..remove('updated_at');
    case 'note-restore': // <title>
      return {'restored': await (await note(trashed: true))?.restore()};
    case 'visits': // <Laravel's app.timezone> <side> [times, to write them]
      Visit.zone = args[1];
      for (final time in args.length > 3 ? args[3].split(',') : const []) {
        final at = DateTime.parse('$time');
        final visit = Visit()
          ..forceFill({
            'side': args[2],
            'at': at,
            'day': at,
            'level': Level.high,
          });
        await visit.save();
      }
      final visits = await Visit.definition
          .query()
          .select(['at', 'day', 'level'])
          .where('side', args[2])
          .orderBy('id')
          .get();
      return [for (final visit in visits) visit.toJson()];
    case 'page': // [cursor]
      final page = await DB
          .table('pages')
          .orderBy('day', 'desc')
          .orderBy('id')
          .cursorPaginate(
            perPage: 2,
            cursor: args.length > 1 ? Cursor.decode(args[1]) : null,
          );
      return {
        'ids': [for (final row in page.items) row['id']],
        'next': page.nextCursor?.encode(),
        'previous': page.previousCursor?.encode(),
      };
    default:
      throw ArgumentError(args.first);
  }
}
