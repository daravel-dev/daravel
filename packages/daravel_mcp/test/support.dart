import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mcp/daravel_mcp.dart';
import 'package:test/test.dart';

/// A user for `actingAs`, without a database.
final class Member implements Authenticatable {
  Member(this.id, {this.admin = false});

  final int id;
  final bool admin;

  @override
  Object get authIdentifier => id;

  @override
  String get authIdentifierName => 'id';

  @override
  String? get authPassword => null;

  @override
  String get authPasswordName => 'password';

  @override
  String? get rememberToken => null;
}

final class AddNumbers extends McpServerTool {
  @override
  String get name => 'add';

  @override
  String get title => 'Add numbers';

  @override
  String get description => 'Adds two integers.';

  @override
  Map<String, Object> get rules => const {
    'a': 'required|integer',
    'b': 'required|integer|max:1000',
  };

  @override
  McpToolAnnotations get annotations =>
      const McpToolAnnotations(readOnlyHint: true, idempotentHint: true);

  @override
  Object? handle(ValidatedData input, McpContext context) =>
      'Sum: ${input.integer('a') + input.integer('b')}';
}

final class WhoAmI extends McpServerTool {
  @override
  String get name => 'whoami';

  @override
  String get description => 'Who is calling.';

  @override
  Future<Object?> handle(ValidatedData input, McpContext context) async {
    final user = await Auth.user<Member>();
    return {
      'user': user?.id,
      'session': context.sessionId != null,
      'context': identical(Mcp.context, context),
      'request': Request.current != null,
    };
  }
}

final class AdminOnly extends McpServerTool {
  @override
  String get name => 'admin_report';

  @override
  String get description => 'Only for administrators.';

  @override
  Future<bool> authorize(McpContext context) async =>
      (await Auth.user<Member>())?.admin ?? false;

  @override
  Object? handle(ValidatedData input, McpContext context) => 'secret report';
}

final class Gated extends McpServerTool {
  @override
  String get name => 'gated';

  @override
  String get description => 'Calls Gate.authorize.';

  @override
  Future<Object?> handle(ValidatedData input, McpContext context) async {
    await Gate.authorize('publish');
    return 'published';
  }
}

final class Progressing extends McpServerTool {
  @override
  String get name => 'import';

  @override
  String get description => 'Reports progress and logs.';

  @override
  Map<String, Object> get rules => const {'steps': 'integer|between:1,10'};

  @override
  Future<Object?> handle(ValidatedData input, McpContext context) async {
    final steps = input.maybeInteger('steps') ?? 3;
    context.log(McpLogLevel.debug, 'hidden at the default level');
    context.log(McpLogLevel.info, 'starting', logger: 'import');
    for (var i = 1; i <= steps; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
      context.progress(i, total: steps, message: 'step $i');
    }
    Mcp.progress(1); // not higher: dropped
    return McpToolResult.structured({'imported': steps});
  }
}

final class Weather extends McpServerTool {
  @override
  String get name => 'weather';

  @override
  String get description => 'Structured output.';

  @override
  Map<String, Object> get rules => const {'city': 'required|string|max:50'};

  @override
  Map<String, Object?> get outputSchema => rulesToJsonSchema(const {
    'city': 'required|string',
    'celsius': 'required|numeric',
  });

  @override
  Object? handle(ValidatedData input, McpContext context) =>
      input.string('city') == 'Nowhere'
      ? 'not structured'
      : {'city': input.string('city'), 'celsius': 31.5};
}

final class Exploding extends McpServerTool {
  @override
  String get name => 'explode';

  @override
  String get description => 'Throws an internal error.';

  @override
  Object? handle(ValidatedData input, McpContext context) =>
      throw StateError('database password is hunter2');
}

/// Waits until cancelled (or 5 s), then reports what it saw.
final class Slow extends McpServerTool {
  Slow(this.started, this.finished);

  final Completer<void> started;
  final Completer<bool> finished;

  @override
  String get name => 'slow';

  @override
  String get description => 'Runs until cancelled (or ms milliseconds).';

  @override
  Map<String, Object> get rules => const {'ms': 'integer|between:1,5000'};

  @override
  Future<Object?> handle(ValidatedData input, McpContext context) async {
    if (!started.isCompleted) {
      started.complete();
    }
    final deadline = DateTime.now().add(
      Duration(milliseconds: input.maybeInteger('ms') ?? 5000),
    );
    while (!context.isCancelled && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    if (!finished.isCompleted) {
      finished.complete(context.isCancelled);
    }
    return 'done';
  }
}

final class Overview extends McpServerResource {
  @override
  String get uri => 'docs://overview';

  @override
  String get name => 'overview';

  @override
  String get description => 'The overview.';

  @override
  String get mimeType => 'text/markdown';

  @override
  Object? read(McpContext context) => '# Overview';
}

final class ProductDoc extends McpServerResourceTemplate {
  @override
  String get uriTemplate => 'docs://products/{sku}';

  @override
  String get name => 'product';

  @override
  String get mimeType => 'application/json';

  @override
  Map<String, Object> get rules => const {'sku': 'required|alpha_dash|max:20'};

  @override
  Object? read(String uri, ValidatedData params, McpContext context) {
    final sku = params.string('sku');
    if (sku == 'missing') {
      throw const NotFoundHttpException();
    }
    return {'sku': sku, 'name': 'Product $sku'};
  }
}

final class Summarize extends McpServerPrompt {
  @override
  String get name => 'summarize';

  @override
  String get description => 'Summarizes a topic.';

  @override
  Map<String, Object> get rules => const {
    'topic': 'required|string|max:50',
    'tone': 'in:formal,casual',
  };

  @override
  Map<String, String> get argumentDescriptions => const {
    'topic': 'What to summarize.',
  };

  @override
  Object? handle(ValidatedData arguments, McpContext context) => [
    McpPromptMessage.user(
      'Summarize ${arguments.string('topic')} '
      '(${arguments.maybeString('tone') ?? 'neutral'}).',
    ),
    McpPromptMessage.assistant('Sure.'),
  ];
}

/// Shared by [testServer]'s slow tool and the test reading it.
Completer<void> slowStarted = Completer<void>();
Completer<bool> slowFinished = Completer<bool>();

McpServerDefinition testServer({int pageSize = 50}) => McpServerDefinition(
  name: 'test',
  version: '2.0.0',
  title: 'Test server',
  instructions: 'Use the tools.',
  pageSize: pageSize,
  tools: [
    AddNumbers(),
    WhoAmI(),
    AdminOnly(),
    Gated(),
    Progressing(),
    Weather(),
    Exploding(),
    Slow(slowStarted, slowFinished),
  ],
  resources: [Overview()],
  resourceTemplates: [ProductDoc()],
  prompts: [Summarize()],
);

/// What the guard throws for a request with a token, while set.
Object? guardOutage;

/// An application serving [testServer] at `/mcp` (stateful) and
/// `/mcp/public` (stateless), and [server] at `/mcp/json` without
/// streaming; [routes] adds more. It has a second database connection,
/// `shop`.
Application buildApp({
  Map<String, String> env = const {},
  McpServerDefinition? server,
  String? basePath,
  void Function(Router router, McpServerDefinition server)? routes,
}) {
  final definition = server ?? testServer();
  return Application.configure(basePath: basePath ?? Directory.current.path)
      .withEnv({
        'APP_ENV': 'testing',
        'APP_URL': 'https://shop.example.com',
        'APP_KEY': 'base64:AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=',
        'DB_DATABASE': ':memory:',
        'MCP_STREAM_POLL': '20ms',
        ...env,
      })
      .withLogLevel(LogLevel.critical)
      .withDatabaseConnection(
        'shop',
        (_) => const ConnectionConfig(driver: 'sqlite', database: ':memory:'),
      )
      .withMcp(servers: [definition])
      .withAuth((auth) {
        // `Authorization: Bearer member-7` or `admin-1`; actingAs too.
        auth.register(
          'token',
          ClosureGuard<Member>(
            name: 'token',
            resolver: (request) {
              final token = request.bearerToken() ?? '';
              if (guardOutage case final error? when token.isNotEmpty) {
                throw error;
              }
              final match = RegExp(r'^(member|admin)-(\d{1,6})$')
                  .firstMatch(token);
              return match == null
                  ? null
                  : Member(int.parse(match[2]!), admin: match[1] == 'admin');
            },
          ),
        );
      })
      .withPolicies((gate) {
        gate.define('publish', (user, _) => user is Member && user.admin);
      })
      .withRouting(
        web: (router) {
          router
            ..mcp('/mcp', server: definition)
            ..mcp('/mcp/public', server: definition, stateless: true)
            ..mcp('/mcp/json', server: definition, streaming: false);
          routes?.call(router, definition);
        },
      )
      .create();
}

/// Reads a server-sent event stream as it arrives.
final class EventReader {
  EventReader(Stream<List<int>> bytes) {
    _subscription = bytes
        .transform(utf8.decoder)
        .listen(
          (chunk) {
            _text.write(chunk);
            _changed.add(null);
          },
          onDone: () {
            done = true;
            _changed.add(null);
          },
        );
  }

  late final StreamSubscription<String> _subscription;
  final StringBuffer _text = StringBuffer();
  final StreamController<void> _changed = StreamController<void>.broadcast();
  bool done = false;

  String get text => _text.toString();

  /// The `message` events so far: (id, JSON).
  List<(String?, Map<String, Object?>)> get events => [
    for (final block in text.split('\n\n'))
      if (block.contains('data: {'))
        (
          RegExp(r'^id: (.*)$', multiLine: true).firstMatch(block)?[1],
          jsonDecode(
            RegExp(r'^data: (.*)$', multiLine: true).firstMatch(block)![1]!,
          ) as Map<String, Object?>,
        ),
  ];

  Future<void> waitFor(bool Function() condition) async {
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (!condition()) {
      if (DateTime.now().isAfter(deadline)) {
        fail('Timed out; the stream so far:\n$text');
      }
      await _changed.stream.first.timeout(
        const Duration(milliseconds: 200),
        onTimeout: () {},
      );
    }
  }

  Future<void> cancel() => _subscription.cancel();
}
