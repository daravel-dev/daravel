import 'dart:async';

import 'package:daravel/daravel.dart';

import 'server.dart';
import 'uri_template.dart';

/// What a tool's annotations tell a client about it. All are hints: a
/// client must not trust them from a server it does not trust.
final class McpToolAnnotations {
  /// Hints about a tool.
  const McpToolAnnotations({
    this.title,
    this.readOnlyHint,
    this.destructiveHint,
    this.idempotentHint,
    this.openWorldHint,
  });

  /// A name for people.
  final String? title;

  /// The tool changes nothing.
  final bool? readOnlyHint;

  /// A tool that changes something may destroy data (default true in the
  /// specification when not read-only).
  final bool? destructiveHint;

  /// Calling it twice with the same arguments changes nothing more.
  final bool? idempotentHint;

  /// It reaches outside the application (the web, a third party).
  final bool? openWorldHint;

  /// The annotations object.
  Map<String, Object?> toJson() => <String, Object?>{
    'title': ?title,
    'readOnlyHint': ?readOnlyHint,
    'destructiveHint': ?destructiveHint,
    'idempotentHint': ?idempotentHint,
    'openWorldHint': ?openWorldHint,
  };
}

/// A tool an application offers a model, as Laravel MCP's `Tool`:
///
/// ```dart
/// final class SearchProducts extends McpServerTool {
///   @override
///   String get name => 'search_products';
///
///   @override
///   String get description => 'Finds products by name.';
///
///   @override
///   Map<String, Object> get rules => {
///     'query': 'required|string|max:100',
///     'limit': 'integer|between:1,50',
///   };
///
///   @override
///   Future<Object?> handle(ValidatedData input, McpContext context) async =>
///       {'products': await Product.search(input.string('query'))};
/// }
/// ```
///
/// [rules] are Daravel validation rules: they become the `inputSchema`
/// (`rulesToJsonSchema`) and every call's arguments are validated against
/// them before [handle] runs. Failed validation is a tool error listing
/// the fields, which the model can correct; [handle] receives only the
/// validated attributes.
///
/// [handle] runs in the zone of the request (HTTP) or of the message
/// (stdio): `Auth.user()`, `Gate.authorize`, `DB.transaction`, `Cache` and
/// `Log` work as in a controller. Names are explicit: there is no
/// reflection to derive them from the class.
abstract class McpServerTool {
  /// A tool.
  const McpServerTool();

  /// A tool built from functions, for small tools and tests.
  const factory McpServerTool.from({
    required String name,
    required String description,
    required FutureOr<Object?> Function(ValidatedData input, McpContext context)
    handle,
    String? title,
    Map<String, Object> rules,
    McpToolAnnotations? annotations,
    Map<String, Object?>? outputSchema,
    FutureOr<bool> Function(McpContext context)? authorize,
  }) = _FunctionTool;

  /// The tool's name: 1 to 128 letters, digits, `_`, `-` and `.`.
  String get name;

  /// A name for people.
  String? get title => null;

  /// What the tool does, for the model.
  String get description;

  /// The validation rules of the arguments (`'email': 'required|email'`),
  /// as `request.validate` takes them: strings, `Rule`s or builders,
  /// dotted keys and `*` wildcards.
  Map<String, Object> get rules => const <String, Object>{};

  /// Custom validation messages (`'email.required': '...'`).
  Map<String, String> get messages => const <String, String>{};

  /// Display names of the arguments in validation messages.
  Map<String, String> get attributes => const <String, String>{};

  /// Hints for the client.
  McpToolAnnotations? get annotations => null;

  /// The JSON Schema of the `structuredContent` this tool returns, if it
  /// declares one (since 2025-06-18): [handle] then returns a map or an
  /// `McpToolResult.structured`. `rulesToJsonSchema` writes one from rules.
  Map<String, Object?>? get outputSchema => null;

  /// Whether the caller may see and call this tool; a tool that says no
  /// is left out of `tools/list` and is unknown to `tools/call`.
  FutureOr<bool> authorize(McpContext context) => true;

  /// Answers a call with the validated [input]: an `McpToolResult`,
  /// `McpContent` or a list of it, a string (text), a map (structured
  /// content, with its JSON as text) or another JSON value (its text).
  FutureOr<Object?> handle(ValidatedData input, McpContext context);
}

final class _FunctionTool extends McpServerTool {
  const _FunctionTool({
    required this.name,
    required this.description,
    required this._handle,
    this.title,
    this.rules = const <String, Object>{},
    this.annotations,
    this.outputSchema,
    this._authorize,
  });

  @override
  final String name;

  @override
  final String description;

  @override
  final String? title;

  @override
  final Map<String, Object> rules;

  @override
  final McpToolAnnotations? annotations;

  @override
  final Map<String, Object?>? outputSchema;

  final FutureOr<Object?> Function(ValidatedData, McpContext) _handle;
  final FutureOr<bool> Function(McpContext)? _authorize;

  @override
  FutureOr<bool> authorize(McpContext context) =>
      _authorize?.call(context) ?? true;

  @override
  FutureOr<Object?> handle(ValidatedData input, McpContext context) =>
      _handle(input, context);
}

/// A resource at a fixed URI (`resources/list`, `resources/read`).
///
/// [read] returns a string (text of [mimeType]), bytes (`List<int>`,
/// binary), an `McpResourceContents` or a list of them, or another JSON
/// value (its JSON, `application/json`).
abstract class McpServerResource {
  /// A resource.
  const McpServerResource();

  /// A resource built from functions.
  const factory McpServerResource.from({
    required String uri,
    required String name,
    required FutureOr<Object?> Function(McpContext context) read,
    String? title,
    String? description,
    String? mimeType,
    FutureOr<bool> Function(McpContext context)? authorize,
  }) = _FunctionResource;

  /// Its URI (`docs://catalog/overview`).
  String get uri;

  /// Its name.
  String get name;

  /// A name for people.
  String? get title => null;

  /// What it holds.
  String? get description => null;

  /// Its media type.
  String? get mimeType => 'text/plain';

  /// Whether the caller may see and read it; one that says no is left out
  /// of `resources/list` and is not found by `resources/read`.
  FutureOr<bool> authorize(McpContext context) => true;

  /// Its contents.
  FutureOr<Object?> read(McpContext context);
}

final class _FunctionResource extends McpServerResource {
  const _FunctionResource({
    required this.uri,
    required this.name,
    required this._read,
    this.title,
    this.description,
    this.mimeType = 'text/plain',
    this._authorize,
  });

  @override
  final String uri;

  @override
  final String name;

  @override
  final String? title;

  @override
  final String? description;

  @override
  final String? mimeType;

  final FutureOr<Object?> Function(McpContext) _read;
  final FutureOr<bool> Function(McpContext)? _authorize;

  @override
  FutureOr<bool> authorize(McpContext context) =>
      _authorize?.call(context) ?? true;

  @override
  FutureOr<Object?> read(McpContext context) => _read(context);
}

/// Resources whose URIs follow a template (`resources/templates/list`):
/// `resources/read` of a URI that matches [uriTemplate] validates its
/// variables against [rules] and calls [read] with them.
///
/// A URI that matches no template and no resource is `-32002` (resource
/// not found); one whose variables fail [rules] is `-32602` with the
/// errors.
abstract class McpServerResourceTemplate {
  /// A resource template.
  McpServerResourceTemplate();

  /// Its RFC 6570 template (`docs://products/{sku}`): see [McpUriTemplate].
  String get uriTemplate;

  /// Its name.
  String get name;

  /// A name for people.
  String? get title => null;

  /// What its resources hold.
  String? get description => null;

  /// Their media type.
  String? get mimeType => 'text/plain';

  /// Validation rules of the template's variables (`'sku': 'alpha_dash'`).
  Map<String, Object> get rules => const <String, Object>{};

  /// Whether the caller may see and read these resources.
  FutureOr<bool> authorize(McpContext context) => true;

  /// The contents of the resource at [uri], whose variables are [params].
  FutureOr<Object?> read(String uri, ValidatedData params, McpContext context);

  /// The parsed [uriTemplate].
  late final McpUriTemplate parsedTemplate = McpUriTemplate(uriTemplate);
}

/// A prompt template a user picks in the client (`prompts/list`,
/// `prompts/get`).
///
/// Its arguments are the top-level keys of [rules] (required when the
/// rules say `required`), described by [argumentDescriptions]; the values
/// a client sends are validated before [handle] runs. [handle] returns a
/// string (one user message), an `McpPromptMessage`, a list of them or an
/// `McpPromptResult`.
abstract class McpServerPrompt {
  /// A prompt.
  const McpServerPrompt();

  /// Its name.
  String get name;

  /// A name for people.
  String? get title => null;

  /// What it is for.
  String? get description => null;

  /// Validation rules of its arguments; MCP sends every argument as a
  /// string.
  Map<String, Object> get rules => const <String, Object>{};

  /// What each argument means.
  Map<String, String> get argumentDescriptions => const <String, String>{};

  /// Whether the caller may see and use it.
  FutureOr<bool> authorize(McpContext context) => true;

  /// The messages of the prompt for [arguments].
  FutureOr<Object?> handle(ValidatedData arguments, McpContext context);

  /// The `arguments` of `prompts/list`: one per top-level rule key.
  List<Map<String, Object?>> describeArguments() {
    final parsed = RuleParser.parseMap(rules);
    final names = <String>[];
    for (final key in parsed.keys) {
      final top = key.split('.').first;
      if (top != '*' && !names.contains(top)) {
        names.add(top);
      }
    }
    return [
      for (final name in names)
        <String, Object?>{
          'name': name,
          'description': ?argumentDescriptions[name],
          'required': (parsed[name] ?? const <Rule>[]).any(
            (rule) => rule is RequiredRule,
          ),
        },
    ];
  }
}
