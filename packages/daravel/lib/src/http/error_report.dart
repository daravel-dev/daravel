import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:stack_trace/stack_trace.dart';

import '../database/query_executor.dart';
import '../foundation/config.dart';
import '../foundation/container.dart';
import '../foundation/exceptions.dart';
import '../foundation/url_redaction.dart';
import '../foundation/version.dart';
import 'request.dart';

/// A fix the developer can apply, shown on the `APP_DEBUG` error page and
/// in its JSON (Ignition's solutions): from the exception itself
/// ([ProvidesSolution]), from a provider registered with
/// `ExceptionHandler.solution<T>()`, or built in (a missing binding, a
/// missing table, a missing `APP_KEY`).
final class Solution {
  /// A fix titled [title], explained by [description], with the [command]
  /// to run and the [docs] to read, when there are.
  const Solution(
    this.title, {
    required this.description,
    this.command,
    this.docs,
  });

  /// What to do, in a few words.
  final String title;

  /// Why, and how.
  final String description;

  /// A command that applies it (`dartisan migrate`).
  final String? command;

  /// A page that explains it.
  final Uri? docs;

  /// `title`, `description`, and `command` and `docs` when set.
  Map<String, Object?> toJson() => <String, Object?>{
    'title': title,
    'description': description,
    'command': ?command,
    if (docs case final docs?) 'docs': '$docs',
  };
}

/// An exception that names its own fixes ([Solution]s), shown on the
/// `APP_DEBUG` error page.
abstract interface class ProvidesSolution {
  /// The fixes for this exception.
  List<Solution> get solutions;
}

/// Fixes for an exception of type [T] raised by [request]
/// (`ExceptionHandler.solution<T>()`).
typedef SolutionProvider<T extends Object> = List<Solution> Function(
  T error,
  Request request,
);

/// Reads the source of a stack frame for the excerpts of the `APP_DEBUG`
/// error page: the lines of the file at [lines]'s URI, or null when it
/// cannot (a compiled executable away from its sources).
abstract interface class SourceLocator {
  /// The lines of the source at [uri] (`file:` or `package:`), or null.
  List<String>? lines(Uri uri);
}

/// The [SourceLocator] of a running program: `file:` URIs from the file
/// system, `package:` URIs through the isolate's package configuration.
/// Null for anything it cannot read, `dart:` libraries and packages it
/// cannot resolve included (`dart compile exe` resolves none); it never
/// throws.
final class PackageSourceLocator implements SourceLocator {
  /// The locator of this isolate.
  const PackageSourceLocator();

  @override
  List<String>? lines(Uri uri) {
    try {
      final file = switch (uri.scheme) {
        'file' => uri,
        'package' => Isolate.resolvePackageUriSync(uri),
        _ => null,
      };
      if (file == null || file.scheme != 'file') {
        return null;
      }
      final source = File.fromUri(file);
      return source.existsSync() ? source.readAsLinesSync() : null;
    } on Object {
      return null;
    }
  }
}

/// The queries of the current request, job or command, kept for the
/// `APP_DEBUG` error page while `APP_DEBUG` is on (the first [limit]).
final class DebugQueryLog {
  DebugQueryLog._();

  /// The most queries kept per scope; later ones are counted.
  static const int limit = 100;

  /// The queries kept, in the order they ran.
  final List<QueryExecuted> queries = <QueryExecuted>[];

  /// The queries left out past [limit].
  int dropped = 0;

  /// Keeps [event] in the current scope's log (a query listener).
  static void record(QueryExecuted event) {
    final scope = Container.currentOrNull?.currentScope;
    // A query left behind by a request whose answer is out: no error page
    // will show it.
    if (scope == null || scope.disposed) {
      return;
    }
    var log = scope.record<DebugQueryLog>();
    if (log == null) {
      log = DebugQueryLog._();
      scope.putRecord<DebugQueryLog>(log);
    }
    if (log.queries.length < limit) {
      log.queries.add(event);
    } else {
      log.dropped++;
    }
  }

  /// The log of the current scope, if it ran any query.
  static DebugQueryLog? current() =>
      Container.currentOrNull?.currentScope?.record<DebugQueryLog>();
}

/// One frame of the stack trace on the error page.
final class ErrorFrame {
  /// A frame at [uri]:[line]:[column] in [member].
  const ErrorFrame({
    required this.uri,
    required this.file,
    required this.line,
    required this.column,
    required this.member,
    required this.application,
    this.excerpt = const <(int, String)>[],
  });

  /// The library of the frame.
  final Uri uri;

  /// [uri] as shown: a path under the working directory relative to it.
  final String file;

  /// The line, when known.
  final int? line;

  /// The column, when known.
  final int? column;

  /// The function or method.
  final String member;

  /// Whether it is the application's code: not the Dart SDK's, not a
  /// Daravel package's, not the test runner's.
  final bool application;

  /// The lines around [line], numbered, when the source was readable.
  final List<(int, String)> excerpt;

  /// `file:line`, or [file] alone.
  String get location => line == null ? file : '$file:$line';

  /// The frame for the JSON body: where it is, never its source.
  Map<String, Object?> toJson() => <String, Object?>{
    'file': file,
    'line': line,
    'column': column,
    'member': member,
    'application': application,
  };
}

/// What the `APP_DEBUG` error page shows of an exception, built only while
/// `APP_DEBUG` is on.
final class ErrorReport {
  ErrorReport._({
    required this.exception,
    required this.message,
    required this.frames,
    required this.droppedFrames,
    required this.request,
    required this.queries,
    required this.droppedQueries,
    required this.solutions,
    required this.app,
  });

  /// The most frames shown; the rest are counted.
  static const int frameLimit = 50;

  /// The frames whose source is read (the first ones not in the SDK).
  static const int excerptLimit = 10;

  /// Lines shown before and after the failing one.
  static const int context = 7;

  /// The longest message and line of source kept, in characters.
  static const int messageLimit = 20000;
  static const int _lineLimit = 400;
  static const int _valueLimit = 2000;

  /// Packages whose frames are not the application's: ours, by name, since an
  /// application may be called `daravel_shop`, and those that run a test.
  static const Set<String> _infrastructure = {
    'daravel',
    'daravel_activitylog',
    'daravel_excel',
    'daravel_google',
    'daravel_horizon',
    'daravel_lints',
    'daravel_lints_plugin',
    'daravel_livekit',
    'daravel_log_viewer',
    'daravel_mcp',
    'daravel_medialibrary',
    'daravel_mysql',
    'daravel_native',
    'daravel_payments',
    'daravel_permission',
    'daravel_postgres',
    'daravel_pulse',
    'daravel_redis',
    'daravel_reverb',
    'daravel_reverb_client',
    'daravel_s3',
    'daravel_scout',
    'daravel_session',
    'daravel_sqlite',
    'daravel_teobiefy',
    'daravel_teorion',
    'daravel_test',
    'dartisan_cli',
    'async',
    'stack_trace',
    'stream_channel',
    'test',
    'test_api',
    'test_core',
    'matcher',
  };

  /// The exception's type.
  final String exception;

  /// What it says (`toString()`), cut at [messageLimit].
  final String message;

  /// The frames, the innermost first.
  final List<ErrorFrame> frames;

  /// Frames left out past [frameLimit].
  final int droppedFrames;

  /// The request: method, URL (secrets masked), headers (sensitive ones
  /// masked), the route.
  final Map<String, Object?> request;

  /// The queries the request ran.
  final List<Map<String, Object?>> queries;

  /// Queries left out past [DebugQueryLog.limit].
  final int droppedQueries;

  /// The fixes.
  final List<Solution> solutions;

  /// The application: name, environment, versions.
  final Map<String, Object?> app;

  /// The frame the page opens on: the first of the application's, or the
  /// first.
  ErrorFrame? get top =>
      frames.where((frame) => frame.application).firstOrNull ??
      frames.firstOrNull;

  /// The report of [error] thrown at [stackTrace] while handling
  /// [request]: sources read through [sources] (a failing read leaves the
  /// excerpt out), queries from [queries].
  static ErrorReport build(
    Object error,
    StackTrace stackTrace,
    Request request, {
    required SourceLocator sources,
    required List<Solution> solutions,
    DebugQueryLog? queries,
  }) {
    final parsed = Trace.from(stackTrace).frames;
    final frames = <ErrorFrame>[];
    final cache = <Uri, List<String>?>{};
    var excerpts = 0;
    for (final frame in parsed.take(frameLimit)) {
      if (frame is UnparsedFrame) {
        continue;
      }
      final line = frame.line;
      final wanted = !frame.isCore && line != null && excerpts < excerptLimit;
      List<(int, String)> excerpt = const [];
      if (wanted) {
        excerpts++;
        final lines = cache.putIfAbsent(frame.uri, () {
          try {
            return sources.lines(frame.uri);
          } on Object {
            return null;
          }
        });
        if (lines != null && line <= lines.length) {
          final first = (line - context).clamp(1, lines.length);
          final last = (line + context).clamp(1, lines.length);
          excerpt = [
            for (var number = first; number <= last; number++)
              (number, _cut(lines[number - 1], _lineLimit)),
          ];
        }
      }
      frames.add(
        ErrorFrame(
          uri: frame.uri,
          file: _display(frame.uri),
          line: line,
          column: frame.column,
          member: frame.member ?? '<unknown>',
          application: _isApplication(frame),
          excerpt: excerpt,
        ),
      );
    }
    return ErrorReport._(
      exception: error.runtimeType.toString(),
      message: _cut('$error', messageLimit),
      frames: frames,
      droppedFrames: parsed.length > frameLimit
          ? parsed.length - frameLimit
          : 0,
      request: _request(request),
      queries: [
        for (final query in queries?.queries ?? const <QueryExecuted>[])
          <String, Object?>{
            'sql': _cut(query.sql, _valueLimit),
            'bindings': [for (final value in query.bindings) _binding(value)],
            'time_ms': query.time.inMicroseconds / 1000,
            'connection': query.connectionName,
          },
      ],
      droppedQueries: queries?.dropped ?? 0,
      solutions: solutions,
      app: _app(),
    );
  }

  static bool _isApplication(Frame frame) {
    final package = frame.package;
    return !frame.isCore && !_infrastructure.contains(package);
  }

  /// What a terminal shows above the stack trace of [error]: the first frame
  /// of the application with its line of source, as far as [sources] can
  /// read it, and the commands of the built-in fixes. Never fails.
  static List<String> terminalNotes(
    Object error,
    StackTrace stackTrace,
    SourceLocator sources,
  ) {
    final notes = <String>[];
    try {
      final frame = Trace.from(stackTrace).frames
          .where((frame) => frame is! UnparsedFrame && _isApplication(frame))
          .firstOrNull;
      if (frame != null) {
        final line = frame.line;
        final file = _display(frame.uri);
        notes.add('at ${line == null ? file : '$file:$line'}');
        final lines = line == null ? null : sources.lines(frame.uri);
        if (line != null && lines != null && line <= lines.length) {
          notes.add('    ${_cut(lines[line - 1].trim(), _lineLimit)}');
        }
      }
    } on Object {
      // The notes are a help: the trace below says where it was.
    }
    return [
      ...notes,
      for (final fix in builtIn(error))
        if (fix.command case final command?) 'run: $command',
    ];
  }

  /// The report for the JSON body: Laravel's `file` and `line` (of [top]),
  /// then `frames`, each a place without its source. The source, the
  /// request, the queries and the solutions are the page's only: a JSON
  /// body often ends up in an API client's logs.
  Map<String, Object?> toJson() => <String, Object?>{
    'file': top?.file,
    'line': top?.line,
    'frames': [for (final frame in frames) frame.toJson()],
  };

  /// A copy with less in it, for a page that came out too large.
  ErrorReport compact() => ErrorReport._(
    exception: exception,
    message: _cut(message, 4000),
    frames: [
      for (final (i, frame) in frames.take(20).indexed)
        identical(frame, top) || (top == null && i == 0)
            ? frame
            : ErrorFrame(
                uri: frame.uri,
                file: frame.file,
                line: frame.line,
                column: frame.column,
                member: frame.member,
                application: frame.application,
              ),
    ],
    droppedFrames:
        droppedFrames + (frames.length > 20 ? frames.length - 20 : 0),
    request: request,
    queries: queries.take(20).toList(),
    droppedQueries:
        droppedQueries + (queries.length > 20 ? queries.length - 20 : 0),
    solutions: solutions,
    app: app,
  );

  static String _cut(String value, int limit) => value.length <= limit
      ? value
      : '${value.substring(0, limit)}… (${value.length - limit} more '
            'characters)';

  static String _display(Uri uri) {
    if (uri.scheme != 'file') {
      return '$uri';
    }
    final path = uri.toFilePath();
    final base = Directory.current.path;
    final prefix = base.endsWith(Platform.pathSeparator)
        ? base
        : '$base${Platform.pathSeparator}';
    return path.startsWith(prefix) ? path.substring(prefix.length) : path;
  }

  /// A binding's type and size, never its value: which column a value
  /// goes to cannot be known, so a password or a token would show.
  static String _binding(Object? value) => switch (value) {
    null => 'null',
    bool() => 'bool',
    int() => 'int',
    double() => 'double',
    String() => 'string(${value.length})',
    Uint8List() => 'bytes(${value.length})',
    DateTime() => 'datetime',
    _ => value.runtimeType.toString(),
  };

  static Map<String, Object?> _request(Request request) {
    final route = request.route;
    // The values of route parameters named like a secret
    // (`/reset/{token}`), masked in the path and URL by their structure:
    // a segment or query value that is one, whole, and inside one only
    // when it is long enough not to hit an id, the port or `api` by
    // chance. Never a query key, the host or port.
    final secrets = <String>[
      for (final MapEntry(:key, :value) in request.routeParams.entries)
        if (isSensitiveKeyName(key) && value.isNotEmpty) value,
    ]..sort((a, b) => b.length.compareTo(a.length));
    final redacted = redactUrl(
      request.uri.hasQuery
          ? '${request.url}?${request.uri.query}'
          : request.url,
    );
    final question = redacted.indexOf('?');
    final base = question < 0 ? redacted : redacted.substring(0, question);
    final at = base.indexOf('/', base.indexOf('://') + 3);
    final maskedBase = at < 0
        ? base
        : '${base.substring(0, at)}${_maskSecretPath(base.substring(at), secrets)}';

    return <String, Object?>{
      'method': request.methodText,
      // With the query string, its secrets masked (`?token=***`).
      'url': question < 0
          ? maskedBase
          : '$maskedBase?'
                '${_maskSecretQuery(redacted.substring(question + 1), secrets)}',
      'path': _maskSecretPath(request.path, secrets),
      'id': request.id,
      'headers': <String, Object?>{
        for (final MapEntry(:key, :value) in request.headers.entries)
          key: isSensitiveKeyName(key) ? '***' : _cut(value.join(', '), 2000),
      },
      if (route != null)
        'route': <String, Object?>{
          'name': route.routeName,
          'path': route.path,
          'methods': route.methods,
          'action': route.actionName,
          // A parameter named like a secret (`/reset/{token}`) masked.
          'parameters': <String, Object?>{
            for (final MapEntry(:key, :value) in request.routeParams.entries)
              key: isSensitiveKeyName(key) ? '***' : value,
          },
        },
    };
  }

  static Map<String, Object?> _app() {
    AppConfig? config;
    try {
      config = Container.currentOrNull
          ?.tryMake<ConfigRepository>()
          ?.section<AppConfig>();
    } on Object {
      config = null;
    }
    return <String, Object?>{
      'name': config?.name,
      'env': config?.env,
      'daravel': daravelVersion,
      'dart': Platform.version.split(' ').first,
      'os': Platform.operatingSystem,
    };
  }

  /// The built-in fixes for [error]: a missing binding, a missing table, an
  /// application key that is missing or cannot be used.
  static List<Solution> builtIn(Object error) => switch (error) {
    BindingResolutionException(:final key, :final scope) => [
      Solution(
        'Bind $key in the container',
        description:
            'Nothing is bound to $key'
            '${scope == null ? '' : ' (in the $scope scope)'}. Register it '
            'in bootstrap/app.dart with withBindings((container) => '
            'container.singleton<...>((c) => ...)), or in the register() '
            'of a service provider.',
      ),
    ],
    QueryException(:final message) when _missingTable(message) != null => [
      Solution(
        'Run the migrations',
        description:
            'The table ${_missingTable(message)} does not exist: run the '
            'migrations, or check the table name.',
        command: 'dartisan migrate',
      ),
    ],
    DaravelException(:final message) || StateError(:final message)
        when _missingKey.any(message.startsWith) =>
      const [
        Solution(
          'Generate an application key',
          description:
              'Encryption, sessions, signed URLs and tokens need APP_KEY, '
              'which is not set. The command writes one to .env; then start '
              'the server again.',
          command: 'dartisan key:generate',
        ),
      ],
    // The boot refuses such an APP_KEY itself.
    DaravelException(:final message)
        when message.startsWith('APP_KEY must be a base64') =>
      const [
        Solution(
          'Correct the application keys',
          description:
              'APP_KEY is `base64:` followed by 32 bytes in base64, and so is '
              'each of APP_PREVIOUS_KEYS (separated by commas), which may '
              'leave `base64:` out. The boot checks APP_KEY, so look at '
              'APP_PREVIOUS_KEYS in .env first: correct the entry that is '
              'not, or remove it when nothing is encrypted with it.',
        ),
      ],
    _ => const <Solution>[],
  };

  /// How our messages that ask for a key begin: `Crypt`, signed URLs, JWT
  /// guards.
  static const List<String> _missingKey = [
    'APP_KEY is not set; ',
    'Signed URLs require APP_KEY (',
    'JWT guards need JWT_SECRET (or APP_KEY)',
  ];

  static final RegExp _missingTablePattern = RegExp(
    r'''no such table: ([\w.]+)|relation "([^"]+)" does not exist|Table '([^']+)' doesn't exist''',
  );

  static String? _missingTable(String message) {
    final match = _missingTablePattern.firstMatch(message);
    return match == null ? null : match[1] ?? match[2] ?? match[3];
  }
}

/// The length from which a secret is masked inside a path segment or
/// query value, not only as the whole of one: shorter, it would hit
/// other text by chance (a token `5` in the port, `a` in `api`).
const int _secretInsideFrom = 6;

/// [path] with [secrets] (longest first) masked as `***`: a run of whole
/// segments equal to one (a wildcard's value holds `/`), raw or
/// percent-decoded, and inside a segment one of [_secretInsideFrom]
/// characters or more.
String _maskSecretPath(String path, List<String> secrets) {
  if (secrets.isEmpty) {
    return path;
  }
  final segments = path.split('/');
  final decoded = [for (final segment in segments) _decode(segment)];
  for (final secret in secrets) {
    final parts = secret.split('/');
    for (var i = 0; i + parts.length <= segments.length; i++) {
      var whole = true;
      for (var j = 0; j < parts.length && whole; j++) {
        whole = decoded[i + j] == parts[j] || segments[i + j] == parts[j];
      }
      if (whole) {
        segments.replaceRange(i, i + parts.length, ['***']);
        decoded.replaceRange(i, i + parts.length, ['***']);
      }
    }
  }
  for (var i = 0; i < segments.length; i++) {
    segments[i] = _maskInside(segments[i], secrets);
  }
  final masked = segments.join('/');
  // The value of a wildcard, split otherwise than the path is: the router
  // drops empty segments, and an encoded `/` splits the value only.
  final plain = _decodeLoosely(masked).replaceAll(_slashes, '/');
  final left = secrets.any(
    (s) =>
        s.length >= _secretInsideFrom && s.contains('/') && plain.contains(s),
  );
  return left ? '/***' : masked;
}

/// The query string [query] with the values equal to one of [secrets]
/// masked, and those holding a long one ([_secretInsideFrom]); keys stay.
String _maskSecretQuery(String query, List<String> secrets) {
  if (secrets.isEmpty) {
    return query;
  }
  return query
      .split('&')
      .map((pair) {
        final equals = pair.indexOf('=');
        if (equals < 0) {
          return pair;
        }
        final value = pair.substring(equals + 1);
        final plain = _decode(value.replaceAll('+', ' '));
        final masked = secrets.any((s) => s == plain || s == value)
            ? '***'
            : _maskInside(value, secrets, query: true);
        return '${pair.substring(0, equals + 1)}$masked';
      })
      .join('&');
}

/// [raw] (a path segment, or with [query] a value of the query string)
/// with every one of [secrets] of [_secretInsideFrom] characters or more
/// masked, however it is encoded.
String _maskInside(String raw, List<String> secrets, {bool query = false}) {
  if (raw == '***') {
    return raw;
  }
  final long = [
    for (final secret in secrets)
      if (secret.length >= _secretInsideFrom) secret,
  ];
  var text = raw;
  for (final secret in long) {
    for (final form in {secret, Uri.encodeComponent(secret)}) {
      text = text.replaceAll(form, '***');
    }
  }
  // What is left may hold one encoded otherwise than encodeComponent would
  // (`%74ok`, `%2f`): masked in the decoded text, encoded again. Text that
  // holds one only once it is decoded again (a URL inside the URL) is
  // masked whole.
  var plain = _decodeLoosely(query ? text.replaceAll('+', ' ') : text);
  if (plain == text) {
    return text;
  }
  if (long.any(plain.contains)) {
    for (final secret in long) {
      plain = plain.replaceAll(secret, '***');
    }
    text = Uri.encodeComponent(plain);
  }
  for (var i = 0; i < 3; i++) {
    plain = _decodeLoosely(plain);
    final spaced = plain.replaceAll('+', ' ');
    if (long.any((s) => plain.contains(s) || spaced.contains(s))) {
      return '***';
    }
  }
  return text;
}

/// [text] with every percent-encoded byte decoded, whatever stands beside
/// it: where [_decode] gives up, this still finds what is hidden in it.
String _decodeLoosely(String text) => text.replaceAllMapped(
  _encodedBytes,
  (match) => utf8.decode([
    for (var i = match.start + 1; i < match.end; i += 3)
      int.parse(text.substring(i, i + 2), radix: 16),
  ], allowMalformed: true),
);

final RegExp _slashes = RegExp('/+');

final RegExp _encodedBytes = RegExp('(?:%[0-9A-Fa-f]{2})+');

String _decode(String text) {
  try {
    return Uri.decodeComponent(text);
  } on ArgumentError {
    return text;
  } on FormatException {
    return text;
  }
}
