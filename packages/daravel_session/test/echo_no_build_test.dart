// The regions between `// #region name` and `// #endregion name` are copied
// into docs/guide/broadcasting.md ("Without a build step") by
// `dart run tool/docs/generate.dart`: they compile and run here (#474).
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel/html.dart';
import 'package:daravel_session/daravel_session.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

const String appKey = 'base64:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=';

final class User extends Model with AuthenticatableModel {
  static final ModelDefinition<User> definition = ModelDefinition<User>(
    table: 'users',
    factory: User.new,
    fillable: ['name', 'email', 'password'],
  );

  static ModelQuery<User> query() => definition.query();

  @override
  ModelDefinition<User> get modelDefinition => User.definition;

  int get id => getAttr('id');
  String get name => getAttr('name');
}

final class Conversation extends Model {
  static final ModelDefinition<Conversation> definition =
      ModelDefinition<Conversation>(
        table: 'conversations',
        factory: Conversation.new,
        fillable: ['user_id', 'title', 'last_message'],
      );

  static ModelQuery<Conversation> query() => definition.query();

  @override
  ModelDefinition<Conversation> get modelDefinition => Conversation.definition;

  int get id => getAttr('id');
  int get userId => getAttr('user_id');
  String get title => getAttr('title');
  String? get lastMessage => getAttr('last_message');
}

final class CreateTables extends Migration {
  const CreateTables();

  @override
  String get name => '2026_01_01_000000_create_tables';

  @override
  Future<void> up(SchemaBuilder schema) async {
    await schema.create('users', (table) {
      table.id();
      table.string('name');
      table.string('email').unique();
      table.string('password');
      table.string('remember_token').nullable();
      table.timestamps();
    });
    await schema.create('conversations', (table) {
      table.id();
      table.foreignId('user_id').constrained();
      table.string('title');
      table.string('last_message').nullable();
      table.timestamps();
    });
  }

  @override
  Future<void> down(SchemaBuilder schema) async {
    await schema.dropIfExists('conversations');
    await schema.dropIfExists('users');
  }
}

// #region echo-layout
const String cdn = 'https://cdn.jsdelivr.net/npm';

/// What `echo.js` reads: the public key of the application, the CSRF token
/// of the session and the user's id. For the layout's `head`.
Future<List<Object?>> echoMeta(Request request) async => [
  meta(name: 'reverb-key', content: env('REVERB_APP_KEY')),
  meta(name: 'csrf-token', content: request.session.token),
  meta(name: 'user-id', content: '${await Auth.id()}'),
];

/// The scripts, after the page's content, in this order: Echo needs
/// `window.Pusher`, `echo.js` needs both, and Alpine starts once
/// `window.Echo` is there.
List<Object?> echoScripts() => [
  script(
    src: '$cdn/pusher-js@8.6.0/dist/web/pusher.min.js',
    integrity: 'sha384-yz6oLe92Sren05O3WPhu8DK05E9PEkh7kTQJ819acmwKwcCMwJXGu9Kta5wYhfaJ',
    crossorigin: 'anonymous',
  ),
  script(
    src: '$cdn/laravel-echo@2.6.3/dist/echo.iife.js',
    integrity: 'sha384-vcnRnwaK69JM9Rnaqb99zix6y3Do2m7sQtvqCWlS1Ky6CukP9rmdEYMmhLhRHDvt',
    crossorigin: 'anonymous',
  ),
  // public/js/echo.js, served by withStatic('public', prefix: '/assets').
  script(src: asset('js/echo.js')),
  script(
    src: '$cdn/htmx.org@2.0.11/dist/htmx.min.js',
    integrity: 'sha384-2OatzQy1H+Zd/IIrjr1TcuDGqLXeHhbooAyJY1KdQMKnr4LZ22k31GBLdYKHmVjg',
    crossorigin: 'anonymous',
  ),
  script(
    src: '$cdn/alpinejs@3.17.6/dist/cdn.min.js',
    defer: true,
    integrity: 'sha384-xIMl+lkjsDN8G/RIDBscY4bn6EwDgUiYfxXAt02gtaARqjJCvekwd9j1fMnY6n5x',
    crossorigin: 'anonymous',
  ),
];
// #endregion echo-layout

// #region echo-server
// routes/channels.dart: the user's own inbox, and a presence channel.
void channelRoutes(ChannelRegistry channels) {
  channels.channel(
    'inbox.{userId}',
    (user, params) => '${user.authIdentifier}' == params['userId'],
  );
  channels.channel(
    'lobby',
    (user, _) => user is User ? {'id': user.id, 'name': user.name} : false,
  );
}

/// Broadcast when a message arrives: the id only, and the page asks for
/// the row.
final class MessageReceived with ShouldBroadcast {
  MessageReceived(this.conversation);
  final Conversation conversation;

  @override
  List<String> broadcastOn() => [
    Channels.private('inbox.${conversation.userId}'),
  ];

  @override
  Map<String, Object?> broadcastWith() => {'conversationId': conversation.id};
}

/// One row of the inbox. With [oob], htmx swaps it in wherever the row
/// with its id is, whatever the request's target.
Element conversationRow(Conversation conversation, {bool oob = false}) => tr(
  id: 'conv-${conversation.id}',
  attributes: {'hx-swap-oob': oob ? 'true' : null},
  [
    td([conversation.title]),
    td(classes: 'last', [conversation.lastMessage ?? '']),
  ],
);

/// The user's conversation [id], or a 404 for anyone else's.
Future<Conversation> ownConversation(Request request) async =>
    await Conversation.query()
        .where('user_id', await Auth.id())
        .where('id', request.param<int>('id'))
        .first() ??
    (throw const HttpException(404, 'Not Found'));

void webRoutes(Router router) {
  router.group((router) {
    router.get('/inbox', (request) async {
      final conversations = await Conversation.query()
          .where('user_id', await Auth.id())
          .orderBy('id')
          .get();
      return document(
        title: 'Inbox',
        head: await echoMeta(request),
        // htmx sends the token with its own requests too.
        bodyAttributes: {
          'hx-headers': jsonEncode({'X-CSRF-TOKEN': request.session.token}),
        },
        [
          table([
            tbody(id: 'inbox', [
              for (final conversation in conversations)
                conversationRow(conversation),
            ]),
          ]),
          // The presence list of the guide, the Alpine HTML above.
          raw(presenceList),
          ...echoScripts(),
        ],
      );
    });

    // What the event makes htmx fetch: the row, swapped in out of band.
    router.get(
      '/inbox/conversations/{id}/row',
      (request) async =>
          conversationRow(await ownConversation(request), oob: true),
    );

    // A new message: stored, then broadcast to the inbox of its user.
    router.post('/inbox/conversations/{id}/messages', (request) async {
      final conversation = await ownConversation(request);
      await conversation.update({
        'last_message': await request.input<String>('body'),
      });
      await Broadcast.event(MessageReceived(conversation).toOthers());
      return Response.noContent();
    });
  }, middleware: ['auth:web']);
}
// #endregion echo-server

/// The presence list of the guide, as the page writes it.
const String presenceList = '''
<ul id="lobby" x-data="{ users: [] }"
    x-init="Echo.join('lobby')
      .here((list) => users = list)
      .joining((user) => users.push(user))
      .leaving((user) => users = users.filter((u) => u.id !== user.id))">
  <template x-for="user in users" :key="user.id">
    <li x-text="user.name"></li>
  </template>
</ul>''';

/// The JavaScript of the guide (`public/js/echo.js`), as it is written
/// there.
String guideEchoJs([String? root]) {
  final guide = File('${root ?? '../..'}/docs/guide/broadcasting.md')
      .readAsStringSync();
  final block = RegExp(
    r'<!-- echo-no-build-js -->\n```js\n(.*?)```\n<!-- /echo-no-build-js -->',
    dotAll: true,
  ).firstMatch(guide);
  if (block == null) {
    throw StateError('No echo.js block in docs/guide/broadcasting.md.');
  }
  return block[1]!;
}

/// The application of the guide, on a SQLite file under [base]; [extra]
/// adds routes (the browser check logs in through one).
Application echoApp(
  String base, {
  void Function(Router router)? extra,
  Map<String, String> env = const {},
}) {
  // public/js/echo.js is the guide's, as written there.
  File('$base/public/js/echo.js')
    ..createSync(recursive: true)
    ..writeAsStringSync(guideEchoJs());
  return Application.configure(basePath: base)
      .withEnv({
        'APP_ENV': 'testing',
        'APP_KEY': appKey,
        'DB_DATABASE': '$base/database.sqlite',
        'SESSION_DRIVER': 'file',
        'REVERB_APP_ID': 'echo-app',
        'REVERB_APP_KEY': 'echo-key',
        'REVERB_APP_SECRET': 'echo-secret',
        ...env,
      })
      .withLogLevel(LogLevel.warning)
      .withStatic('public', prefix: '/assets')
      .withSession()
      .withMigrations(const [CreateTables()])
      .withAuth(
        (auth) =>
            auth.session<User>('web', ModelUserProvider<User>(User.definition)),
      )
      .withBroadcasting(
        channels: channelRoutes,
        authMiddleware: const ['web', 'auth:web'],
      )
      .withRouting(
        web: (router) {
          webRoutes(router);
          extra?.call(router);
        },
      )
      .create();
}

/// A login page with the session's CSRF token, and the login it posts to.
void loginRoutes(Router router) {
  router.get(
    '/login',
    (request) =>
        document([meta(name: 'csrf-token', content: request.session.token)]),
  );
  router.post('/login', (request) async {
    final ok = await (Auth.guard('web') as SessionGuard<User>).attempt({
      'email': await request.input<String>('email'),
      'password': 'secret',
    });
    return ok ? Response.redirect('/inbox') : Response.text('no', status: 422);
  });
}

/// The CSRF token of the meta tag of [html].
String csrfTokenOf(String html) =>
    RegExp(r'<meta name="csrf-token" content="([^"]+)">').firstMatch(html)![1]!;

/// Two users, each with a conversation.
Future<void> seed() async {
  final hash = await Hash.make('secret');
  for (final (name, title) in [('Ana', 'Billing'), ('Ben', 'Support')]) {
    final user = await User.query().create({
      'name': name,
      'email': '${name.toLowerCase()}@example.com',
      'password': hash,
    });
    await Conversation.query().create({'user_id': user.id, 'title': title});
  }
}

void main() {
  late Directory base;
  late Application app;
  late TestClient client;

  setUp(() async {
    base = Directory.systemTemp.createTempSync('daravel_echo_no_build');
    app = echoApp(base.path, extra: loginRoutes);
    await app.boot();
    await app.run(() async {
      await app.container.make<Migrator>().run();
      await seed();
    });
    client = TestClient(app);
  });

  tearDown(() async {
    await app.shutdown();
    base.deleteSync(recursive: true);
  });

  /// A browser logged in as [email], with the CSRF token of its page. It
  /// sends no token of its own: each request below names it, or not.
  Future<(TestClient, String)> loggedIn(String email) async {
    final browser = client.browser(xsrf: false);
    final login = await browser.get('/login');
    final sent = await browser.post(
      '/login',
      form: {'email': email},
      headers: {'x-csrf-token': csrfTokenOf(login.body)},
    );
    expect(sent.status, 302, reason: sent.body);
    final page = await browser.get('/inbox');
    expect(page.status, 200);
    return (browser, csrfTokenOf(page.body));
  }

  Future<TestResponse> authorize(
    TestClient browser,
    String channel, {
    String? token,
  }) => browser.post(
    '/broadcasting/auth',
    form: {'socket_id': '1234.5678', 'channel_name': channel},
    headers: {'accept': 'application/json', 'x-csrf-token': ?token},
  );

  test('the page holds what echo.js reads, and the scripts in order', () async {
    final (browser, token) = await loggedIn('ana@example.com');
    final page = (await browser.get('/inbox')).body;
    expect(page, contains('<meta name="reverb-key" content="echo-key">'));
    expect(page, contains('<meta name="user-id" content="1">'));
    expect(token, isNotEmpty);
    final order = [
      'pusher-js@8.6.0/dist/web/pusher.min.js',
      'laravel-echo@2.6.3/dist/echo.iife.js',
      '/assets/js/echo.js?v=',
      'htmx.org@2.0.11/dist/htmx.min.js',
      'alpinejs@3.17.6/dist/cdn.min.js',
    ].map(page.indexOf).toList();
    expect(order, everyElement(greaterThan(0)));
    expect(order, orderedEquals([...order]..sort()));
    expect(page, contains('<tr id="conv-1">'));
    final src = RegExp(r'<script src="(/assets/js/echo\.js\?v=[0-9a-f]+)">')
        .firstMatch(page)![1]!;
    final js = await browser.get(src);
    expect(js.status, 200);
    expect(js.body, contains('new Echo.default({'));
    expect(js.body, contains("'X-CSRF-TOKEN': meta('csrf-token')"));
  });

  test('/broadcasting/auth signs the session user\'s channels when the CSRF '
      'token comes along', () async {
    final (browser, token) = await loggedIn('ana@example.com');
    final own = await authorize(browser, 'private-inbox.1', token: token);
    expect(own.status, 200, reason: own.body);
    expect(own.jsonMap['auth'], startsWith('echo-key:'));
    expect(
      (await authorize(browser, 'private-inbox.2', token: token)).status,
      403,
    );
    final lobby = await authorize(browser, 'presence-lobby', token: token);
    expect(lobby.status, 200);
    expect(lobby.jsonMap['channel_data'], contains('"name":"Ana"'));
    // Without the token, the CSRF check refuses it; without a session,
    // auth does.
    expect((await authorize(browser, 'private-inbox.1')).status, 419);
    expect(
      (await authorize(client.browser(xsrf: false), 'private-inbox.1')).status,
      anyOf(401, 419),
    );
  });

  test('a message is broadcast to its inbox, and the row comes back out of '
      'band for its owner only', () async {
    final (browser, token) = await loggedIn('ana@example.com');
    final broadcasts = Broadcast.fake();
    addTearDown(Broadcast.restore);
    final sent = await browser.post(
      '/inbox/conversations/1/messages',
      form: {'body': 'Paid, thanks'},
      headers: {'x-csrf-token': token},
    );
    expect(sent.status, 204);
    broadcasts.assertBroadcasted<MessageReceived>(
      channel: 'private-inbox.1',
      where: (e) => e.broadcastWith()['conversationId'] == 1,
    );
    final row = await browser.get(
      '/inbox/conversations/1/row',
      headers: {'hx-request': 'true'},
    );
    expect(
      row.body,
      '<tr id="conv-1" hx-swap-oob="true"><td>Billing</td>'
      '<td class="last">Paid, thanks</td></tr>',
    );
    expect((await browser.get('/inbox/conversations/2/row')).status, 404);
  });
}
