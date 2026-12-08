// The regions between `// #region name` and `// #endregion name` are copied
// into docs/guide/google.md and this package's README by
// `dart run tool/docs/generate.dart`: they compile and run here, so the
// guide never shows code that does not work.
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_google/daravel_google.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

final class User extends Model with AuthenticatableModel {
  static final ModelDefinition<User> definition = ModelDefinition<User>(
    table: 'users',
    factory: User.new,
    fillable: ['name', 'email', 'google_cred'],
  );

  @override
  ModelDefinition<User> get modelDefinition => User.definition;

  static Future<User> create(Map<String, Object?> attributes) =>
      definition.query().create(attributes);
  static Future<User> findOrFail(Object id) =>
      definition.query().findOrFail(id);

  int get id => getAttr('id');
  String get name => getAttr('name');
  String get email => getAttr('email');
  String? get googleCred => getAttr('google_cred');
  set googleCred(String? value) => setAttr('google_cred', value);
}

final class Meeting extends Model {
  static final ModelDefinition<Meeting> definition = ModelDefinition<Meeting>(
    table: 'meetings',
    factory: Meeting.new,
    fillable: ['name', 'description'],
  );

  @override
  ModelDefinition<Meeting> get modelDefinition => Meeting.definition;

  String get name => getAttr('name');
  String? get description => getAttr('description');
  String? get calendarEventId => getAttr('calendar_event_id');
  set calendarEventId(String? value) => setAttr('calendar_event_id', value);
  String? get meetUrl => getAttr('meet_url');
  set meetUrl(String? value) => setAttr('meet_url', value);
}

// #region google-oauth
// routes/web.dart
void googleRoutes(Router router) {
  router.get('/google/connect', (request) {
    final state = Str.random(40);
    // Keep `state` (in the user's record or a signed cookie) to check it
    // on return.
    return Response.redirect(
      Google.oauth
          .authorizationUrl(
            scopes: [
              GoogleScopes.openid,
              GoogleScopes.email,
              GoogleScopes.calendar,
            ],
            state: state,
          )
          .toString(),
    );
  });

  router.get('/google/callback', (request) async {
    final user = await request.user<User>() ?? abort(401);
    // Check the `state` query parameter against the one you kept first.
    final data = await request.validate({'code': Rules.required().string()});
    final token = await Google.oauth.exchangeCode(data.string('code'));
    user.googleCred = token.encode(); // google/apiclient's JSON
    await user.save();
    return Response.redirect('/meetings');
  });
}
// #endregion google-oauth

// #region google-calendar-for
/// The calendar of the signed-in user, refreshing their token when needed.
Future<GoogleCalendar> userCalendar(Request request) async {
  final user = await request.user<User>() ?? abort(401);
  final cred = user.googleCred;
  final token = cred == null ? null : GoogleToken.parse(cred);
  if (token == null || !token.hasScope(GoogleScopes.calendar)) {
    abort(409, 'Connect Google Calendar first.');
  }
  return Google.calendarFor(
    token,
    onRefresh: (fresh) async {
      user.googleCred = fresh.encode();
      await user.save();
    },
  );
}
// #endregion google-calendar-for

Future<void> scheduleMeeting(
  GoogleCalendar calendar,
  Meeting meeting,
  List<User> students,
) async {
  // #region google-event
  final event = await calendar.create(
    CalendarEvent(
      summary: meeting.name,
      description: meeting.description,
      start: EventTime(DateTime(2026, 10, 28, 7, 30)), // 07:30 in APP_TIMEZONE
      end: EventTime(DateTime(2026, 10, 28, 9)),
      attendees: [
        for (final student in students)
          EventAttendee(student.email, displayName: student.name),
      ],
      meet: true, // a new Google Meet link
    ),
  );
  meeting.calendarEventId = event.id;
  meeting.meetUrl = event.meetUrl;
  // #endregion google-event
  await meeting.save();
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
      table.string('email');
      table.text('google_cred').nullable();
      table.timestamps();
    });
    await schema.create('meetings', (table) {
      table.id();
      table.string('name');
      table.text('description').nullable();
      table.string('calendar_event_id').nullable();
      table.string('meet_url').nullable();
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
  late HttpFake google;

  final created = DateTime.utc(2026, 10, 27, 7);

  setUp(() async {
    Clock.fake(created);
    dir = Directory.systemTemp.createTempSync('daravel_google_guide_');
    app = Application.configure(basePath: dir.path)
        .withEnv({
          'APP_ENV': 'testing',
          'APP_TIMEZONE': 'Asia/Jakarta',
          'DB_DATABASE': '${dir.path}/app.sqlite',
          'GOOGLE_CLIENT_ID': 'id.apps.googleusercontent.com',
          'GOOGLE_CLIENT_SECRET': 'shh',
          'GOOGLE_REDIRECT_URI': 'https://app.test/google/callback',
        })
        .withLogLevel(LogLevel.critical)
        .withGoogle()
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
            googleRoutes(router);
            router.post('/meetings/{id}/schedule', (request) async {
              final calendar = await userCalendar(request);
              final meeting = await Meeting.definition.query().findOrFail(
                request.param<int>('id'),
              );
              final students = await User.definition.query().get();
              await scheduleMeeting(calendar, meeting, students.toList());
              return {'meet_url': meeting.meetUrl};
            });
          },
        )
        .create();
    await app.boot();
    await app.run(() => App.make<Migrator>().run());
    google = app.container.make<HttpClientFactory>().fake({
      GoogleOAuth.tokenEndpoint: Http.response({
        'access_token': 'ya29.fresh',
        'expires_in': 3599,
        'refresh_token': '1//refresh',
        'scope': 'openid ${GoogleScopes.email} ${GoogleScopes.calendar}',
        'token_type': 'Bearer',
      }),
      '*/calendars/primary/events*': Http.response({
        'id': 'evt1',
        'conferenceData': {
          'entryPoints': [
            {'entryPointType': 'video', 'uri': 'https://meet.google.com/abc'},
          ],
        },
      }),
    });
    client = TestClient(app);
  });

  tearDown(() async {
    Clock.restore();
    await app.shutdown();
    dir.deleteSync(recursive: true);
  });

  Future<User> user([String? cred]) => app.run(
    () => User.create({
      'name': 'Bu Sari',
      'email': 'sari@example.test',
      'google_cred': cred,
    }),
  );

  test('connect redirects to the consent page with offline access', () async {
    final response = await client.get('/google/connect');
    response.assertStatus(302);
    final location = Uri.parse(response.headers.first('location')!);
    expect(location.host, 'accounts.google.com');
    expect(location.queryParameters, containsPair('access_type', 'offline'));
    expect(location.queryParameters, containsPair('prompt', 'consent'));
    expect(
      location.queryParameters['scope'],
      'openid ${GoogleScopes.email} ${GoogleScopes.calendar}',
    );
    expect(location.queryParameters['state'], hasLength(40));
  });

  test('the callback stores the token as google/apiclient does', () async {
    final sari = await user();
    (await client
            .withToken('${sari.id}')
            .get('/google/callback?code=4/abc&state=s'))
        .assertRedirect('/meetings');
    expect(google.recorded.single.data(), containsPair('code', '4/abc'));
    final stored = await app.run(() => User.findOrFail(sari.id));
    expect(jsonDecode(stored.googleCred!), {
      'access_token': 'ya29.fresh',
      'expires_in': 3599,
      'created': created.millisecondsSinceEpoch ~/ 1000,
      'refresh_token': '1//refresh',
      'scope': 'openid ${GoogleScopes.email} ${GoogleScopes.calendar}',
      'token_type': 'Bearer',
    });

    (await client.withToken('${sari.id}').get('/google/callback?state=s'))
        .assertJsonValidationErrors(['code']);
    (await client.get('/google/callback?code=4/abc')).assertUnauthorized();
  });

  group('a user\'s calendar', () {
    Future<int> meeting() => app.run(
      () async => (await Meeting.definition.query().create({
        'name': 'Matematika XI',
        'description': 'Bab 3',
      })).getAttr<int>('id'),
    );

    test(
      'a guest is a 401; without a calendar token, 409; nothing is sent',
      () async {
        final id = await meeting();
        final noCred = await user();
        final noScope = await user(
          GoogleToken.fromResponse({
            'access_token': 'ya29.old',
            'expires_in': 3599,
            'scope': GoogleScopes.email,
          }).encode(),
        );
        for (final u in [noCred, noScope]) {
          (await client.withToken('${u.id}').post('/meetings/$id/schedule'))
            ..assertStatus(409)
            ..assertJson({'message': 'Connect Google Calendar first.'});
        }
        (await client.post('/meetings/$id/schedule')).assertUnauthorized();
        expect(google.recorded, isEmpty);
      },
    );

    test(
      'an expired token is refreshed and stored, then the event made',
      () async {
        final id = await meeting();
        final sari = await user(
          GoogleToken.fromResponse({
            'access_token': 'ya29.old',
            'expires_in': 3599,
            'refresh_token': '1//refresh',
            'scope': GoogleScopes.calendar,
          }).encode(),
        );
        Clock.fake(created.add(2.hours));
        (await client.withToken('${sari.id}').post('/meetings/$id/schedule'))
          ..assertOk()
          ..assertJson({'meet_url': 'https://meet.google.com/abc'});
        final [refresh, create] = google.recorded;
        expect(refresh.data(), containsPair('grant_type', 'refresh_token'));
        expect(create.header('authorization'), 'Bearer ya29.fresh');
        final sent = create.data();
        expect(sent['summary'], 'Matematika XI');
        expect(sent['start'], {
          'dateTime': '2026-10-28T07:30:00',
          'timeZone': 'Asia/Jakarta',
        });
        expect(sent['attendees'], [
          {'email': 'sari@example.test', 'displayName': 'Bu Sari'},
        ]);
        expect(create.url.queryParameters, containsPair('sendUpdates', 'all'));
        await app.run(() async {
          final stored = await User.findOrFail(sari.id);
          expect(
            GoogleToken.parse(stored.googleCred!).accessToken,
            'ya29.fresh',
          );
          final saved = await Meeting.definition.query().findOrFail(id);
          expect(saved.calendarEventId, 'evt1');
          expect(saved.meetUrl, 'https://meet.google.com/abc');
        });
      },
    );
  });
}
