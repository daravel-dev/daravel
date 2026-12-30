import 'dart:async';
import 'dart:convert';

import 'package:daravel/daravel.dart';

import 'content.dart';
import 'modern.dart';
import 'primitives.dart';
import 'protocol.dart';

/// The longest URI `resources/read` accepts.
const int mcpMaxUriLength = 4096;

/// Where a tool's notifications (progress, log messages) go while it runs:
/// the request's own server-sent event stream, or stdout.
typedef McpNotificationSink = void Function(Map<String, Object?> notification);

/// An MCP server of an application: its name and version, what it tells
/// the model ([instructions]) and the tools, resources, resource templates
/// and prompts it offers. Laravel MCP's `Server`.
///
/// ```dart
/// final catalog = McpServerDefinition(
///   name: 'catalog',
///   version: '1.0.0',
///   instructions: 'Search the product catalog of the shop.',
///   tools: [SearchProducts()],
///   resources: [CatalogOverview()],
/// );
///
/// router.mcp('/mcp', server: catalog).middleware(['auth:token']);
/// ```
///
/// Serve it over Streamable HTTP with `router.mcp` and over stdio with
/// `dartisan mcp:app` (`withMcp(servers: [...])`). A definition holds no
/// session state of its own: sessions live in the cache, so every isolate
/// of `serve --isolates=N` builds its own definition and they share them.
final class McpServerDefinition {
  /// A server; names must be unique per kind, and a tool name has 1 to 128
  /// letters, digits, `_`, `-` and `.`.
  McpServerDefinition({
    required this.name,
    this.version = '1.0.0',
    this.title,
    this.instructions,
    List<McpServerTool> tools = const [],
    List<McpServerResource> resources = const [],
    List<McpServerResourceTemplate> resourceTemplates = const [],
    List<McpServerPrompt> prompts = const [],
    this.pageSize = 50,
    this.defaultLogLevel = McpLogLevel.info,
  }) : tools = List.unmodifiable(tools),
       resources = List.unmodifiable(resources),
       resourceTemplates = List.unmodifiable(resourceTemplates),
       prompts = List.unmodifiable(prompts) {
    if (!_serverName.hasMatch(name)) {
      throw ArgumentError.value(
        name,
        'name',
        'is 1 to 64 letters, digits, "_", "-" and "."',
      );
    }
    if (pageSize < 1) {
      throw ArgumentError.value(pageSize, 'pageSize', 'must be positive');
    }
    _unique('tool', [for (final t in tools) t.name]);
    for (final tool in tools) {
      if (!_toolName.hasMatch(tool.name)) {
        throw ArgumentError.value(
          tool.name,
          'tools',
          'a tool name is 1 to 128 letters, digits, "_", "-" and "."',
        );
      }
      // Fails here, at boot, instead of on the first tools/list.
      RuleParser.parseMap(tool.rules);
    }
    _unique('resource', [for (final r in resources) r.uri]);
    _unique('resource template', [for (final t in resourceTemplates) t.name]);
    for (final template in resourceTemplates) {
      template.parsedTemplate; // Validates the template.
    }
    _unique('prompt', [for (final p in prompts) p.name]);
  }

  static final RegExp _serverName = RegExp(r'^[A-Za-z0-9_.-]{1,64}$');
  static final RegExp _toolName = RegExp(r'^[A-Za-z0-9_.-]{1,128}$');

  static void _unique(String kind, List<String> names) {
    final seen = <String>{};
    for (final name in names) {
      if (!seen.add(name)) {
        throw ArgumentError('Two MCP ${kind}s are named "$name".');
      }
    }
  }

  /// The server's name (`serverInfo.name`), also its key in the cache and
  /// in `dartisan mcp:app <name>`.
  final String name;

  /// Its version (`serverInfo.version`).
  final String version;

  /// A name for people (`serverInfo.title`).
  final String? title;

  /// What the model should know to use the server (`instructions`).
  final String? instructions;

  /// The tools.
  final List<McpServerTool> tools;

  /// The resources at fixed URIs.
  final List<McpServerResource> resources;

  /// The resource templates.
  final List<McpServerResourceTemplate> resourceTemplates;

  /// The prompts.
  final List<McpServerPrompt> prompts;

  /// Items per page of the `*/list` methods (`nextCursor` beyond).
  final int pageSize;

  /// The lowest level of log message sent before the client chooses one
  /// with `logging/setLevel`. A client of 2026-07-28 names a level with the
  /// request, or gets none.
  final McpLogLevel defaultLogLevel;

  /// Requests running in this isolate, by session and id, for
  /// `notifications/cancelled`.
  final Map<String, CancellationToken> _inFlight =
      <String, CancellationToken>{};

  /// The key of request [id] of [session]: its `Mcp-Session-Id`, or for a
  /// session of this process only (stdio) its serial. Stateless sessions
  /// have none: their requests cannot be cancelled, or one client could
  /// cancel another's request of the same id.
  static String? _flightKey(McpSession session, Object? id) {
    if (session._stateless) {
      return null;
    }
    return '${session.id ?? 'local:${session._serial}'}|${jsonEncode(id)}';
  }

  /// Cancels the request [id] of [session] when it runs in this isolate;
  /// false when it does not (finished, unknown, in another isolate, or of
  /// a stateless endpoint, which cannot be cancelled).
  bool cancelRequest(McpSession session, Object? id, [Object? reason]) {
    final key = _flightKey(session, id);
    final token = key == null ? null : _inFlight[key];
    if (token == null) {
      return false;
    }
    token.cancel(reason ?? 'Cancelled by the client.');
    return true;
  }

  /// Handles one JSON-RPC payload (a message, or a batch when [exchange]'s
  /// protocol revision allows them) and returns the responses to send:
  /// none for notifications and for requests that were cancelled. A request
  /// that names revision 2026-07-28 in its `_meta` is answered by that,
  /// whatever the session. Used by the transports; a custom transport may
  /// call it too.
  Future<List<Map<String, Object?>>> handleMessage(
    Object? payload,
    McpExchange exchange,
  ) async {
    if (payload is List<Object?>) {
      // The transports refuse batches in revisions without them; this is
      // for a transport that does not.
      if (payload.isEmpty) {
        return [jsonRpcError(null, McpErrorCode.invalidRequest, 'Empty batch')];
      }
      final answers = await Future.wait([
        for (final message in payload) _handleOne(message, exchange),
      ]);
      return [...answers.nonNulls];
    }
    final answer = await _handleOne(payload, exchange);
    return [?answer];
  }

  Future<Map<String, Object?>?> _handleOne(
    Object? message,
    McpExchange exchange,
  ) async {
    if (message is! Map<String, Object?> || message['jsonrpc'] != '2.0') {
      return _invalid(message);
    }
    final method = message['method'];
    final hasId = message.containsKey('id');
    final id = message['id'];
    if (method is! String) {
      // A response to a request of ours (we send none), or garbage.
      if (message.containsKey('result') || message.containsKey('error')) {
        return null;
      }
      return _invalid(message);
    }
    final rawParams = message['params'];
    if (rawParams != null && rawParams is! Map<String, Object?>) {
      return hasId && _validId(id)
          ? jsonRpcError(id, McpErrorCode.invalidParams, 'Invalid params')
          : null;
    }
    final params = rawParams as Map<String, Object?>? ?? const {};
    if (!hasId) {
      _notification(method, params, exchange);
      return null;
    }
    if (!_validId(id)) {
      return _invalid(message);
    }
    final session = exchange.session;
    // Before a handshake `server/discover` is that of 2026-07-28, also when it
    // forgets to say so: it is told what is missing, not to `initialize`.
    final modern =
        isModern(message) ||
        (method == 'server/discover' && !session.initialized);
    if (!modern &&
        !session.initialized &&
        method != 'initialize' &&
        method != 'ping') {
      return jsonRpcError(
        id,
        McpErrorCode.invalidRequest,
        'The session is not initialized: send initialize first.',
      );
    }
    final token = CancellationToken();
    // The HTTP request that carries the call, past its timeout with
    // HTTP_CANCEL_ON_TIMEOUT=enforce.
    final outer = CancellationToken.current;
    final following = outer?.onCancel(() => token.cancel(outer.reason));
    final key = _flightKey(session, id);
    if (key != null) {
      _inFlight[key] = token;
      exchange.onRequest?.call(id, token);
    }
    try {
      final result = modern
          ? await _modernMethod(method, id, params, exchange, token)
          : await _method(method, id, params, exchange, token);
      if (token.isCancelled) {
        return null; // The client gave up on it: no response.
      }
      return jsonRpcResult(id, result);
    } on McpError catch (error) {
      if (token.isCancelled) {
        return null;
      }
      final response = <String, Object?>{
        'jsonrpc': '2.0',
        'id': id,
        'error': error.toJson(),
      };
      methodMissing[response] = methodMissing[error];
      return response;
    } catch (error, stackTrace) {
      // Also an OperationCancelledException of the client's own cancelling.
      // One of a step with a token of its own is a failure as any other.
      if (token.isCancelled) {
        return null;
      }
      _report('MCP $method failed', error, stackTrace);
      return jsonRpcError(
        id,
        McpErrorCode.internalError,
        'Internal error',
        data: _debugData(error),
      );
    } finally {
      following?.remove();
      if (key != null && identical(_inFlight[key], token)) {
        _inFlight.remove(key);
        exchange.onRequestDone?.call(id);
      }
    }
  }

  static bool _validId(Object? id) => id is String || id is int;

  /// The answer to a [message] that is no request, with its id when that
  /// could be read; without one 2026-07-28 leaves it out, where the
  /// revisions before say null.
  static Map<String, Object?> _invalid(Object? message) {
    const error = McpError(McpErrorCode.invalidRequest, 'Invalid Request');
    final id = requestIdOf(message);
    return isModern(message)
        ? modernError(id, error)
        : jsonRpcError(id, error.code, error.message);
  }

  void _notification(
    String method,
    Map<String, Object?> params,
    McpExchange exchange,
  ) {
    switch (method) {
      case 'notifications/initialized':
        exchange.session._markClientReady();
      case 'notifications/cancelled':
        final requestId = params['requestId'];
        if (!_validId(requestId) || exchange.session._stateless) {
          return;
        }
        final reason = params['reason'];
        if (!cancelRequest(exchange.session, requestId, reason)) {
          exchange.onRemoteCancel?.call(requestId, reason);
        }
    }
  }

  Future<Object?> _method(
    String method,
    Object? id,
    Map<String, Object?> params,
    McpExchange exchange,
    CancellationToken token,
  ) async {
    final session = exchange.session;
    McpContext context() => McpContext._(
      server: this,
      session: session,
      requestId: id,
      progressToken: switch (params['_meta']) {
        {'progressToken': final Object token}
            when token is String || token is int =>
          token,
        _ => null,
      },
      request: exchange.request,
      cancellation: token,
      notify: exchange.notify,
    );
    switch (method) {
      case 'initialize':
        return _initialize(params, session);
      case 'ping':
        return const <String, Object?>{};
      case 'logging/setLevel':
        final level = McpLogLevel.tryParse(params['level']);
        if (level == null) {
          throw const McpError.invalidParams(
            'level is one of debug, info, notice, warning, error, critical, '
            'alert, emergency.',
          );
        }
        session._setLogLevel(level);
        return const <String, Object?>{};
      case 'tools/list' when tools.isNotEmpty:
        final ctx = context();
        return _page(params, 'tools', [
          for (final tool in tools)
            if (await ctx.run(() => tool.authorize(ctx)))
              _describeTool(tool, session.protocolVersion),
        ]);
      case 'tools/call' when tools.isNotEmpty:
        return _callTool(params, context());
      case 'resources/list' when _offersResources:
        final ctx = context();
        return _page(params, 'resources', [
          for (final resource in resources)
            if (await ctx.run(() => resource.authorize(ctx)))
              _describeResource(resource, session.protocolVersion),
        ]);
      case 'resources/templates/list' when _offersResources:
        final ctx = context();
        return _page(params, 'resourceTemplates', [
          for (final template in resourceTemplates)
            if (await ctx.run(() => template.authorize(ctx)))
              <String, Object?>{
                'uriTemplate': template.uriTemplate,
                'name': template.name,
                if (mcpProtocolAtLeast(session.protocolVersion, '2025-06-18'))
                  'title': ?template.title,
                'description': ?template.description,
                'mimeType': ?template.mimeType,
              },
        ]);
      case 'resources/read' when _offersResources:
        return _readResource(params, context());
      case 'prompts/list' when prompts.isNotEmpty:
        final ctx = context();
        return _page(params, 'prompts', [
          for (final prompt in prompts)
            if (await ctx.run(() => prompt.authorize(ctx)))
              <String, Object?>{
                'name': prompt.name,
                if (mcpProtocolAtLeast(session.protocolVersion, '2025-06-18'))
                  'title': ?prompt.title,
                'description': ?prompt.description,
                'arguments': prompt.describeArguments(),
              },
        ]);
      case 'prompts/get' when prompts.isNotEmpty:
        return _getPrompt(params, context());
      default:
        throw _notFound(method);
    }
  }

  /// [_method] for a client of 2026-07-28. Its request stands alone: it
  /// tells in its `_meta` what a session would know, and nothing of
  /// [exchange]'s session is used or changed.
  Future<Object?> _modernMethod(
    String method,
    Object? id,
    Map<String, Object?> params,
    McpExchange exchange,
    CancellationToken token,
  ) async {
    final alone = McpExchange(
      session: McpSession._ofRequest(this, requestMetaOf(params)),
      request: exchange.request,
      notify: exchange.notify,
    );
    final Object? result;
    try {
      result = switch (method) {
        'server/discover' => <String, Object?>{
          // The client picks one for the requests that follow. The older
          // revisions are none for them: they begin with `initialize`.
          'supportedVersions': modernProtocolVersions,
          'capabilities': _capabilities,
          'instructions': ?instructions,
        },
        // Gone with the session.
        'initialize' || 'ping' || 'logging/setLevel' => throw _notFound(method),
        _ => await _method(method, id, params, alone, token),
      };
    } on McpError catch (error) {
      final code = _modernCode(error.code);
      if (code == error.code) {
        rethrow;
      }
      throw McpError(code, error.message, data: error.data);
    }
    return <String, Object?>{
      'resultType': 'complete',
      ...result! as Map<String, Object?>,
      // What a user gets may not be what the next one gets (`authorize`),
      // nor what they get later.
      if (cacheableMethods.contains(method)) ...{
        'ttlMs': 0,
        'cacheScope': 'private',
      },
      '_meta': <String, Object?>{
        metaServerInfo: _serverInfo(alone.session.protocolVersion),
      },
    };
  }

  /// What a client of 2026-07-28 gets for the [code] of an error. The
  /// revision took back `-32002` for `-32602`, and `-32042`, and keeps the
  /// codes to `-32099` for itself: one that it gives no meaning may not be
  /// sent.
  static int _modernCode(int code) => switch (code) {
    McpErrorCode.resourceNotFound => McpErrorCode.invalidParams,
    headerMismatch ||
    missingClientCapability ||
    unsupportedProtocolVersion => code,
    <= -32020 && >= -32099 => McpErrorCode.internalError,
    _ => code,
  };

  static McpError _notFound(String method) {
    final error = McpError(
      McpErrorCode.methodNotFound,
      'Method not found: $method',
    );
    methodMissing[error] = true;
    return error;
  }

  bool get _offersResources =>
      resources.isNotEmpty || resourceTemplates.isNotEmpty;

  Map<String, Object?> get _capabilities => <String, Object?>{
    'logging': const <String, Object?>{},
    if (tools.isNotEmpty) 'tools': const {'listChanged': false},
    if (_offersResources)
      'resources': const {'subscribe': false, 'listChanged': false},
    if (prompts.isNotEmpty) 'prompts': const {'listChanged': false},
  };

  Map<String, Object?> _serverInfo(String protocolVersion) => <String, Object?>{
    'name': name,
    'version': version,
    if (mcpProtocolAtLeast(protocolVersion, '2025-06-18')) 'title': ?title,
  };

  Map<String, Object?> _initialize(
    Map<String, Object?> params,
    McpSession session,
  ) {
    final requested = params['protocolVersion'];
    if (requested is! String) {
      throw const McpError.invalidParams('protocolVersion is required.');
    }
    if (session._answered && session.id != null) {
      throw const McpError(
        McpErrorCode.invalidRequest,
        'The session is already initialized.',
      );
    }
    final version = mcpServerProtocolVersions.contains(requested)
        ? requested
        : mcpServerProtocolVersions.first;
    // Kept for as long as the session lives, and read with each request.
    final about = [params['clientInfo'], params['capabilities']];
    if (utf8.encode(jsonEncode(about)).length > 64 * 1024) {
      throw const McpError.invalidParams(
        'clientInfo and capabilities may take at most 64 KB.',
      );
    }
    session._initialize(
      protocolVersion: version,
      clientInfo: switch (params['clientInfo']) {
        final Map<String, Object?> info => info,
        _ => const <String, Object?>{},
      },
      clientCapabilities: switch (params['capabilities']) {
        final Map<String, Object?> capabilities => capabilities,
        _ => const <String, Object?>{},
      },
    );
    return <String, Object?>{
      'protocolVersion': version,
      'capabilities': _capabilities,
      'serverInfo': _serverInfo(version),
      'instructions': ?instructions,
    };
  }

  /// One page of [items] under [key], from the request's `cursor`.
  Map<String, Object?> _page(
    Map<String, Object?> params,
    String key,
    List<Map<String, Object?>> items,
  ) {
    var offset = 0;
    final cursor = params['cursor'];
    if (cursor != null) {
      offset = _decodeCursor(cursor) ?? -1;
      if (offset < 0 || offset > items.length) {
        throw const McpError.invalidParams('Invalid cursor.');
      }
    }
    final end = offset + pageSize;
    return <String, Object?>{
      key: items.sublist(offset, end < items.length ? end : items.length),
      if (end < items.length) 'nextCursor': _encodeCursor(end),
    };
  }

  static String _encodeCursor(int offset) =>
      base64Url.encode(utf8.encode('o:$offset')).replaceAll('=', '');

  static int? _decodeCursor(Object? cursor) {
    if (cursor is! String || cursor.length > 32) {
      return null;
    }
    try {
      final text = utf8.decode(base64Url.decode(base64Url.normalize(cursor)));
      return text.startsWith('o:') ? int.tryParse(text.substring(2)) : null;
    } on FormatException {
      return null;
    }
  }

  Map<String, Object?> _describeTool(McpServerTool tool, String version) {
    final sinceJune2025 = mcpProtocolAtLeast(version, '2025-06-18');
    final schema = rulesToJsonSchema(tool.rules);
    final annotations = tool.annotations?.toJson();
    return <String, Object?>{
      'name': tool.name,
      if (sinceJune2025) 'title': ?tool.title,
      'description': tool.description,
      'inputSchema': schema,
      if (sinceJune2025) 'outputSchema': ?tool.outputSchema,
      if (annotations != null &&
          annotations.isNotEmpty &&
          mcpProtocolAtLeast(version, '2025-03-26'))
        'annotations': annotations,
    };
  }

  Map<String, Object?> _describeResource(
    McpServerResource resource,
    String version,
  ) => <String, Object?>{
    'uri': resource.uri,
    'name': resource.name,
    if (mcpProtocolAtLeast(version, '2025-06-18')) 'title': ?resource.title,
    'description': ?resource.description,
    'mimeType': ?resource.mimeType,
  };

  Future<Object?> _callTool(
    Map<String, Object?> params,
    McpContext context,
  ) async {
    final toolName = params['name'];
    final arguments = params['arguments'] ?? const <String, Object?>{};
    if (toolName is! String) {
      throw const McpError.invalidParams('name is required.');
    }
    if (arguments is! Map<String, Object?>) {
      throw const McpError.invalidParams('arguments must be an object.');
    }
    McpServerTool? tool;
    for (final candidate in tools) {
      if (candidate.name == toolName) {
        tool = candidate;
      }
    }
    final found = tool;
    if (found == null || !await context.run(() => found.authorize(context))) {
      throw McpError.invalidParams('Unknown tool: $toolName');
    }
    final version = context.protocolVersion;
    final McpToolResult result;
    try {
      result = await context.run(() async {
        final validator = Validator(
          arguments,
          found.rules,
          messages: found.messages,
          attributes: found.attributes,
          container: Container.current,
        );
        final errors = await validator.run();
        if (errors.isNotEmpty) {
          return _invalidResult(errors, found.outputSchema == null);
        }
        context.throwIfCancelled();
        final value = await found.handle(validator.validated(), context);
        return McpToolResult.from(value);
      });
    } on McpError {
      rethrow;
    } on ValidationException catch (error) {
      return _invalidResult(
        error.errors,
        found.outputSchema == null,
      ).toJson(version);
    } on HttpException catch (error, stackTrace) {
      if (_failed(error)) {
        _report('MCP tool ${found.name} failed', error, stackTrace);
        return _internalToolError(error).toJson(version);
      }
      // A 403 of Gate.authorize, a 404 of findOrFail: the model may read
      // them, as a JSON client reads them in a response.
      return McpToolResult.error(
        error.message.isEmpty ? 'Error ${error.status}.' : error.message,
      ).toJson(version);
    } catch (error, stackTrace) {
      if (error is OperationCancelledException && context.isCancelled) {
        rethrow; // Nobody waits for an answer.
      }
      _report('MCP tool ${found.name} failed', error, stackTrace);
      return _internalToolError(error).toJson(version);
    }
    if (found.outputSchema != null &&
        !result.isError &&
        result.structured == null) {
      _report(
        'MCP tool ${found.name} declares an outputSchema but returned no '
        'structured content',
        StateError('no structuredContent'),
        StackTrace.current,
      );
      return _internalToolError(
        StateError('The tool returned no structured content.'),
      ).toJson(version);
    }
    return result.toJson(version);
  }

  static McpToolResult _invalidResult(
    Map<String, List<String>> errors,
    bool structured,
  ) => McpToolResult.error(
    [
      'The arguments are invalid:',
      for (final MapEntry(key: field, value: messages) in errors.entries)
        for (final message in messages) '- $field: $message',
    ].join('\n'),
    structured: structured
        ? <String, Object?>{
            'message': 'The given data was invalid.',
            'errors': errors,
          }
        : null,
  );

  static McpToolResult _internalToolError(Object error) => McpToolResult.error(
    _debug() ? 'Internal error: $error' : 'An internal error occurred.',
  );

  Future<Object?> _readResource(
    Map<String, Object?> params,
    McpContext context,
  ) async {
    final uri = params['uri'];
    if (uri is! String || uri.isEmpty || uri.length > mcpMaxUriLength) {
      throw McpError.invalidParams(
        'uri is a string of at most $mcpMaxUriLength characters.',
      );
    }
    return context.run(() async {
      try {
        for (final resource in resources) {
          if (resource.uri == uri && await resource.authorize(context)) {
            return _contents(
              uri,
              await resource.read(context),
              resource.mimeType,
            );
          }
        }
        for (final template in resourceTemplates) {
          final variables = template.parsedTemplate.match(uri);
          if (variables == null || !await template.authorize(context)) {
            continue;
          }
          final validator = Validator(
            variables,
            template.rules,
            container: Container.current,
          );
          final errors = await validator.run();
          if (errors.isNotEmpty) {
            throw McpError.invalidParams(
              'The URI does not match the template\'s rules.',
              data: <String, Object?>{'uri': uri, 'errors': errors},
            );
          }
          return _contents(
            uri,
            await template.read(uri, validator.validated(), context),
            template.mimeType,
          );
        }
      } on HttpException catch (error, stackTrace) {
        if (error is ValidationException) {
          throw McpError.invalidParams(
            'The given data was invalid.',
            data: <String, Object?>{'errors': error.errors},
          );
        }
        if (error.status == 404) {
          throw McpError.resourceNotFound(uri);
        }
        if (_failed(error)) {
          _report('MCP resource $uri failed', error, stackTrace);
          rethrow;
        }
        throw McpError.invalidParams(error.message);
      }
      throw McpError.resourceNotFound(uri);
    });
  }

  static Map<String, Object?> _contents(
    String uri,
    Object? value,
    String? mimeType,
  ) {
    final List<McpResourceContents> contents = switch (value) {
      final McpResourceContents one => [one],
      final List<McpResourceContents> many => many,
      final String text => [
        McpResourceContents.text(uri, text, mimeType: mimeType),
      ],
      final List<int> bytes => [
        McpResourceContents.blob(
          uri,
          bytes,
          mimeType: mimeType ?? 'application/octet-stream',
        ),
      ],
      final other => [McpResourceContents.json(uri, other)],
    };
    return <String, Object?>{
      'contents': [for (final c in contents) c.toJson()],
    };
  }

  Future<Object?> _getPrompt(
    Map<String, Object?> params,
    McpContext context,
  ) async {
    final promptName = params['name'];
    final arguments = params['arguments'] ?? const <String, Object?>{};
    if (promptName is! String) {
      throw const McpError.invalidParams('name is required.');
    }
    if (arguments is! Map<String, Object?>) {
      throw const McpError.invalidParams('arguments must be an object.');
    }
    McpServerPrompt? prompt;
    for (final candidate in prompts) {
      if (candidate.name == promptName) {
        prompt = candidate;
      }
    }
    final found = prompt;
    if (found == null || !await context.run(() => found.authorize(context))) {
      throw McpError.invalidParams('Unknown prompt: $promptName');
    }
    return context.run(() async {
      final validator = Validator(
        arguments,
        found.rules,
        container: Container.current,
      );
      final errors = await validator.run();
      if (errors.isNotEmpty) {
        throw McpError.invalidParams(
          'The arguments are invalid.',
          data: <String, Object?>{'errors': errors},
        );
      }
      try {
        final value = await found.handle(validator.validated(), context);
        final result = McpPromptResult.from(value);
        return result.toJson(context.protocolVersion);
      } on ValidationException catch (error) {
        throw McpError.invalidParams(
          'The arguments are invalid.',
          data: <String, Object?>{'errors': error.errors},
        );
      } on HttpException catch (error) {
        if (_failed(error)) {
          rethrow;
        }
        throw McpError.invalidParams(error.message);
      }
    });
  }

  /// Whether [error] is a failure of the server. A denial is an answer whatever
  /// its status, which Laravel does not report.
  static bool _failed(HttpException error) =>
      error.status >= 500 && error is! AuthorizationException;

  static void _report(String message, Object error, StackTrace stackTrace) {
    try {
      Log.error(message, error: error, stackTrace: stackTrace);
    } on Object {
      // No application (a bare dispatcher in a test): nothing to log to.
    }
  }

  static Object? _debugData(Object error) =>
      _debug() ? <String, Object?>{'exception': '$error'} : null;
}

/// Whether the application runs with `APP_DEBUG=true` (errors show their
/// message to the client).
bool _debug() {
  try {
    return Config.section<AppConfig>().debug;
  } on Object {
    return false;
  }
}

/// The state of one client's session: the negotiated revision, who the
/// client is, and the log level it chose. Kept in the cache between
/// Streamable HTTP requests ([id] is the `Mcp-Session-Id`), in memory for
/// stdio, and made fresh for every request of a stateless endpoint and of
/// a client of 2026-07-28.
final class McpSession {
  McpSession._({
    required this.id,
    required this._protocolVersion,
    required this._logLevel,
    this.principal,
    this._clientInfo = const {},
    this._clientCapabilities = const {},
    this._answered = false,
    this._clientReady = false,
    this._stateless = false,
    this._wantsLogs = true,
    DateTime? createdAt,
  }) : createdAt = createdAt ?? Clock.now().toUtc();

  static int _serials = 0;

  /// Tells this session's in-flight requests apart from another session
  /// without an id (two stdio runners in one process).
  final int _serial = _serials++;

  /// One request of a stateless endpoint: nothing is kept, nothing can be
  /// cancelled.
  final bool _stateless;

  /// Whether log messages are sent at all: a request of 2026-07-28 that
  /// names no level gets none.
  final bool _wantsLogs;

  /// A session that has not been initialized yet (stdio, or the
  /// `initialize` request of a Streamable HTTP endpoint), bound to the
  /// authenticated [principal] when there is one.
  factory McpSession.fresh(
    McpServerDefinition server, {
    String? id,
    String? principal,
  }) => McpSession._(
    id: id,
    protocolVersion: mcpServerProtocolVersions.first,
    logLevel: server.defaultLogLevel,
    principal: principal,
  );

  /// The session of one request to a stateless endpoint: already
  /// initialized, at [protocolVersion].
  factory McpSession.stateless(
    McpServerDefinition server,
    String protocolVersion,
  ) => McpSession._(
    id: null,
    protocolVersion: protocolVersion,
    logLevel: server.defaultLogLevel,
    answered: true,
    clientReady: true,
    stateless: true,
  );

  /// What stands for a session while one request of 2026-07-28 is answered:
  /// what its [meta] says.
  factory McpSession._ofRequest(McpServerDefinition server, RequestMeta meta) =>
      McpSession._(
        id: null,
        protocolVersion: meta.protocolVersion,
        logLevel: meta.logLevel ?? server.defaultLogLevel,
        clientInfo: meta.clientInfo,
        clientCapabilities: meta.clientCapabilities,
        answered: true,
        clientReady: true,
        stateless: true,
        wantsLogs: meta.logLevel != null,
      );

  /// A session read back from [json] (what [toJson] wrote).
  factory McpSession.fromJson(String id, Map<String, Object?> json) =>
      McpSession._(
        id: id,
        protocolVersion: json['protocolVersion']! as String,
        logLevel: McpLogLevel.tryParse(json['logLevel']) ?? McpLogLevel.info,
        principal: json['principal'] as String?,
        clientInfo: _map(json['clientInfo']),
        clientCapabilities: _map(json['clientCapabilities']),
        answered: json['answered'] == true,
        clientReady: json['clientReady'] == true,
        createdAt: DateTime.tryParse('${json['createdAt']}'),
      );

  static Map<String, Object?> _map(Object? value) =>
      value is Map<String, Object?> ? value : const <String, Object?>{};

  /// The `Mcp-Session-Id`; null for stdio and stateless requests.
  final String? id;

  /// Who initialized the session (`Auth.id()`), or null for a guest;
  /// another principal may not use it.
  final String? principal;

  /// When it was created.
  final DateTime createdAt;

  String _protocolVersion;
  McpLogLevel _logLevel;
  Map<String, Object?> _clientInfo;
  Map<String, Object?> _clientCapabilities;
  bool _answered;
  bool _clientReady;
  bool _dirty = false;

  /// The negotiated revision.
  String get protocolVersion => _protocolVersion;

  /// The lowest level of log message the client wants.
  McpLogLevel get logLevel => _logLevel;

  /// The client's `clientInfo` (`name`, `version`).
  Map<String, Object?> get clientInfo => _clientInfo;

  /// The capabilities the client declared.
  Map<String, Object?> get clientCapabilities => _clientCapabilities;

  /// Whether `initialize` was answered: requests other than `ping` are
  /// refused before.
  bool get initialized => _answered;

  /// Whether the client sent `notifications/initialized`.
  bool get clientReady => _clientReady;

  /// Whether something changed that the transport must save.
  bool get dirty => _dirty;

  void _initialize({
    required String protocolVersion,
    required Map<String, Object?> clientInfo,
    required Map<String, Object?> clientCapabilities,
  }) {
    _protocolVersion = protocolVersion;
    _clientInfo = clientInfo;
    _clientCapabilities = clientCapabilities;
    _answered = true;
    _dirty = true;
  }

  void _setLogLevel(McpLogLevel level) {
    _logLevel = level;
    _dirty = !_stateless;
  }

  void _markClientReady() {
    if (!_clientReady) {
      _clientReady = true;
      _dirty = !_stateless;
    }
  }

  /// Marks the session saved.
  void markSaved() => _dirty = false;

  /// What the session store keeps.
  Map<String, Object?> toJson() => <String, Object?>{
    'protocolVersion': _protocolVersion,
    'logLevel': _logLevel.name,
    'principal': principal,
    'clientInfo': _clientInfo,
    'clientCapabilities': _clientCapabilities,
    'answered': _answered,
    'clientReady': _clientReady,
    'createdAt': createdAt.toIso8601String(),
  };
}

/// One payload's surroundings, given to [McpServerDefinition.handleMessage]
/// by a transport: the session, the HTTP request (none for stdio), where
/// notifications go, and hooks for cancellation across isolates.
final class McpExchange {
  /// The surroundings of a payload of [session].
  McpExchange({
    required this.session,
    this.request,
    this.notify,
    this.onRequest,
    this.onRequestDone,
    this.onRemoteCancel,
  });

  /// The session the payload belongs to.
  final McpSession session;

  /// The HTTP request that carried it; null on stdio.
  final Request? request;

  /// Where progress and log notifications go; null drops them (a client
  /// that does not accept a stream).
  final McpNotificationSink? notify;

  /// Called when a request starts, with its cancellation token.
  final void Function(Object? id, CancellationToken token)? onRequest;

  /// Called when a request ends.
  final void Function(Object? id)? onRequestDone;

  /// Called for `notifications/cancelled` of a request this isolate is
  /// not running (it may run in another one).
  final void Function(Object? id, Object? reason)? onRemoteCancel;
}

/// What a tool, resource or prompt handler knows about the call it
/// answers, and how it talks back while it runs: [progress], [log] and
/// [cancellation]. Also `Mcp.context` inside the handler.
final class McpContext {
  McpContext._({
    required this.server,
    required this.session,
    required this.requestId,
    required this.progressToken,
    required this.request,
    required this.cancellation,
    required this._notify,
  });

  static final Object _key = Object();

  /// The context of the handler running in this zone, or null.
  static McpContext? get current => Zone.current[_key] as McpContext?;

  /// The server answering.
  final McpServerDefinition server;

  /// The client's session.
  final McpSession session;

  /// The JSON-RPC id of the request.
  final Object? requestId;

  /// The client's `_meta.progressToken`, when it wants progress.
  final Object? progressToken;

  /// The HTTP request; null on stdio.
  final Request? request;

  /// Cancelled when the client sends `notifications/cancelled` for this
  /// request or, with 2026-07-28 over HTTP, closes its stream.
  /// `DB.transaction` rolls back instead of committing once it is, and
  /// long work should check [isCancelled].
  final CancellationToken cancellation;

  final McpNotificationSink? _notify;
  num? _lastProgress;

  /// The session's id (`Mcp-Session-Id`), null for stdio and stateless
  /// endpoints.
  String? get sessionId => session.id;

  /// The negotiated revision.
  String get protocolVersion => session.protocolVersion;

  /// Whether the client cancelled this request.
  bool get isCancelled => cancellation.isCancelled;

  /// Throws `OperationCancelledException` once the client cancelled.
  void throwIfCancelled() => cancellation.throwIfCancelled();

  /// Reports progress (`notifications/progress`) when the client asked for
  /// it; each value must be higher than the last (lower ones are dropped).
  /// A Streamable HTTP response becomes a server-sent event stream at the
  /// first notification, when the client accepts one.
  void progress(num progress, {num? total, String? message}) {
    final token = progressToken;
    final sink = _notify;
    if (token == null || sink == null || isCancelled) {
      return;
    }
    final last = _lastProgress;
    if (last != null && progress <= last) {
      return;
    }
    _lastProgress = progress;
    sink(
      jsonRpcNotification('notifications/progress', <String, Object?>{
        'progressToken': token,
        'progress': progress,
        'total': ?total,
        if (message != null &&
            mcpProtocolAtLeast(protocolVersion, '2025-03-26'))
          'message': message,
      }),
    );
  }

  /// Sends a log message (`notifications/message`) when [level] is at
  /// least the level the session asked for.
  void log(McpLogLevel level, Object? data, {String? logger}) {
    final sink = _notify;
    if (sink == null ||
        !session._wantsLogs ||
        level.index < session.logLevel.index ||
        isCancelled) {
      return;
    }
    sink(
      jsonRpcNotification('notifications/message', <String, Object?>{
        'level': level.name,
        'logger': ?logger,
        'data': data,
      }),
    );
  }

  /// Runs [body] as this context: [current] and the cancellation token
  /// are those of the zone.
  Future<R> run<R>(FutureOr<R> Function() body) => runZoned(
    () => cancellation.run(() async => body()),
    zoneValues: <Object?, Object?>{_key: this},
  );
}
