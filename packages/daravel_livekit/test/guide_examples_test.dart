// The regions between `// #region name` and `// #endregion name` are copied
// into docs/guide/livekit.md by `dart run tool/docs/generate.dart`: they
// compile and run here, so the guide never shows code that does not work.
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:daravel/daravel.dart';
import 'package:daravel_livekit/daravel_livekit.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

const _key = 'devkey';
const _secret = 'a-livekit-secret-of-thirty-two-bytes';

final class User extends Model with AuthenticatableModel {
  static final ModelDefinition<User> definition = ModelDefinition<User>(
    table: 'users',
    factory: User.new,
    fillable: ['uuid', 'name', 'is_teacher'],
    casts: {'is_teacher': Cast.boolean},
  );

  @override
  ModelDefinition<User> get modelDefinition => User.definition;

  static Future<User> create(Map<String, Object?> attributes) =>
      definition.query().create(attributes);

  int get id => getAttr('id');
  String get uuid => getAttr('uuid');
  String get name => getAttr('name');
  bool get isTeacher => getAttr('is_teacher');
}

final class Meeting extends Model {
  static final ModelDefinition<Meeting> definition = ModelDefinition<Meeting>(
    table: 'meetings',
    factory: Meeting.new,
    fillable: ['livekit_room_name', 'status'],
  );

  @override
  ModelDefinition<Meeting> get modelDefinition => Meeting.definition;

  static ModelQuery<Meeting> query() => definition.query();
  static Future<Meeting> create(Map<String, Object?> attributes) =>
      query().create(attributes);
  static ModelQuery<Meeting> where(
    Object column, [
    Object? operatorOrValue = QueryBuilder.absent,
    Object? value = QueryBuilder.absent,
  ]) => query().where(column, operatorOrValue, value);

  static const cols = (
    id: ModelColumn<Meeting, int>('id'),
    livekitRoomName: ModelColumn<Meeting, String>('livekit_room_name'),
    status: ModelColumn<Meeting, String>('status'),
  );
}

// #region livekit-token
// routes/api.dart
void classRoutes(Router router) {
  router.post('/classes/{id}/join', (request) async {
    final user = await request.user<User>() ?? abort(401);
    final token = await Livekit.token(
      identity: user.uuid,
      name: user.name,
      ttl: 2.hours,
      video: VideoGrant(
        roomJoin: true,
        room: 'class-7a',
        roomAdmin: user.isTeacher,
      ),
    ).toJwt();
    return {'token': token, 'url': Livekit.config.url};
  });
}
// #endregion livekit-token

Future<List<LivekitParticipant>> manageRooms() async {
  // #region livekit-rooms
  final rooms = Livekit.rooms;

  if ((await rooms.listRooms(['class-7a'])).isEmpty) {
    await rooms.createRoom(
      'class-7a',
      maxParticipants: 40,
      metadata: '{"subject":"math"}',
    );
  }
  final present = await rooms.listParticipants('class-7a');
  await rooms.updateParticipant(
    'class-7a',
    'student-9',
    metadata: '{"hand":true}',
  );
  await rooms.removeParticipant('class-7a', 'student-9');
  await rooms.sendData(
    'class-7a',
    utf8.encode('{"type":"quiz"}'),
    topic: 'lk-chat',
  );
  await rooms.deleteRoom('class-7a');
  // #endregion livekit-rooms
  return present;
}

// #region livekit-webhook
// routes/api.dart
void webhookRoutes(Router router) {
  router.post('/livekit/webhook', (request) async {
    final event = await Livekit.webhook(request);
    final room = event.room;
    if (event.event == 'room_finished' && room != null) {
      await Meeting.where(Meeting.cols.livekitRoomName.eq(room.name))
          .update({'status': 'FINISHED'});
    }
    return Response.noContent();
  });
}
// #endregion livekit-webhook

final class CreateTables extends Migration {
  const CreateTables();

  @override
  String get name => '2026_01_01_000000_create_test_tables';

  @override
  Future<void> up(SchemaBuilder schema) async {
    await schema.create('users', (table) {
      table.id();
      table.string('uuid');
      table.string('name');
      table.boolean('is_teacher').defaultTo(false);
      table.timestamps();
    });
    await schema.create('meetings', (table) {
      table.id();
      table.string('livekit_room_name');
      table.string('status');
      table.timestamps();
    });
  }

  @override
  Future<void> down(SchemaBuilder schema) async {
    await schema.dropIfExists('meetings');
    await schema.dropIfExists('users');
  }
}

void main() {
  late Directory dir;
  late Application app;
  late TestClient client;

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('daravel_livekit_guide_');
    app = Application.configure(basePath: dir.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': '${dir.path}/app.sqlite',
          'LIVEKIT_URL': 'https://livekit.example.test',
          'LIVEKIT_API_KEY': _key,
          'LIVEKIT_API_SECRET': _secret,
        })
        .withLogLevel(LogLevel.critical)
        .withLivekit()
        .withMigrations(const [CreateTables()])
        .withAuth(
          (auth) => auth.register(
            'token',
            ClosureGuard<User>(
              name: 'token',
              resolver: (request) async {
                final token = request.bearerToken();
                return token == null
                    ? null
                    : User.definition.query().find(int.parse(token));
              },
            ),
          ),
        )
        .withRouting(
          apiPrefix: '',
          api: (router) {
            classRoutes(router);
            webhookRoutes(router);
          },
        )
        .create();
    await app.boot();
    await app.run(() => App.make<Migrator>().run());
    client = TestClient(app);
  });

  tearDown(() async {
    await app.shutdown();
    dir.deleteSync(recursive: true);
  });

  test('a signed-in user gets a token for the class; a guest a 401', () async {
    final teacher = await app.run(
      () => User.create({'uuid': 'u-1', 'name': 'Bu Sari', 'is_teacher': true}),
    );
    final response = await client
        .withToken('${teacher.id}')
        .post('/classes/7/join');
    response
      ..assertOk()
      ..assertJsonPath('url', 'https://livekit.example.test');
    final claims = await LivekitToken.verify(
      response.jsonMap['token']! as String,
      apiKey: _key,
      apiSecret: _secret,
    );
    expect(claims.identity, 'u-1');
    expect(claims.name, 'Bu Sari');
    expect(claims.claims['video'], {
      'roomJoin': true,
      'room': 'class-7a',
      'roomAdmin': true,
    });
    expect(
      (claims.claims['exp']! as int) - (claims.claims['nbf']! as int),
      2.hours.inSeconds,
    );

    (await client.post('/classes/7/join')).assertUnauthorized();
  });

  test('the room calls go through the application\'s HTTP client', () async {
    await app.run(() async {
      final fake = Http.fake({
        '*/ListParticipants': Http.response({
          'participants': [
            {'sid': 'PA_1', 'identity': 'student-9'},
          ],
        }),
        '*/UpdateParticipant': Http.response({'identity': 'student-9'}),
        '*/CreateRoom': Http.response({'name': 'class-7a'}),
        '*': Http.response(<String, Object?>{}),
      });
      final present = await manageRooms();
      expect([for (final p in present) p.identity], ['student-9']);
      expect(
        [for (final r in fake.recorded) r.url.pathSegments.last],
        [
          'ListRooms',
          'CreateRoom',
          'ListParticipants',
          'UpdateParticipant',
          'RemoveParticipant',
          'SendData',
          'DeleteRoom',
        ],
      );
      expect(fake.recorded[1].data(), {
        'name': 'class-7a',
        'max_participants': 40,
        'metadata': '{"subject":"math"}',
      });
    });
  });

  group('the webhook', () {
    Future<TestResponse> deliver(String body, {String? token}) async {
      final signed =
          token ??
          await LivekitToken(
            apiKey: _key,
            apiSecret: _secret,
            ttl: 5.minutes,
            sha256: base64.encode(sha256.convert(utf8.encode(body)).bytes),
          ).toJwt();
      return client.send(
        'POST',
        '/livekit/webhook',
        body: body,
        headers: {
          'authorization': 'Bearer $signed',
          'content-type': 'application/json',
        },
      );
    }

    String event(String id, String name) => jsonEncode({
      'event': name,
      'id': id,
      'createdAt': '${Clock.now().millisecondsSinceEpoch ~/ 1000}',
      'room': {'sid': 'RM_1', 'name': 'class-7a'},
    });

    Future<List<String>> statuses() => app.run(() async {
      final meetings = await Meeting.query().orderBy(Meeting.cols.id).get();
      return [for (final m in meetings) m.getAttr<String>('status')];
    });

    setUp(
      () => app.run(() async {
        await Meeting.create({
          'livekit_room_name': 'class-7a',
          'status': 'LIVE',
        });
        await Meeting.create({
          'livekit_room_name': 'class-7b',
          'status': 'LIVE',
        });
      }),
    );

    test('room_finished marks the room\'s meeting finished', () async {
      (await deliver(event('EV_1', 'room_started'))).assertNoContent();
      expect(await statuses(), ['LIVE', 'LIVE']);
      (await deliver(event('EV_2', 'room_finished'))).assertNoContent();
      expect(await statuses(), ['FINISHED', 'LIVE']);
    });

    test(
      'an unsigned or tampered event is a 401 and changes nothing',
      () async {
        final body = event('EV_3', 'room_finished');
        final other = await LivekitToken(
          apiKey: _key,
          apiSecret: _secret,
          ttl: 5.minutes,
          sha256: base64.encode(sha256.convert(utf8.encode('{}')).bytes),
        ).toJwt();
        (await deliver(body, token: other)).assertUnauthorized();
        (await client.send(
          'POST',
          '/livekit/webhook',
          body: body,
          headers: {'content-type': 'application/json'},
        )).assertUnauthorized();
        expect(await statuses(), ['LIVE', 'LIVE']);
      },
    );
  });
}
