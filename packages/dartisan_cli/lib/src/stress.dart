import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:args/args.dart';
import 'package:args/command_runner.dart';
import 'package:daravel/daravel.dart' show daravelVersion, usableProcessors;

/// One kind of request `test:stress` sends, and the statuses it expects.
final class StressScenario {
  /// A request `test:stress` sends over and over.
  const StressScenario({
    required this.name,
    required this.description,
    required this.path,
    this.method = 'GET',
    this.headers = const {},
    this.body,
    this.expected = const {200},
    this.public = true,
    this.publicDescription,
  });

  /// The scenario's name.
  final String name;

  /// What it measures.
  final String description;

  /// The HTTP method.
  final String method;

  /// The path.
  final String path;

  /// The request headers.
  final Map<String, String> headers;

  /// The request body.
  final String? body;

  /// Statuses that count as answered as intended (`{422, 429}` for a
  /// rate-limited login); anything else is an error.
  final Set<int> expected;

  /// Whether [path] may appear in a public export (not for routes given
  /// with `--path` or `--scenario-file`, which may name internals).
  final bool public;

  /// What a public export says instead of [description] when [public] is
  /// false; null for "`<method>` of a route given with --path".
  final String? publicDescription;

  /// [headers] as reports show them: the values of `accept`,
  /// `accept-encoding`, `accept-language`, `content-type` and
  /// `user-agent` (whatever the case); every other value is written
  /// `[redacted]`, since any other header may carry a token, a signature or
  /// a password.
  Map<String, String> get redactedHeaders => {
    for (final MapEntry(:key, :value) in headers.entries)
      key: _shownHeaders.contains(key.toLowerCase()) ? value : '[redacted]',
  };

  static const Set<String> _shownHeaders = {
    'accept',
    'accept-encoding',
    'accept-language',
    'content-type',
    'user-agent',
  };
}

/// One round of one scenario.
final class StressRound {
  /// One round of a scenario.
  StressRound({
    required this.elapsed,
    required this.latenciesUs,
    required this.statuses,
  });

  /// How long the round took.
  final Duration elapsed;

  /// Each request's latency, in microseconds.
  final List<int> latenciesUs;

  /// Status → count; 0 counts requests that got no response.
  final Map<int, int> statuses;

  /// The requests of the round.
  int get requests => latenciesUs.length;

  /// Requests per second.
  double get rps => requests / (elapsed.inMicroseconds / 1e6);
}

/// The rounds of a scenario, summarised.
final class StressResult {
  /// The [rounds] of [scenario].
  StressResult(this.scenario, this.rounds);

  /// The scenario.
  final StressScenario scenario;

  /// Its rounds.
  final List<StressRound> rounds;

  late final List<int> _sorted = [
    for (final round in rounds) ...round.latenciesUs,
  ]..sort();

  /// The number of responses by status code.
  late final Map<int, int> statuses = () {
    final all = <int, int>{};
    for (final round in rounds) {
      round.statuses.forEach((k, v) => all[k] = (all[k] ?? 0) + v);
    }
    return all;
  }();

  /// The requests of every round.
  int get requests => _sorted.length;

  /// The mean requests per second of the rounds.
  double get rpsMean =>
      rounds.map((r) => r.rps).reduce((a, b) => a + b) / rounds.length;

  /// The sample standard deviation of the rounds' throughput (0 for one).
  double get rpsStdev {
    if (rounds.length < 2) {
      return 0;
    }
    final mean = rpsMean;
    final sum = rounds
        .map((r) => math.pow(r.rps - mean, 2))
        .reduce((a, b) => a + b);
    return math.sqrt(sum / (rounds.length - 1));
  }

  /// The [q] quantile of the latencies in milliseconds (nearest rank).
  double quantileMs(double q) {
    if (_sorted.isEmpty) {
      return 0;
    }
    final rank = (q * _sorted.length).ceil().clamp(1, _sorted.length);
    return _sorted[rank - 1] / 1000;
  }

  /// Responses with a 5xx status.
  int get serverErrors => statuses.entries
      .where((e) => e.key >= 500)
      .fold(0, (sum, e) => sum + e.value);

  /// Requests without a response (refused, reset, timed out).
  int get connectionErrors => statuses[0] ?? 0;

  /// Responses with a status the scenario does not expect, 5xx included.
  int get unexpected => statuses.entries
      .where((e) => e.key != 0 && !scenario.expected.contains(e.key))
      .fold(0, (sum, e) => sum + e.value);

  /// Those of [unexpected] below 500, which [serverErrors] does not count.
  int get _unexpectedBelow500 => statuses.entries
      .where((e) => e.key < 500)
      .where((e) => e.key != 0 && !scenario.expected.contains(e.key))
      .fold(0, (sum, e) => sum + e.value);

  /// Responses with an unexpected status, and connection errors.
  int get errors => unexpected + connectionErrors;

  /// The result as JSON; [public] leaves out the host.
  Map<String, Object?> toJson({bool public = false}) => {
    'scenario': scenario.name,
    if (!public || scenario.public) ...{
      'method': scenario.method,
      'path': scenario.path,
    },
    // A route given with --path or --scenario-file may name internals: not
    // in a public report.
    'description': public && !scenario.public
        ? scenario.publicDescription ??
              '${scenario.method} of a route given with --path'
        : scenario.description,
    // Never published; tokens and cookies redacted in the private report.
    if (!public) ...{
      'expected': scenario.expected.toList()..sort(),
      'headers': scenario.redactedHeaders,
    },
    'rounds': rounds.length,
    'requests': requests,
    'rps_mean': _round(rpsMean),
    'rps_stdev': _round(rpsStdev),
    if (!public) 'rps_rounds': [for (final r in rounds) _round(r.rps)],
    'latency_ms': {
      'p50': _round(quantileMs(.50)),
      'p90': _round(quantileMs(.90)),
      'p95': _round(quantileMs(.95)),
      'p99': _round(quantileMs(.99)),
      'max': _round(quantileMs(1)),
    },
    'statuses': public
        ? _classes(statuses)
        : {for (final e in statuses.entries) '${e.key}': e.value},
    'server_errors': serverErrors,
    'errors': errors,
  };

  static Map<String, int> _classes(Map<int, int> statuses) {
    final classes = <String, int>{};
    statuses.forEach((status, count) {
      final key = status == 0 ? 'no_response' : '${status ~/ 100}xx';
      classes[key] = (classes[key] ?? 0) + count;
    });
    return classes;
  }

  static double _round(double value) => (value * 100).roundToDouble() / 100;
}

/// Sends [requests] requests of [scenario] to [base] from [concurrency]
/// connections spread over [isolates] isolates.
///
/// A server that is silent for [timeout], before its answer or in the middle
/// of it, gave none: the request counts as a connection error and the next one
/// is sent.
///
/// Redirects are not followed; `scenario.path` is resolved against [base]
/// as given, so keeping it on the origin is the caller's job.
Future<StressRound> runStressRound(
  Uri base,
  StressScenario scenario, {
  required int requests,
  required int concurrency,
  int isolates = 1,
  Duration timeout = const Duration(seconds: 30),
}) async {
  final parts = math.max(1, math.min(isolates, concurrency));
  final url = base.resolve(scenario.path).toString();
  final method = scenario.method;
  final headers = scenario.headers;
  final body = scenario.body;
  final stopwatch = Stopwatch()..start();
  final results = await Future.wait([
    for (var i = 0; i < parts; i++)
      () {
        final share = requests ~/ parts + (i < requests % parts ? 1 : 0);
        final connections =
            concurrency ~/ parts + (i < concurrency % parts ? 1 : 0);
        return parts == 1
            ? _drive(url, method, headers, body, share, connections, timeout)
            : Isolate.run(
                () => _drive(
                  url,
                  method,
                  headers,
                  body,
                  share,
                  connections,
                  timeout,
                ),
              );
      }(),
  ]);
  stopwatch.stop();
  final latencies = <int>[];
  final statuses = <int, int>{};
  for (final (part, counts) in results) {
    latencies.addAll(part);
    counts.forEach((k, v) => statuses[k] = (statuses[k] ?? 0) + v);
  }
  return StressRound(
    elapsed: stopwatch.elapsed,
    latenciesUs: latencies,
    statuses: statuses,
  );
}

Future<(List<int>, Map<int, int>)> _drive(
  String url,
  String method,
  Map<String, String> headers,
  String? body,
  int requests,
  int connections,
  Duration timeout,
) async {
  final client = HttpClient()
    ..maxConnectionsPerHost = connections
    ..connectionTimeout = const Duration(seconds: 10);
  final uri = Uri.parse(url);
  final bytes = body == null ? null : utf8.encode(body);
  final latencies = <int>[];
  final statuses = <int, int>{};
  var sent = 0;
  Future<void> loop() async {
    while (sent < requests) {
      sent++;
      final watch = Stopwatch()..start();
      var status = 0;
      HttpClientRequest? request;
      try {
        request = await client.openUrl(method, uri);
        // The target is measured, and a header is never sent elsewhere.
        request.followRedirects = false;
        headers.forEach(request.headers.set);
        if (bytes != null) {
          request.contentLength = bytes.length;
          request.add(bytes);
        }
        final response = await request.close().timeout(timeout);
        // Each part of the body in time: a long one may last longer.
        await response.timeout(timeout).drain<void>();
        status = response.statusCode;
      } on Object {
        // A request left open would keep its connection slot, and the
        // round would wait for it for good.
        request?.abort();
        status = 0;
      }
      latencies.add(watch.elapsedMicroseconds);
      statuses[status] = (statuses[status] ?? 0) + 1;
    }
  }

  await Future.wait([
    for (var i = 0; i < math.max(1, connections); i++) loop(),
  ]);
  client.close(force: true);
  return (latencies, statuses);
}

/// The `token` of the JSON object [answer] is, or null.
Object? _tokenIn(String answer) {
  try {
    final decoded = jsonDecode(answer);
    return decoded is Map ? decoded['token'] : null;
  } on FormatException {
    return null;
  }
}

/// The scenarios `test:stress` can run against [base], found by probing
/// it: the health check, `/api/ping`, a 404, `/api/auth/me` with the token
/// of a synthetic user it registers, a rate-limited login, and [paths].
/// The probes follow no redirect: a health check that redirects is left
/// out with a note that gives its status, not where it leads.
/// A probe without its whole answer after [timeout] throws a
/// [TimeoutException].
Future<(List<StressScenario>, List<String>)> discoverScenarios(
  Uri base, {
  List<String> paths = const [],
  DateTime? now,
  Duration timeout = const Duration(seconds: 30),
}) async {
  const json = {
    'accept': 'application/json',
    'content-type': 'application/json',
  };
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
  final notes = <String>[];
  Future<(int, String)> send(
    String method,
    String path, {
    Map<String, String> headers = json,
    Object? body,
  }) async {
    final request = await client.openUrl(method, base.resolve(path));
    // As the rounds: a probe answered elsewhere finds nothing here.
    request.followRedirects = false;
    headers.forEach(request.headers.set);
    if (body != null) {
      request.write(jsonEncode(body));
    }
    Future<(int, String)> answer() async {
      final response = await request.close();
      const text = Utf8Decoder(allowMalformed: true);
      return (response.statusCode, await response.transform(text).join());
    }

    return answer().timeout(
      timeout,
      onTimeout: () => throw TimeoutException(
        '$method $path has no whole answer after $timeout',
      ),
    );
  }

  try {
    final scenarios = <StressScenario>[];
    final (up, _) = await send('GET', '/up');
    if (up == 200) {
      scenarios.add(
        const StressScenario(
          name: 'health',
          description: 'The health check: routing and the kernel.',
          path: '/up',
        ),
      );
    } else if (up >= 300 && up < 400) {
      // The status only: the location may carry what it should not.
      notes.add(
        'health skipped: /up answered $up; the application redirects, give '
        '--url the address it redirects to.',
      );
    }
    if ((await send('GET', '/api/ping')).$1 == 200) {
      scenarios.add(
        const StressScenario(
          name: 'ping',
          description: 'A JSON route through the API middleware.',
          path: '/api/ping',
          headers: json,
        ),
      );
    }
    scenarios.add(
      const StressScenario(
        name: 'not_found',
        description: "An unknown route: Laravel's 404 body.",
        path: '/api/stress-test-unknown-route',
        headers: json,
        expected: {404},
      ),
    );
    final stamp = (now ?? DateTime.now()).microsecondsSinceEpoch;
    final (registered, answer) = await send(
      'POST',
      '/api/auth/register',
      body: {
        'name': 'Stress Test',
        'email': 'stress_$stamp@example.test',
        'password': 'Stress-test-$stamp',
        'password_confirmation': 'Stress-test-$stamp',
      },
    );
    if (registered == 201 || registered == 200) {
      final token = _tokenIn(answer);
      if (token is String) {
        scenarios.add(
          StressScenario(
            name: 'auth_me',
            description: 'A bearer token checked and its user loaded.',
            path: '/api/auth/me',
            headers: {...json, 'authorization': 'Bearer $token'},
          ),
        );
      } else {
        notes.add(
          'auth_me skipped: registering answered $registered without a token.',
        );
      }
    } else if (registered == 429) {
      notes.add('auth_me skipped: registration is rate limited, try later.');
    } else if (registered != 404 && registered != 405) {
      notes.add('auth_me skipped: registering answered $registered.');
    }
    final (login, _) = await send(
      'POST',
      '/api/auth/login',
      body: {'email': 'stress_$stamp@example.test', 'password': 'wrong'},
    );
    if (login != 404 && login != 405) {
      scenarios.add(
        StressScenario(
          name: 'rate_limit',
          description: 'Failed logins past the limit: 422, then 429.',
          method: 'POST',
          path: '/api/auth/login',
          headers: json,
          body: jsonEncode({
            'email': 'stress_limit_$stamp@example.test',
            'password': 'wrong',
          }),
          expected: const {422, 429},
        ),
      );
    }
    for (final (i, path) in paths.indexed) {
      scenarios.add(_pathScenario(i + 1, path));
    }
    return (scenarios, notes);
  } finally {
    client.close(force: true);
  }
}

/// The headers every custom scenario starts from (`--path`,
/// `--scenario-file`), before its own.
const Map<String, String> _jsonHeaders = {
  'accept': 'application/json',
  'content-type': 'application/json',
};

/// The methods a custom scenario may send.
const List<String> _stressMethods = [
  'GET',
  'HEAD',
  'POST',
  'PUT',
  'PATCH',
  'DELETE',
  'OPTIONS',
];

/// The names of the scenarios `test:stress` finds itself, which a scenario
/// file cannot take (`rate_limit` is also spared the thresholds).
const List<String> _builtInScenarios = [
  'health',
  'ping',
  'not_found',
  'auth_me',
  'rate_limit',
];

/// A `custom_N` scenario: [path] with the method, [headers] over the JSON
/// ones, body and statuses `--method`, `--header`, `--body` and `--expect`
/// give.
StressScenario _pathScenario(
  int number,
  String path, {
  String method = 'GET',
  Map<String, String> headers = const {},
  String? body,
  Set<int> expected = const {200},
}) => StressScenario(
  name: 'custom_$number',
  description: '$method $path',
  method: method,
  path: path,
  headers: {..._jsonHeaders, ...headers},
  body: body,
  expected: expected,
  public: false,
);

/// An RFC 7230 token: what a header name and a method are made of.
final RegExp _token = RegExp(r"^[!#$%&'*+\-.^_`|~0-9A-Za-z]+$");

/// [text] when a message may repeat it: a token of at most 64 characters.
/// Anything else may be a value put in the wrong place, a token among
/// them, and is named by its position instead.
String? _shown(Object? text) =>
    text is String && text.length <= 64 && _token.hasMatch(text) ? text : null;

/// [method] in capitals, or why it is refused.
(String?, String?) _checkMethod(String method) {
  final upper = method.trim().toUpperCase();
  if (_stressMethods.contains(upper)) {
    return (upper, null);
  }
  final shown = _shown(method.trim());
  return (
    null,
    'unknown method${shown == null ? '' : ' "$shown"'}: one of '
        '${_stressMethods.join(', ')}',
  );
}

/// Why the header [name] with [value] is refused, or null. The message
/// holds neither: the caller names the header, by its name once [name]
/// passes ([_shown]) or by its position.
String? _checkHeader(String name, String value) {
  if (_shown(name) == null) {
    return 'the header name must be at most 64 letters, digits and '
        "!#\$%&'*+-.^_`|~";
  }
  if (const {
    'content-length',
    'transfer-encoding',
  }.contains(name.toLowerCase())) {
    return 'the client sets Content-Length and Transfer-Encoding itself';
  }
  if (value.trim().isEmpty) {
    return 'no value';
  }
  // HttpHeaders throws on anything else, after the request is open.
  if (!RegExp(r'^[\t\x20-\x7e]*$').hasMatch(value)) {
    return 'the value must be printable ASCII (tabs allowed)';
  }
  return null;
}

/// The headers of `--header="Name: value"` options by lower case name, or
/// [refuse] with why one is not taken: it names the header or its position,
/// never its value.
Map<String, String> requestHeaders(
  List<String> given,
  Never Function(String message) refuse,
) {
  final headers = <String, String>{};
  for (final (i, header) in given.indexed) {
    final colon = header.indexOf(':');
    if (colon < 0) {
      refuse('--header takes "Name: value": header ${i + 1} has no colon.');
    }
    final name = header.substring(0, colon).trim();
    final value = header.substring(colon + 1);
    if (_checkHeader(name, value) case final why?) {
      final shown = _shown(name);
      refuse('--header ${i + 1}${shown == null ? '' : ' ($shown)'}: $why.');
    }
    if (headers.containsKey(name.toLowerCase())) {
      refuse('--header ${i + 1} ($name) is given twice.');
    }
    headers[name.toLowerCase()] = value.trim();
  }
  return headers;
}

/// Why [path] is refused before it is resolved, or null: a space, a
/// control character or a backslash, which a URL does not hold as written
/// (`/\host` is read as `//host`, another host).
String? _checkPathText(String path) =>
    RegExp(r'[\x00-\x20\x7f\\]').hasMatch(path)
    ? 'holds a space, a control character or a backslash'
    : null;

/// Whether [path], resolved against [base] as a round resolves it, keeps
/// the scheme, host and port of [base].
bool _onOrigin(Uri base, String path) {
  try {
    final url = Uri.parse(base.resolve(path).toString());
    return url.scheme == base.scheme &&
        url.host == base.host &&
        url.port == base.port;
  } on FormatException {
    return false;
  }
}

/// [status] as an expected status, or null when it is not one of 100 to
/// 599.
int? _checkStatus(Object? status) => switch (status) {
  final int code when code >= 100 && code <= 599 => code,
  _ => null,
};

/// The scenarios of a `--scenario-file`: a JSON object whose `scenarios`
/// list holds objects with `name` and `path`, and optionally `method`
/// (`GET`), `headers` (an object of strings), `body` (a string sent as
/// written, or any other JSON value sent encoded; none with `HEAD`),
/// `expect` (a status or a list of them; `200`) and `description`.
///
/// A name is at most 64 letters, digits, `_`, `.` and `-`, and not one of
/// the built-in scenarios. A path starts with `/` (not `//`) and holds no
/// space, control character or backslash; `test:stress` also refuses one
/// that resolves off the origin of `--url`. Header names are RFC 7230
/// tokens of at most 64 characters, values printable ASCII or tabs, and
/// `Content-Length` and `Transfer-Encoding` are refused.
///
/// Each scenario sends `accept` and `content-type: application/json`,
/// then [headers] (`--header`), then its own `headers`; a later one
/// replaces an earlier one of the same name, whatever the case. The
/// scenarios are not [StressScenario.public]: a public export shows their
/// name and statistics, never their path, headers or body.
///
/// Throws a [FormatException] naming the scenario and the field when the
/// file does not hold that. The message never holds a header value, and
/// names a key, a header or a scenario by its position unless the name is
/// a token of at most 64 characters.
List<StressScenario> parseStressScenarios(
  String text, {
  Map<String, String> headers = const {},
}) {
  final Object? json;
  try {
    json = jsonDecode(text);
  } on FormatException catch (error) {
    final offset = error.offset;
    final line = offset == null
        ? ''
        : ', line ${'\n'.allMatches(text.substring(0, math.min(offset, text.length))).length + 1}';
    // Not the FormatException itself: its text quotes the file.
    throw FormatException('not valid JSON (${error.message}$line).');
  }
  if (json is! Map<String, Object?> || json['scenarios'] is! List<Object?>) {
    throw const FormatException(
      'the file must hold a JSON object with "scenarios", a list.',
    );
  }
  for (final (i, key) in json.keys.indexed) {
    if (key != 'scenarios') {
      throw FormatException('${_unknownKey(key, i)} at the top.');
    }
  }
  final entries = json['scenarios']! as List<Object?>;
  if (entries.isEmpty) {
    throw const FormatException('"scenarios" holds no scenario.');
  }
  const keys = {
    'name',
    'description',
    'method',
    'path',
    'headers',
    'body',
    'expect',
  };
  final names = <String>{};
  final scenarios = <StressScenario>[];
  for (final (i, entry) in entries.indexed) {
    var where = 'scenario ${i + 1}';
    Never fail(String why) => throw FormatException('$where: $why.');
    if (entry is! Map<String, Object?>) {
      fail('not a JSON object');
    }
    final name = entry['name'];
    if (name is! String) {
      fail('"name" is required, a string');
    }
    if (name.length > 64 ||
        !RegExp(r'^[A-Za-z0-9_][A-Za-z0-9_.-]*$').hasMatch(name)) {
      fail('the name must be at most 64 letters, digits and _ . - only');
    }
    // Named from here on: the name passed.
    where = '$where ($name)';
    for (final (j, key) in entry.keys.indexed) {
      if (!keys.contains(key)) {
        fail('${_unknownKey(key, j)}; the keys are ${keys.join(', ')}');
      }
    }
    if (_builtInScenarios.contains(name) ||
        RegExp(r'^custom_\d+$').hasMatch(name)) {
      fail('the name is built in; choose another');
    }
    if (!names.add(name)) {
      fail('twice in the file');
    }
    final path = entry['path'];
    if (path is! String) {
      fail('"path" is required, a string');
    }
    if (!path.startsWith('/') || path.startsWith('//')) {
      fail('"path" must start with / (and not //)');
    }
    if (_checkPathText(path) case final why?) {
      fail('"path" $why');
    }
    final rawMethod = entry['method'] ?? 'GET';
    if (rawMethod is! String) {
      fail('"method" must be a string');
    }
    final (method, methodError) = _checkMethod(rawMethod);
    if (methodError != null) {
      fail(methodError);
    }
    final own = <String, String>{};
    switch (entry['headers']) {
      case null:
        break;
      case final Map<String, Object?> map:
        for (final (j, MapEntry(:key, :value)) in map.entries.indexed) {
          // The name first: one that does not pass is not repeated.
          if (_checkHeader(key, value is String ? value : '-')
              case final why?) {
            final shown = _shown(key);
            fail('header ${j + 1}${shown == null ? '' : ' ($shown)'}: $why');
          }
          if (value is! String) {
            fail('header ${j + 1} ($key) must be a string');
          }
          if (own.containsKey(key.toLowerCase())) {
            fail('header ${j + 1} ($key) twice');
          }
          own[key.toLowerCase()] = value.trim();
        }
      default:
        fail('"headers" must be an object of strings');
    }
    final body = switch (entry['body']) {
      null => null,
      final String text => text,
      final Object value => jsonEncode(value),
    };
    if (body != null && method == 'HEAD') {
      fail('a HEAD request has no "body"');
    }
    final expected = <int>{};
    switch (entry['expect']) {
      case null:
        expected.add(200);
      case final int status:
        expected.add(_checkStatus(status) ?? fail(_statusRange));
      case final List<Object?> list when list.isNotEmpty:
        for (final status in list) {
          expected.add(_checkStatus(status) ?? fail(_statusRange));
        }
      default:
        fail('"expect" must be a status or a list of statuses');
    }
    final description = entry['description'];
    if (description != null && description is! String) {
      fail('"description" must be a string');
    }
    scenarios.add(
      StressScenario(
        name: name,
        description: description as String? ?? '$method $path',
        method: method!,
        path: path,
        headers: {..._jsonHeaders, ...headers, ...own},
        body: body,
        expected: expected,
        public: false,
        publicDescription: '$method of a route from --scenario-file',
      ),
    );
  }
  return scenarios;
}

/// An unknown [key], the [index]th of its object (from 0), named only
/// when [_shown] lets it.
String _unknownKey(String key, int index) {
  final shown = _shown(key);
  return shown == null
      ? 'unknown key (key ${index + 1})'
      : 'unknown key "$shown"';
}

const _statusRange = 'an expected status must be a number from 100 to 599';

/// What may be published of a run (Blueprint #45, sanitization protocol):
/// built from an allowlist, so the target, tokens, synthetic users, custom
/// paths and host names never reach it. Statuses are given by class.
Map<String, Object?> publicStressReport(
  List<StressResult> results, {
  required Map<String, Object?> settings,
  DateTime? date,
}) => {
  'date': (date ?? DateTime.now().toUtc()).toIso8601String().substring(0, 10),
  'environment': {
    'os': Platform.operatingSystem,
    'cpus': usableProcessors,
    'dart': Platform.version.split(' ').first,
    'daravel': daravelVersion,
  },
  'settings': settings,
  'scenarios': [for (final r in results) r.toJson(public: true)],
};

/// `test:stress`: load against a running application, in rounds, with a
/// pass or fail for CI (Blueprint #45).
final class TestStressCommand extends Command<int> {
  /// The `dartisan test:stress` command.
  TestStressCommand() {
    argParser
      ..addOption(
        'url',
        defaultsTo: 'http://127.0.0.1:8000',
        help: 'The running application.',
      )
      ..addOption(
        'scenario',
        help:
            'Comma separated: health, ping, not_found, auth_me, rate_limit, '
            'custom_N and the names of --scenario-file. All that the '
            'application has, and every custom one, by default.',
      )
      ..addMultiOption(
        'path',
        help:
            'Also this route, a GET expecting 200 unless --method and '
            '--expect say otherwise (repeatable).',
      )
      ..addOption(
        'method',
        help:
            'The method of the --path routes: GET, HEAD, POST, PUT, PATCH, '
            'DELETE or OPTIONS.',
      )
      ..addMultiOption(
        'header',
        splitCommas: false,
        valueHelp: 'Name: value',
        help:
            'A header of the --path routes and the --scenario-file '
            'scenarios (repeatable). The value of Authorization, Cookie '
            'and other secrets is never printed.',
      )
      ..addOption('body', help: 'The body of the --path routes.')
      ..addOption(
        'body-file',
        help: 'The body of the --path routes, read from this file.',
      )
      ..addMultiOption(
        'expect',
        valueHelp: 'status',
        help:
            'The statuses the --path routes should answer (repeatable or '
            'comma separated; 200).',
      )
      ..addOption(
        'scenario-file',
        help:
            'Also the scenarios of this JSON file: name, path, method, '
            'headers, body, expect and description of each.',
      )
      ..addOption('rounds', defaultsTo: '3', help: 'Rounds per scenario.')
      ..addOption('requests', defaultsTo: '1000', help: 'Requests per round.')
      ..addOption('concurrency', defaultsTo: '25', help: 'Open connections.')
      ..addOption(
        'isolates',
        defaultsTo: '${math.max(1, math.min(4, usableProcessors ~/ 2))}',
        help: 'Client isolates the connections are spread over.',
      )
      ..addOption(
        'warmup',
        defaultsTo: '200',
        help: 'Requests sent before the rounds and not counted.',
      )
      ..addOption('cooldown', defaultsTo: '2', help: 'Seconds between rounds.')
      ..addOption('max-p95', help: 'Fail above this p95, in milliseconds.')
      ..addOption('min-rps', help: 'Fail below this mean throughput.')
      ..addOption('json', help: 'Write the full report (private) here.')
      ..addOption(
        'export-public',
        help:
            'Write a report safe to publish here: statistics only, no URL, '
            'tokens, users or custom paths.',
      );
  }

  @override
  String get name => 'test:stress';

  /// The `custom_N` scenarios of `--path` and those of `--scenario-file`,
  /// with the options checked before any request: none may leave the
  /// origin of [base]. A usage error names an option or a header, never a
  /// header's value.
  List<StressScenario> _customScenarios(ArgResults r, Uri base) {
    final paths = r['path'] as List<String>;
    final file = r['scenario-file'] as String?;
    final headers = requestHeaders(r['header'] as List<String>, usageException);
    if (paths.isEmpty) {
      for (final option in ['method', 'body', 'body-file']) {
        if (r[option] != null) {
          usageException('--$option applies to --path: give a --path.');
        }
      }
      if ((r['expect'] as List<String>).isNotEmpty) {
        usageException('--expect applies to --path: give a --path.');
      }
      if (headers.isNotEmpty && file == null) {
        usageException(
          '--header applies to --path and --scenario-file: give one.',
        );
      }
    }
    var method = 'GET';
    if (r['method'] case final String raw) {
      final (upper, why) = _checkMethod(raw);
      if (why != null) {
        usageException('--method: $why.');
      }
      method = upper!;
    }
    final expected = <int>{};
    for (final raw in r['expect'] as List<String>) {
      expected.add(
        _checkStatus(int.tryParse(raw.trim())) ??
            usageException('--expect: $_statusRange.'),
      );
    }
    String? body = r['body'] as String?;
    if (r['body-file'] case final String path) {
      if (body != null) {
        usageException('Give --body or --body-file, not both.');
      }
      if (!File(path).existsSync()) {
        usageException('--body-file $path: no such file.');
      }
      try {
        body = File(path).readAsStringSync();
      } on FileSystemException catch (error) {
        usageException(
          '--body-file $path: ${error.osError?.message ?? error.message}.',
        );
      }
    }
    if (method == 'HEAD' && body != null) {
      usageException('--body: a HEAD request has no body.');
    }
    for (final (i, path) in paths.indexed) {
      if (_checkPathText(path) case final why?) {
        usageException('--path ${i + 1} $why.');
      }
      if (!_onOrigin(base, path)) {
        usageException(
          '--path ${i + 1} leaves the scheme, host or port of --url.',
        );
      }
    }
    final scenarios = [
      for (final (i, path) in paths.indexed)
        _pathScenario(
          i + 1,
          path,
          method: method,
          headers: headers,
          body: body,
          expected: expected.isEmpty ? const {200} : expected,
        ),
    ];
    if (file != null) {
      if (!File(file).existsSync()) {
        usageException('--scenario-file $file: no such file.');
      }
      final String text;
      try {
        text = File(file).readAsStringSync();
      } on FileSystemException catch (error) {
        usageException(
          '--scenario-file $file: '
          '${error.osError?.message ?? error.message}.',
        );
      }
      final List<StressScenario> parsed;
      try {
        parsed = parseStressScenarios(text, headers: headers);
      } on FormatException catch (error) {
        usageException('--scenario-file $file: ${error.message}');
      }
      for (final (i, scenario) in parsed.indexed) {
        if (!_onOrigin(base, scenario.path)) {
          usageException(
            '--scenario-file $file: scenario ${i + 1} (${scenario.name}): '
            '"path" leaves the scheme, host or port of --url.',
          );
        }
      }
      scenarios.addAll(parsed);
    }
    return scenarios;
  }

  @override
  String get description =>
      'Load a running application in rounds and check its latency and errors.';

  @override
  Future<int> run() async {
    final r = argResults!;
    int number(String name, {int min = 0}) {
      final value = int.tryParse(r[name] as String);
      if (value == null || value < min) {
        usageException('--$name must be a number of at least $min.');
      }
      return value;
    }

    double? limit(String name) {
      final raw = r[name] as String?;
      if (raw == null) {
        return null;
      }
      final value = double.tryParse(raw.replaceAll(RegExp(r'ms$'), ''));
      if (value == null) {
        usageException('--$name must be a number.');
      }
      return value;
    }

    final base = Uri.parse(r['url'] as String);
    final rounds = number('rounds', min: 1);
    final requests = number('requests', min: 1);
    final concurrency = number('concurrency', min: 1);
    final isolates = number('isolates', min: 1);
    final warmup = number('warmup');
    final cooldown = Duration(seconds: number('cooldown'));
    final maxP95 = limit('max-p95');
    final minRps = limit('min-rps');
    final custom = _customScenarios(r, base);

    final List<StressScenario> found;
    final List<String> notes;
    try {
      (found, notes) = await discoverScenarios(base);
    } on Object catch (error) {
      stderr.writeln('Cannot reach $base: $error');
      return 1;
    }
    found.addAll(custom);
    final wanted = (r['scenario'] as String?)
        ?.split(',')
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toSet();
    final scenarios = [
      for (final s in found)
        if (wanted == null || wanted.contains(s.name)) s,
    ];
    for (final missing
        in wanted?.difference({for (final s in found) s.name}) ??
            const <String>{}) {
      notes.add('$missing: not available on this application.');
    }
    notes.forEach(stdout.writeln);
    if (scenarios.isEmpty) {
      stderr.writeln('No scenario to run.');
      return 1;
    }

    stdout.writeln(
      'test:stress $base: ${scenarios.length} scenarios × $rounds rounds × '
      '$requests requests, $concurrency connections on $isolates isolates\n',
    );
    final results = <StressResult>[];
    for (final scenario in scenarios) {
      if (warmup > 0) {
        await runStressRound(
          base,
          scenario,
          requests: warmup,
          concurrency: concurrency,
          isolates: isolates,
        );
      }
      final done = <StressRound>[];
      for (var i = 0; i < rounds; i++) {
        if (i > 0 && cooldown > Duration.zero) {
          await Future<void>.delayed(cooldown);
        }
        done.add(
          await runStressRound(
            base,
            scenario,
            requests: requests,
            concurrency: concurrency,
            isolates: isolates,
          ),
        );
      }
      final result = StressResult(scenario, done);
      results.add(result);
      stdout.writeln(renderStressRow(result));
    }

    final failures = stressFailures(results, maxP95: maxP95, minRps: minRps);
    stdout.writeln();
    if (failures.isEmpty) {
      stdout.writeln('Passed.');
    } else {
      for (final failure in failures) {
        stdout.writeln('FAIL $failure');
      }
    }
    final settings = {
      'rounds': rounds,
      'requests_per_round': requests,
      'concurrency': concurrency,
      'client_isolates': isolates,
      'warmup': warmup,
    };
    final jsonPath = r['json'] as String?;
    if (jsonPath != null) {
      File(jsonPath)
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(
          const JsonEncoder.withIndent('  ').convert({
            'target': base.toString(),
            'settings': settings,
            'scenarios': [for (final result in results) result.toJson()],
            'failures': failures,
          }),
        );
      stdout.writeln('Report: $jsonPath');
    }
    final publicPath = r['export-public'] as String?;
    if (publicPath != null) {
      File(publicPath)
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(
          const JsonEncoder.withIndent('  ')
              .convert(publicStressReport(results, settings: settings)),
        );
      stdout.writeln('Public report: $publicPath');
    }
    return failures.isEmpty ? 0 : 1;
  }
}

/// One line of the terminal table.
String renderStressRow(StressResult result) {
  String ms(double value) => value.toStringAsFixed(2).padLeft(8);
  final rps =
      '${result.rpsMean.toStringAsFixed(0)} ± '
      '${result.rpsStdev.toStringAsFixed(0)}';
  return '${result.scenario.name.padRight(12)}'
      '${'${result.rounds.length} × ${result.requests ~/ result.rounds.length}'.padLeft(12)}'
      '${rps.padLeft(16)} req/s'
      '  p50${ms(result.quantileMs(.5))}'
      '  p95${ms(result.quantileMs(.95))}'
      '  p99${ms(result.quantileMs(.99))} ms'
      '  errors ${result.errors}';
}

/// Why a run fails: any 5xx, request without a response or unexpected
/// status, and the thresholds. The rate-limited login is held to its
/// statuses only: its latency includes password hashing by design.
List<String> stressFailures(
  List<StressResult> results, {
  double? maxP95,
  double? minRps,
}) => [
  for (final result in results) ...[
    if (result.serverErrors > 0)
      '${result.scenario.name}: ${result.serverErrors} server errors (5xx)',
    if (result.connectionErrors > 0)
      '${result.scenario.name}: ${result.connectionErrors} requests without a response',
    if (result._unexpectedBelow500 > 0)
      '${result.scenario.name}: ${result._unexpectedBelow500} '
          'unexpected statuses (expected ${result.scenario.expected.join('/')})',
    if (result.scenario.name != 'rate_limit') ...[
      if (maxP95 != null && result.quantileMs(.95) > maxP95)
        '${result.scenario.name}: p95 ${result.quantileMs(.95).toStringAsFixed(2)} ms > $maxP95 ms',
      if (minRps != null && result.rpsMean < minRps)
        '${result.scenario.name}: ${result.rpsMean.toStringAsFixed(0)} req/s < $minRps',
    ],
  ],
];
