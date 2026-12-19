import 'package:daravel/daravel.dart';
import 'package:daravel_mcp/daravel_mcp.dart';
import 'package:daravel_mcp/testing.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:mcp_demo/app/models/note.dart';
import 'package:mcp_demo/app/models/user.dart';
import 'package:test/test.dart';

import '../bootstrap/app.dart';

void main() {
  late Application app;
  late TestClient http;
  late User ana;
  late User budi;
  late String anaToken;
  late String budiToken;

  Future<void> boot([Map<String, String> env = const {}]) async {
    app = await bootTestApp(createApp, env: env);
    await app.run(() => App.make<Migrator>().run());
    http = TestClient(app);
    await app.run(() async {
      final password = await Hash.make('password');
      ana = await User.create({
        'name': 'Ana',
        'email': 'ana@example.com',
        'password': password,
      });
      budi = await User.create({
        'name': 'Budi',
        'email': 'budi@example.com',
        'password': password,
      });
      anaToken = (await Auth.issueToken(ana, 'test')).plainTextToken;
      budiToken = (await Auth.issueToken(budi, 'test')).plainTextToken;
    });
  }

  Future<Note> noteOf(User user, String title) => app.run(
    () => Note.create({'user_id': user.id, 'title': title, 'body': 'Body.'}),
  );

  tearDown(() => app.shutdown());

  group('/mcp/public (knowledge, stateless)', () {
    setUp(boot);

    test('search, read an article, render a prompt; no session', () async {
      final mcp = McpTestClient(http, path: '/mcp/public');
      (await mcp.initialize()).assertSuccessful();
      expect(mcp.sessionId, isNull);
      (await mcp.callTool('search_articles', {'query': 'mcp'}))
        ..assertToolSucceeded()
        ..assertStructured({
          'results': [
            {'slug': 'mcp-servers', 'title': 'MCP servers'},
          ],
        });
      (await mcp.callTool('search_articles', {
        'query': 'x',
      })).assertToolValidationErrors(['query']);
      final article = await mcp.readResource('kb://articles/validation');
      expect(article.result.toString(), contains('# Validation'));
      (await mcp.readResource('kb://articles/nope'))
          .assertError(McpErrorCode.resourceNotFound);
      final prompt = await mcp.getPrompt('explain_article', {
        'slug': 'deployment',
        'level': 'expert',
      });
      prompt.assertSuccessful();
      expect(prompt.result!['description'], 'Explain deployment for a expert');
    });

    test('needs no token, and GET is refused', () async {
      final get = await http.get(
        '/mcp/public',
        headers: {'accept': 'text/event-stream'},
      );
      expect(get.status, 405);
    });
  });

  group('/mcp (workspace, auth:token)', () {
    setUp(boot);

    test('without a token: 401', () async {
      final response = await McpTestClient(http).initialize();
      expect(response.status, 401);
    });

    test('lists and creates notes of the caller only', () async {
      await noteOf(ana, 'Ana plans');
      await noteOf(budi, 'Budi plans');
      final mcp = McpTestClient(http.withToken(anaToken));
      await mcp.initialize();
      expect(mcp.sessionId, isNotNull);
      (await mcp.listTools())
        ..assertToolExists('archive_notes')
        ..assertToolExists('delete_note');
      final list = await mcp.callTool('list_notes');
      list.assertToolSucceeded();
      expect(list.structured!['notes'], hasLength(1));
      expect(list.text, contains('Ana plans'));
      expect(list.text, isNot(contains('Budi plans')));

      (await mcp.callTool('create_note', {
        'title': 'x',
      })).assertToolValidationErrors(['title', 'body'], exact: true);
      final created = await mcp.callTool('create_note', {
        'title': 'Ship MCP',
        'body': 'Write the guide.',
      });
      created
        ..assertToolSucceeded()
        ..assertTextContains('Created note');
      final uri = created.structured!['uri']! as String;
      final read = await mcp.readResource(uri);
      expect(read.result.toString(), contains('# Ship MCP'));
    });

    test(
      'archive_notes: progress, and all or nothing under the policy',
      () async {
        final mine1 = await noteOf(ana, 'One');
        final mine2 = await noteOf(ana, 'Two');
        final theirs = await noteOf(budi, 'Theirs');
        final mcp = McpTestClient(http.withToken(anaToken));
        await mcp.initialize();

        final refused = await mcp.callTool('archive_notes', {
          'ids': [mine1.id, theirs.id],
        });
        refused
          ..assertToolFailed()
          ..assertTextContains('This note belongs to another member.');
        final open = await app.run(
          () => Note.where('user_id', ana.id).whereNull('archived_at').count(),
        );
        expect(open, 2, reason: 'the transaction rolled back');

        final archived = await mcp.callTool('archive_notes', {
          'ids': [mine1.id, mine2.id],
        }, 'archive-1');
        expect(archived.streamed, isTrue);
        archived
          ..assertStructured({'archived': 2})
          ..assertNotified('notifications/progress');
        final progress = [
          for (final n in archived.notifications)
            if (n['method'] == 'notifications/progress')
              (n['params']! as Map)['progress'],
        ];
        expect(progress, [1, 2]);
      },
    );

    test("another member's note is neither deleted nor read", () async {
      final theirs = await noteOf(budi, 'Private');
      final mcp = McpTestClient(http.withToken(anaToken));
      await mcp.initialize();
      (await mcp.callTool('delete_note', {'id': theirs.id}))
        ..assertToolFailed()
        ..assertTextContains('belongs to another member');
      (await mcp.readResource('notes://${theirs.id}'))
          .assertError(McpErrorCode.resourceNotFound);
      expect(await app.run(() => Note.find(theirs.id)), isNotNull);
    });

    test("a session cannot be used with another member's token", () async {
      final ana = McpTestClient(http.withToken(anaToken));
      await ana.initialize();
      final budi = McpTestClient(http.withToken(budiToken))
        ..sessionId = ana.sessionId;
      final stolen = await budi.post(McpTestClient.jsonRpcRequest(7, 'ping'));
      expect(stolen.status, 403);
    });

    test('weekly_review and workspace://me read the caller', () async {
      await noteOf(ana, 'Open item');
      final mcp = McpTestClient(http.withToken(anaToken));
      await mcp.initialize();
      final review = await mcp.getPrompt('weekly_review', {'focus': 'launch'});
      expect(review.result.toString(), contains('Open item'));
      expect(review.result.toString(), contains('about launch'));
      final me = await mcp.readResource('workspace://me');
      expect(me.result.toString(), contains('"name":"Ana"'));
    });
  });

  group('throttle:mcp', () {
    setUp(() => boot({'MCP_RATE_LIMIT': '3'}));

    test('limits requests per member', () async {
      final mcp = McpTestClient(http.withToken(anaToken));
      await mcp.initialize(); // initialize + notifications/initialized
      expect((await mcp.ping()).status, 200);
      expect((await mcp.ping()).status, 429);
      // Another member has a limit of their own.
      final other = McpTestClient(http.withToken(budiToken));
      expect((await other.initialize()).status, 200);
    });
  });
}
