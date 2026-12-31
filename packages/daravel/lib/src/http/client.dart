import 'dart:async';
import 'dart:convert';
import 'dart:io' as io;
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:collection/collection.dart';
import 'package:meta/meta.dart';
import 'package:mime/mime.dart';
import 'package:path/path.dart' as p;

import '../foundation/cancellation.dart';
import '../foundation/past_deadline.dart';
import '../foundation/container.dart';
import '../foundation/exceptions.dart';
import '../foundation/glob.dart';
import '../foundation/url_redaction.dart';
import '../foundation/wait_marks.dart';
import '../storage/storage.dart' show Disk;
import '../support/php_query.dart';
import 'client_breaker.dart';
import 'headers.dart';
import 'http_exceptions.dart' show HttpException;
import 'request.dart' show Request;
import 'response.dart' show Response;

/// Outgoing HTTP requests, like Laravel's `Http` facade:
///
/// ```dart
/// final response = await Http.withToken(key)
///     .baseUrl('https://api.example.com')
///     .timeout(const Duration(seconds: 10))
///     .retry(3, delay: const Duration(milliseconds: 200))
///     .post('/v1/charges', json: {'amount': 5000});
/// if (response.successful) {
///   final id = response.json('id');
/// }
/// ```
///
/// In tests, [fake] answers requests without the network and records them
/// for assertions.
abstract final class Http {
  /// The client factory of the current container, holding fakes and
  /// settings.
  static HttpClientFactory get factory =>
      Container.current.make<HttpClientFactory>();

  /// A new request to configure.
  static PendingRequest request() => factory.request();

  /// A request whose relative URLs resolve against [url].
  static PendingRequest baseUrl(String url) => request().baseUrl(url);

  /// A request with [headers].
  static PendingRequest withHeaders(Map<String, String> headers) =>
      request().withHeaders(headers);

  /// A request with an `Authorization: <type> <token>` header.
  static PendingRequest withToken(String token, {String type = 'Bearer'}) =>
      request().withToken(token, type: type);

  /// A request with HTTP basic authentication.
  static PendingRequest withBasicAuth(String username, String password) =>
      request().withBasicAuth(username, password);

  /// A request accepting JSON (`Accept: application/json`).
  static PendingRequest acceptJson() => request().acceptJson();

  /// A request sending its body as a form (`application/x-www-form-urlencoded`).
  static PendingRequest asForm() => request().asForm();

  /// A `multipart/form-data` request carrying [contents] as the part
  /// [name] (see [PendingRequest.attach]).
  static PendingRequest attach(
    String name,
    Object contents, {
    String? filename,
    String? contentType,
    int? length,
    Map<String, String> headers = const {},
  }) => request().attach(
    name,
    contents,
    filename: filename,
    contentType: contentType,
    length: length,
    headers: headers,
  );

  /// A request that fails after [timeout].
  static PendingRequest timeout(Duration timeout) => request().timeout(timeout);

  /// A request that answers a redirect with the redirect itself (see
  /// [PendingRequest.withoutRedirecting]).
  static PendingRequest withoutRedirecting() => request().withoutRedirecting();

  /// A request retried on connection errors and failed responses (see
  /// [PendingRequest.retry]).
  static PendingRequest retry(
    int times, {
    Duration delay = const Duration(milliseconds: 100),
    bool Function(ClientResponse? response, Object? error)? when,
    Duration Function(int attempt)? backoff,
    double jitter = 0,
    bool honorRetryAfter = false,
    Duration maxRetryAfter = const Duration(seconds: 10),
  }) => request().retry(
    times,
    delay: delay,
    when: when,
    backoff: backoff,
    jitter: jitter,
    honorRetryAfter: honorRetryAfter,
    maxRetryAfter: maxRetryAfter,
  );

  /// A request that fails at once while its [service] keeps failing
  /// (see [PendingRequest.breaker]).
  static PendingRequest breaker({
    String? service,
    int failures = 5,
    double share = 0.5,
    Duration within = const Duration(minutes: 1),
    Duration coolDown = const Duration(seconds: 30),
    int? maxConcurrent,
  }) => request().breaker(
    service: service,
    failures: failures,
    share: share,
    within: within,
    coolDown: coolDown,
    maxConcurrent: maxConcurrent,
  );

  /// Waits of [base], then [factor] times longer after each try, at most
  /// [max]: `retry(5, backoff: Http.exponentialBackoff())` waits 100, 200,
  /// 400 and 800 ms.
  static Duration Function(int attempt) exponentialBackoff({
    Duration base = const Duration(milliseconds: 100),
    Duration max = const Duration(seconds: 10),
    double factor = 2,
  }) => (attempt) {
    final micros =
        base.inMicroseconds * math.pow(factor, attempt < 1 ? 0 : attempt - 1);
    return micros >= max.inMicroseconds
        ? max
        : Duration(microseconds: micros.round());
  };

  /// Laravel's `retry(3, [100, 200, 500])`: the waits in order, the last
  /// one again once they run out.
  static Duration Function(int attempt) backoffSequence(List<Duration> waits) {
    final copy = List<Duration>.unmodifiable(waits);
    return (attempt) => copy.isEmpty
        ? Duration.zero
        : copy[(attempt < 1 ? 1 : attempt).clamp(1, copy.length) - 1];
  }

  /// A `when:` that retries a connection error, `429` and `5xx`, and not
  /// the other client errors, which another try does not change.
  ///
  /// A connection failure after the request may have been sent is retried
  /// only for an idempotent method ([isIdempotent]); sending a `POST` or
  /// `PATCH` again could act twice. A `429` or `5xx` is a response, not a
  /// connection failure, so this predicate retries it for every method:
  /// choosing this predicate opts into retrying a `POST` answered with 5xx.
  static bool retryOnConnectionOr5xx(ClientResponse? response, Object? error) =>
      (error != null && _mayRetry(error)) ||
      (response != null && (response.status == 429 || response.status >= 500));

  /// A `when:` that retries only when the connection failed. A failure after
  /// the request may have been sent is retried only for an idempotent method,
  /// as in [retryOnConnectionOr5xx].
  static bool retryOnConnectionOnly(ClientResponse? response, Object? error) =>
      error != null && _mayRetry(error);

  static bool _mayRetry(Object error) =>
      error is! ConnectionException ||
      !error.mayHaveBeenSent ||
      isIdempotent(error.method);

  /// Whether [method] is idempotent (RFC 9110 §9.2.2: `GET`, `HEAD`,
  /// `OPTIONS`, `TRACE`, `PUT`, `DELETE`), so a request that may have
  /// reached the server can be sent again; `POST`, `PATCH`, an unknown
  /// method and `null` are not.
  static bool isIdempotent(String? method) => switch (method?.toUpperCase()) {
    'GET' || 'HEAD' || 'OPTIONS' || 'TRACE' || 'PUT' || 'DELETE' => true,
    _ => false,
  };

  /// Sends `GET` [url] with the [query] parameters.
  static Future<ClientResponse> get(
    String url, {
    Map<String, Object?>? query,
  }) => request().get(url, query: query);

  /// Sends `HEAD` [url].
  static Future<ClientResponse> head(
    String url, {
    Map<String, Object?>? query,
  }) => request().head(url, query: query);

  /// Sends `POST` [url] with a body: a map is sent as JSON unless the
  /// request is `asForm`.
  static Future<ClientResponse> post(
    String url, {
    Object? json,
    Map<String, String>? form,
    String? body,
  }) => request().post(url, json: json, form: form, body: body);

  /// Sends `PUT` [url] with a body.
  static Future<ClientResponse> put(
    String url, {
    Object? json,
    Map<String, String>? form,
    String? body,
  }) => request().put(url, json: json, form: form, body: body);

  /// Sends `PATCH` [url] with a body.
  static Future<ClientResponse> patch(
    String url, {
    Object? json,
    Map<String, String>? form,
    String? body,
  }) => request().patch(url, json: json, form: form, body: body);

  /// Sends `DELETE` [url].
  static Future<ClientResponse> delete(
    String url, {
    Object? json,
    Map<String, Object?>? query,
  }) => request().delete(url, json: json, query: query);

  /// Answers requests from [stubs] instead of the network. Keys are URL
  /// patterns (`*` is a wildcard; a scheme is optional, as in Laravel);
  /// values are a [ClientResponse], a [ResponseSequence] or a function of
  /// the [ClientRequest]. Without stubs every request answers 200.
  static HttpFake fake([Map<String, Object> stubs = const {}]) =>
      factory.fake(stubs);

  /// A request whose successful response body is streamed to [path] on
  /// [disk] (see [PendingRequest.sink]).
  static PendingRequest sink(Disk disk, String path) =>
      request().sink(disk, path);

  /// A request whose successful response body is streamed to [file] (see
  /// [PendingRequest.sinkToFile]).
  static PendingRequest sinkToFile(io.File file) => request().sinkToFile(file);

  /// A stubbed response: maps and lists become JSON, and a
  /// `Stream<List<int>>` is the body as it comes, read once.
  static ClientResponse response([
    Object? body,
    int status = 200,
    Map<String, String> headers = const {},
  ]) => ClientResponse.fake(body, status: status, headers: headers);

  /// Responses returned in order for repeated requests to one stub.
  static ResponseSequence sequence(List<ClientResponse> responses) =>
      ResponseSequence(responses);

  /// Makes unstubbed requests throw while faking.
  static void preventStrayRequests([bool prevent = true]) =>
      factory.preventStrayRequests(prevent);
}

/// Sends outgoing requests (one pooled `dart:io` client) or answers them
/// from a fake. Registered as a singleton in the application container.
final class HttpClientFactory {
  /// A factory sending through `dart:io`, or through clients from
  /// [clientFactory] in tests.
  /// [random] draws the retry jitter and [sleep] waits between tries;
  /// tests pass their own.
  HttpClientFactory({
    io.HttpClient Function()? clientFactory,
    math.Random? random,
    Future<void> Function(Duration wait)? sleep,
  }) : _clientFactory = clientFactory ?? _plainClient,
       _unzips = clientFactory == null,
       _random = random ?? math.Random(),
       _sleep = sleep ?? _delay;

  final math.Random _random;
  final Future<void> Function(Duration wait) _sleep;

  static Future<void> _delay(Duration wait) => Future<void>.delayed(wait);

  final io.HttpClient Function() _clientFactory;

  /// Whether the client gives the answers as they were sent, to be
  /// uncompressed here ([_Unzipped]).
  final bool _unzips;

  static io.HttpClient _plainClient() =>
      io.HttpClient()..autoUncompress = false;

  io.HttpClient? _client;
  HttpFake? _fake;
  bool _preventStray = false;

  /// A new request to configure.
  PendingRequest request() => PendingRequest._(this);

  /// Answers matching requests with [stubs] instead of the network:
  /// URL patterns (`*` wildcards) to a [ClientResponse], a
  /// [ResponseSequence], or a function of the [ClientRequest]. Returns the
  /// fake, to assert what was sent.
  HttpFake fake(Map<String, Object> stubs) {
    final fake = _fake ??= HttpFake._();
    fake._stubs.addAll(stubs);
    return fake;
  }

  /// When [prevent], a request no stub matches throws
  /// [StrayRequestException] instead of reaching the network.
  void preventStrayRequests(bool prevent) {
    _preventStray = prevent;
    _fake ??= HttpFake._();
  }

  /// Removes the fake and forgets the failures [PendingRequest.breaker]
  /// counted (tests that share an application).
  void restore() {
    _fake = null;
    _preventStray = false;
    breakers.clear();
  }

  final List<({String pattern, Uri to, Object id})> _diversions = [];

  /// Sends the requests whose URL matches [pattern] (as in [fake]) to the
  /// server at [to] instead, over the network and before any fake: for
  /// tests of an upstream that hangs or misbehaves (`Storm` of
  /// `daravel_test`). Errors name the URL asked for. The returned function
  /// ends it.
  void Function() divert(String pattern, Uri to) {
    final diversion = (pattern: pattern, to: to, id: Object());
    _diversions.add(diversion);
    return () => _diversions.remove(diversion);
  }

  Uri? _diverted(Uri url) {
    for (final (:pattern, :to, id: _) in _diversions) {
      if (HttpFake._matches(pattern, '$url')) {
        return url.replace(scheme: to.scheme, host: to.host, port: to.port);
      }
    }
    return null;
  }

  /// The services of [PendingRequest.breaker], as this isolate sees them.
  @internal
  final HttpBreakers breakers = HttpBreakers();

  /// The largest response body read by default (32 MiB); larger ones throw
  /// [ResponseTooLargeException]. `PendingRequest.maxResponseSize` changes
  /// it per request.
  static const int defaultMaxResponseBytes = 32 * 1024 * 1024;

  /// The body limit of requests that do not set their own; `null` for none.
  int? maxResponseBytes = defaultMaxResponseBytes;

  /// How long opening a connection may take, within the request's own
  /// timeout (10 s, Laravel's `connect_timeout`). Read when the pooled
  /// client is created.
  Duration connectTimeout = const Duration(seconds: 10);

  /// The most connections to one host at once (`null`: no limit); further
  /// requests wait for one. Read when the pooled client is created.
  int? maxConnectionsPerHost;

  Future<ClientResponse> _send(
    ClientRequest request,
    Duration timeout,
    int? maxBytes, [
    _Sink? sink,
    bool followRedirects = true,
    BreakerTry? guard,
    void Function()? redirected,
    void Function()? answering,
  ]) async {
    final token = CancellationToken.current;
    token?.throwIfCancelled();
    final fake = _fake;
    final multipart = request._multipart;
    final diverted = _diversions.isEmpty ? null : _diverted(request.url);
    // One deadline for the whole request: each phase gets what is left, or
    // what the work this request belongs to has left.
    final elapsed = Stopwatch()..start();
    var limitedByWork = false;
    Duration left() {
      limitedByWork = false;
      token?.throwIfCancelled();
      final remaining = timeout - elapsed.elapsed;
      if (remaining <= Duration.zero) {
        throw TimeoutException('The request ran out of time.', timeout);
      }
      final work = token?.remaining;
      limitedByWork = work != null && work < remaining;
      return limitedByWork ? work! : remaining;
    }

    Never outOfTime({required bool sent}) {
      token?.throwIfCancelled(); // The time was that of the work.
      if (limitedByWork) {
        // Work that has ended meanwhile, and left this call running.
        throw OperationCancelledException(
          const PastDeadline('the time of the work that sent it was up'),
        );
      }
      throw ConnectionException(
        'Request to ${_shown(request.url)} timed out after '
        '${_duration(timeout)}.',
        isTimeout: true,
        mayHaveBeenSent: sent,
        method: request.method,
      );
    }

    // The service has answered with [status]: whatever becomes of the body
    // now (a slow disk, one that is too long) is not its doing.
    void answered(int status) => guard?.leave(ClientResponse(status, ''), null);

    if (fake != null && diverted == null) {
      try {
        left(); // First, as for a real one: past it, nothing is sent.
      } on TimeoutException {
        guard?.excuse();
        outOfTime(sent: false);
      }
      var recorded = request;
      if (multipart != null) {
        // The fake records every part read, so tests can assert on them.
        try {
          recorded = await multipart.recorded(
            request,
            (part) => _readBody(part, left(), null, request.url, () {}, token),
          );
        } on TimeoutException {
          outOfTime(sent: true); // As a request that was being sent.
        }
      }
      final answer = fake._answer(recorded, preventStray: _preventStray);
      answering?.call();
      try {
        token?.throwIfCancelled();
        left(); // The stub may have taken it all.
        return await _fakeBody(
          answer,
          request.url,
          left,
          maxBytes,
          sink,
          token,
          () => answered(answer.status),
        );
      } on ResponseTooLargeException {
        answered(answer.status);
        rethrow;
      } on TimeoutException {
        outOfTime(sent: true);
      }
    }
    final client = _client ??= _clientFactory()
      ..idleTimeout = const Duration(seconds: 5)
      ..connectionTimeout = connectTimeout
      ..maxConnectionsPerHost = maxConnectionsPerHost;

    Future<List<int?>> lengthsOf(_Multipart multipart) async {
      try {
        final time = left();
        return await _unlessCancelled(multipart.lengths().timeout(time), token);
      } on Object {
        guard?.excuse(); // A disk of ours that does not answer.
        rethrow;
      }
    }

    Future<io.HttpClientRequest> open(String method, Uri url) async {
      final opening = client.openUrl(method, url);
      try {
        return await _unlessCancelled<io.HttpClientRequest>(
          opening.timeout(left()),
          token,
        );
      } on Object catch (error) {
        if (error is TimeoutException || error is OperationCancelledException) {
          // The connection may still open: close it then.
          unawaited(
            opening.then<void>((late) => late.abort(), onError: (Object _) {}),
          );
        }
        rethrow;
      }
    }

    Future<io.HttpClientResponse> answerTo(io.HttpClientRequest sent) async {
      final time = left(); // First: past it, nothing is sent.
      final answer = await _unlessCancelled(sent.close().timeout(time), token);
      answering?.call();
      if (answer.statusCode < 200) {
        // A 103, say, before the answer: dart:io takes it for the answer, and
        // the one that follows for a mistake of the server.
        _closeUnread(answer);
        throw io.HttpException(
          'The server sent an interim answer (${answer.statusCode}), behind '
          'which the client cannot read',
        );
      }
      return answer;
    }

    io.HttpClientRequest? outgoing;
    late int status;
    try {
      // File lengths first: a file that cannot be read fails before a
      // connection opens.
      final lengths = multipart == null
          ? const <int?>[]
          : await lengthsOf(multipart);
      outgoing = await open(request.method, diverted ?? request.url)
        // Followed below: dart:io keeps the request it follows one with to
        // itself, and nothing could stop that one.
        ..followRedirects = false;
      for (final MapEntry(:key, :value) in request.headers.entries) {
        if (_defaultHeaders.contains(key.toLowerCase())) {
          // Not beside what dart:io has set: two user agents would go out.
          outgoing.headers.set(key, value);
          continue;
        }
        for (final item in value) {
          outgoing.headers.add(key, item);
        }
      }
      if (multipart != null) {
        // Streamed part by part: addStream waits for the socket, so a file
        // is never held in memory. Without every length, chunked.
        outgoing.contentLength = multipart.total(lengths) ?? -1;
        final time = left();
        await _unlessCancelled(
          outgoing.addStream(multipart.body(lengths)).timeout(time),
          token,
        );
      } else if (request.body.isNotEmpty) {
        left(); // As in [answerTo]: a large body goes out at once.
        final bytes = utf8.encode(request.body);
        outgoing
          ..contentLength = bytes.length
          ..add(bytes);
      }
      var incoming = await answerTo(outgoing);
      Duration restFor(io.HttpClientResponse response) {
        try {
          return left();
        } on Object {
          // Aborting the request no longer closes it once the answer came.
          _closeUnread(response);
          rethrow;
        }
      }

      var last = outgoing; // Of those sent, the one whose answer this is.
      final followed = <(Uri, bool)>[];
      while (followRedirects && incoming.isRedirect) {
        redirected?.call();
        // To its end, so that the connection can be used again. What it says is
        // of no interest.
        await _readBody(
          _unzips ? incoming : _decoded(incoming),
          restFor(incoming),
          null,
          request.url,
          last.abort,
          token,
          keep: false,
        );
        final method = last.method == 'POST' ? 'GET' : last.method; // A 303.
        final io.HttpClientRequest next;
        try {
          next = await open(method, _redirectTarget(incoming, followed, last));
        } on Object catch (error) {
          if (error is FormatException || error is ArgumentError) {
            // The server's fault, not that of the caller's URL. Without the
            // address, which may hold a token.
            throw const io.RedirectException(
              'Server response has a Location header that cannot be used for '
              'a redirect',
              [],
            );
          }
          rethrow;
        }
        outgoing = next..followRedirects = false;
        _copyHeaders(last, next);
        last = next;
        incoming = await answerTo(next);
      }
      status = incoming.statusCode;
      final rest = restFor(incoming);
      final headers = Headers();
      incoming.headers.forEach((name, values) {
        for (final value in values) {
          headers.add(name, value);
        }
      });
      _refuseDeclared(incoming, maxBytes, request.url, last);
      final body = _decoded(incoming);
      if (sink != null && incoming.statusCode ~/ 100 == 2) {
        final written = await _sinkBody(
          body,
          rest,
          maxBytes,
          request.url,
          last.abort,
          () => _closeUnread(incoming),
          sink,
          token,
          () => answered(status),
        );
        return ClientResponse(
          incoming.statusCode,
          '',
          headers: headers,
          bytesWritten: written,
        );
      }
      final bytes = await _readBody(
        body,
        rest,
        maxBytes,
        request.url,
        last.abort,
        token,
      );
      return ClientResponse(
        incoming.statusCode,
        utf8.decode(bytes, allowMalformed: true),
        headers: headers,
        bodyBytes: bytes,
      );
    } on ResponseTooLargeException {
      answered(status);
      outgoing?.abort();
      rethrow;
    } on OperationCancelledException {
      // Nobody waits for the answer. Not a ConnectionException: that one is
      // tried again.
      outgoing?.abort();
      rethrow;
    } on TimeoutException {
      // Stop the exchange: the server sees the connection close, and no
      // more of the body is read into memory.
      outgoing?.abort();
      outOfTime(sent: outgoing != null);
    } on io.SocketException catch (error) {
      outgoing?.abort();
      throw ConnectionException(
        'Could not reach ${_shown(request.url)}: ${error.message}',
        mayHaveBeenSent: outgoing != null,
        method: request.method,
      );
    } on io.OSError catch (error) {
      // As `dart:io` tells of a connection that is reset the moment it is
      // made: it is no IOException.
      outgoing?.abort();
      throw ConnectionException(
        'Could not reach ${_shown(request.url)}: ${error.message}',
        mayHaveBeenSent: outgoing != null,
        method: request.method,
      );
    } on io.HttpException catch (error) {
      outgoing?.abort();
      throw ConnectionException(
        'HTTP error for ${_shown(request.url)}: ${error.message}',
        mayHaveBeenSent: outgoing != null,
        method: request.method,
      );
    } on io.IOException catch (error) {
      // TLS failures (HandshakeException, CertificateException) and other
      // I/O errors, so retry() and callers see them as connection errors.
      outgoing?.abort();
      throw ConnectionException(
        'Could not reach ${_shown(request.url)}: $error',
        mayHaveBeenSent: outgoing != null,
        method: request.method,
      );
    } on Object {
      // Such as a header value that cannot be sent: the open connection
      // would keep its place.
      outgoing?.abort();
      rethrow;
    }
  }

  /// [phase] of a request, or [OperationCancelledException] as soon as
  /// [token] is cancelled; how [phase] ends then is no longer of interest.
  static Future<T> _unlessCancelled<T>(
    Future<T> phase,
    CancellationToken? token,
  ) {
    if (token == null) {
      return phase;
    }
    final result = Completer<T>();
    final listener = token.onCancel(() {
      if (!result.isCompleted) {
        result.completeError(
          OperationCancelledException(token.reason),
          StackTrace.current,
        );
      }
    });
    phase.then(
      (value) {
        listener.remove();
        if (!result.isCompleted) {
          result.complete(value);
        }
      },
      onError: (Object error, StackTrace stackTrace) {
        listener.remove();
        if (!result.isCompleted) {
          result.completeError(error, stackTrace);
        }
      },
    );
    return result.future;
  }

  // Redirects, by the rules of dart:io as read from the Dart SDK 3.14.2
  // (`lib/_http/http_impl.dart`: `_HttpClientRequest._handleIncoming`,
  // `_HttpClientResponse.redirect`, `_HttpClient._openUrlFromRequest`,
  // `shouldCopyHeaderOnRedirect` and `_isSameOrigin`). Compare them again
  // with a new SDK, the list of [_originHeaders] above all. Which answers are
  // a redirect (`isRedirect`) and how many are followed (`maxRedirects`)
  // still comes from dart:io.

  /// Where the redirect [incoming], the answer to [sent], leads after the
  /// addresses [followed] so far, each with whether it was asked with
  /// credentials; with the errors of dart:io.
  static Uri _redirectTarget(
    io.HttpClientResponse incoming,
    List<(Uri, bool)> followed,
    io.HttpClientRequest sent,
  ) {
    if (followed.length >= sent.maxRedirects) {
      throw const io.RedirectException('Redirect limit exceeded', []);
    }
    final location = incoming.headers.value(io.HttpHeaders.locationHeader);
    if (location == null) {
      throw const io.RedirectException(
        'Server response has no Location header for redirect',
        [],
      );
    }
    // Unlike dart:io, which compares the headers: `../` from two places is
    // no loop. Nor is an address that is asked again without the credentials
    // that another origin has cost: it may answer differently.
    final url = sent.uri.resolve(location);
    final step = (
      url,
      // With a login of its own it is asked with credentials from anywhere.
      url.userInfo.isNotEmpty ||
          _isSameOrigin(sent.uri, url) &&
              _originHeaders.any((name) => sent.headers[name] != null),
    );
    if (followed.contains(step)) {
      throw const io.RedirectException('Redirect loop detected', []);
    }
    followed.add(step);
    return url;
  }

  static bool _isSameOrigin(Uri a, Uri b) =>
      a.scheme == b.scheme && a.host == b.host && a.port == b.port;

  /// The headers that say who asks: they stay on their origin (RFC 6454).
  static const Set<String> _originHeaders = {
    'authorization',
    'www-authenticate',
    'proxy-authorization',
    'proxy-authenticate',
    'cookie',
    'cookie2',
  };

  /// What dart:io sets on a request before the caller's headers, the login of
  /// the URL as `authorization`.
  static const Set<String> _defaultHeaders = {
    'user-agent',
    'accept-encoding',
    'authorization',
  };

  /// Gives [next], which follows a redirect of [sent], the headers of
  /// [sent] it has not set itself, those of [_originHeaders] only on the same
  /// origin, as dart:io 3.14.2 does; it has no body. Unlike there,
  /// [_defaultHeaders] are those of [sent], where the caller may have chosen
  /// others.
  static void _copyHeaders(
    io.HttpClientRequest sent,
    io.HttpClientRequest next,
  ) {
    final sameOrigin = _isSameOrigin(sent.uri, next.uri);
    sent.headers.forEach((name, values) {
      if ((next.headers[name] == null || _defaultHeaders.contains(name)) &&
          (sameOrigin || !_originHeaders.contains(name.toLowerCase()))) {
        next.headers.set(name, values);
      }
    });
    next
      ..headers.chunkedTransferEncoding = false
      ..contentLength = 0;
  }

  /// Reads the body [incoming] within [timeout], refusing more than
  /// [maxBytes]. On either, or when [token] is cancelled, the subscription
  /// is cancelled and [abort] called, so the connection closes instead of
  /// streaming on into this isolate. Unless [keep], the body is read and
  /// dropped.
  static Future<Uint8List> _readBody(
    Stream<List<int>> incoming,
    Duration timeout,
    int? maxBytes,
    Uri url,
    void Function() abort,
    CancellationToken? token, {
    bool keep = true,
  }) {
    final done = Completer<Uint8List>();
    final body = BytesBuilder(copy: false);
    late final StreamSubscription<List<int>> subscription;
    late final Timer timer;
    CancellationListener? cancelled;

    void settle() {
      timer.cancel();
      cancelled?.remove();
    }

    void fail(Object error) {
      if (done.isCompleted) {
        return;
      }
      settle();
      unawaited(subscription.cancel().catchError((Object _) {}));
      abort();
      done.completeError(error);
    }

    timer = Timer(
      timeout,
      () => fail(TimeoutException('The response body was too slow.', timeout)),
    );
    try {
      subscription = incoming.listen(
        (chunk) {
          if (keep) {
            body.add(chunk);
          }
          if (maxBytes != null && body.length > maxBytes) {
            fail(ResponseTooLargeException(url, maxBytes));
          }
        },
        onError: (Object error) {
          if (!done.isCompleted) {
            settle();
            done.completeError(error);
          }
        },
        onDone: () {
          if (!done.isCompleted) {
            settle();
            done.complete(body.takeBytes());
          }
        },
        cancelOnError: true,
      );
    } on Object {
      timer.cancel(); // Somebody listens to it already.
      rethrow;
    }
    cancelled = token?.onCancel(
      () => fail(OperationCancelledException(token.reason)),
    );
    return done.future;
  }

  /// How long a failed download waits for its sink to remove what it
  /// wrote.
  static const Duration _sinkCleanup = Duration(seconds: 2);

  /// The body of [incoming]. One that is not compressed as its
  /// `Content-Encoding` says fails with a [FormatException] in dart:io: it is
  /// a failure of the server like any other, as in Laravel.
  Stream<List<int>> _decoded(io.HttpClientResponse incoming) {
    final isZipped =
        _unzips &&
        incoming.compressionState ==
            io.HttpClientResponseCompressionState.compressed;
    final body = isZipped
        ? Stream<List<int>>.eventTransformed(incoming, _Unzipped.new)
        : incoming;
    return body.handleError(
      (Object _) => throw const io.HttpException(
        'The body is not compressed as its Content-Encoding says',
      ),
      test: (error) => error is FormatException,
    );
  }

  /// Closes the connection of a response whose body nobody listens to.
  static void _closeUnread(io.HttpClientResponse incoming) => unawaited(
    incoming.detachSocket().then<void>(
      (socket) => socket.destroy(),
      onError: (Object _) {},
    ),
  );

  /// Throws when [incoming] says it is longer than [maxBytes]; not a byte
  /// of it is read: the socket is closed under the client.
  static void _refuseDeclared(
    io.HttpClientResponse incoming,
    int? maxBytes,
    Uri url,
    io.HttpClientRequest outgoing,
  ) {
    if (maxBytes == null || incoming.contentLength <= maxBytes) {
      return;
    }
    // Asked only here: a client written by hand may not have it.
    if (outgoing.method.toUpperCase() == 'HEAD' || incoming.statusCode == 304) {
      return; // Without a body: it says what a GET would give.
    }
    _closeUnread(incoming);
    throw ResponseTooLargeException(url, maxBytes);
  }

  /// Streams the body [incoming] into [sink] within [timeout], refusing more
  /// than [maxBytes], and returns the bytes written. The sink takes the body
  /// as fast as it writes it (the socket waits for it), so the body is never
  /// held whole. On the deadline, the limit or the cancel of [token] the
  /// connection is closed ([abort], and [closeUnread] while nobody listens to
  /// the body) and the sink sees an error, so it keeps no partial file. An
  /// error of the sink itself comes out as a [_SinkError].
  ///
  /// [onReceived] is called once the whole body has come. From then on the
  /// sink takes the time it takes to finish, and only a cancel ends the
  /// wait for it.
  static Future<int> _sinkBody(
    Stream<List<int>> incoming,
    Duration timeout,
    int? maxBytes,
    Uri url,
    void Function() abort,
    void Function() closeUnread,
    _Sink sink,
    CancellationToken? token,
    void Function() onReceived,
  ) async {
    var written = 0;
    Object? fromNetwork;
    StreamSubscription<List<int>>? subscription;
    late final StreamController<List<int>> body;
    final failed = Completer<Never>();
    var closed = false;

    // Stops reading the body and closes the connection. Once the response
    // has come, aborting the request no longer does: a body being read is
    // cancelled, and one never read (a sink that failed or stalled before
    // reading) has its socket closed under the client.
    void closeConnection() {
      if (closed) {
        return;
      }
      closed = true;
      final listened = subscription;
      if (listened == null) {
        closeUnread();
      } else {
        unawaited(listened.cancel().catchError((Object _) {}));
      }
      abort();
    }

    void fail(Object error) {
      if (fromNetwork != null || body.isClosed) {
        return;
      }
      fromNetwork = error;
      closeConnection();
      body
        ..addError(error)
        ..close();
      // A sink that has stopped reading (a stalled disk) does not see the
      // error: the wait ends on it anyway.
      failed.completeError(error);
    }

    body = StreamController<List<int>>(
      onListen: () => subscription = incoming.listen(
        (chunk) {
          written += chunk.length;
          if (maxBytes != null && written > maxBytes) {
            fail(ResponseTooLargeException(url, maxBytes));
          } else {
            body.add(chunk);
          }
        },
        onError: fail,
        onDone: () {
          if (!body.isClosed) {
            body.close();
            onReceived();
          }
        },
        cancelOnError: true,
      ),
      onPause: () => subscription?.pause(),
      onResume: () => subscription?.resume(),
      onCancel: () => subscription?.cancel(),
    );
    final timer = Timer(
      timeout,
      () => fail(TimeoutException('The response body was too slow.', timeout)),
    );
    final cancelled = token?.onCancel(() {
      final error = OperationCancelledException(token.reason);
      fail(error);
      if (!failed.isCompleted) {
        // The sink has the whole body, and finishes it unwatched.
        failed.completeError(error);
      }
    });
    // A disk of the application may throw at once, with the timer and the
    // reading already begun.
    final writing = Future<void>.sync(() => sink.write(body.stream));
    try {
      await Future.any([writing, failed.future]);
    } on Object catch (error, stackTrace) {
      if (fromNetwork != null) {
        // The sink sees the error too: let it remove what it wrote, unless
        // it has stalled.
        await writing
            .then<void>((_) {}, onError: (Object _) {})
            .timeout(_sinkCleanup, onTimeout: () {});
        Error.throwWithStackTrace(fromNetwork!, stackTrace);
      }
      closeConnection();
      throw _SinkError(error, stackTrace);
    } finally {
      timer.cancel();
      cancelled?.remove();
    }
    return written;
  }

  /// [answer] of a fake, with a streamed body read or, when successful,
  /// written to [sink], by the rules of one from the network: [maxBytes],
  /// the time [left] and the cancel of [token].
  static Future<ClientResponse> _fakeBody(
    ClientResponse answer,
    Uri url,
    Duration Function() left,
    int? maxBytes,
    _Sink? sink,
    CancellationToken? token,
    void Function() onReceived,
  ) async {
    final stream = answer._stream;
    if (sink == null && stream == null) {
      if (maxBytes != null && answer.bodyBytes.length > maxBytes) {
        throw ResponseTooLargeException(url, maxBytes);
      }
      return answer;
    }
    void noConnection() {}
    final source = stream ?? Stream.value(answer.bodyBytes);
    if (sink != null && answer.successful) {
      final written = await _sinkBody(
        source,
        left(),
        maxBytes,
        url,
        noConnection,
        noConnection,
        sink,
        token,
        onReceived,
      );
      return ClientResponse(
        answer.status,
        '',
        headers: answer.headers,
        bytesWritten: written,
      );
    }
    final all = await _readBody(
      source,
      left(),
      maxBytes,
      url,
      noConnection,
      token,
    );
    return ClientResponse(
      answer.status,
      utf8.decode(all, allowMalformed: true),
      headers: answer.headers,
      bodyBytes: all,
    );
  }

  /// Closes pooled connections (called when the application shuts down).
  void close() {
    _client?.close(force: true);
    _client = null;
  }
}

/// A request being configured (Laravel's `PendingRequest`).
final class PendingRequest {
  PendingRequest._(this._factory);

  final HttpClientFactory _factory;
  String? _baseUrl;
  final Headers _headers = Headers({'user-agent': 'Daravel'});
  Duration _timeout = const Duration(seconds: 30);
  int _tries = 1;
  Duration _retryDelay = Duration.zero;
  bool Function(ClientResponse? response, Object? error)? _retryWhen;
  Duration Function(int attempt)? _retryBackoff;
  double _retryJitter = 0;
  bool _honorRetryAfter = false;
  Duration _maxRetryAfter = const Duration(seconds: 10);
  BreakerSettings? _breaker;
  bool _asForm = false;
  _Sink? _sink;

  /// Streams the body of a successful (2xx) response to [path] on [disk],
  /// as Laravel's `sink()`, through [Disk.putStream]: it is written as it
  /// arrives, never held whole in memory, and the response's `body` is
  /// empty, its [ClientResponse.bytesWritten] the bytes written.
  ///
  /// A failed response is read as usual and not written, so its body
  /// stays readable and a file already at [path] is kept. The timeout and
  /// [maxResponseSize] (32 MiB by default; raise it, or `null`, for larger
  /// downloads) cover the download: past either it is aborted, and a disk
  /// that writes through a temporary file (the local disk) keeps no part
  /// of it. An error of the disk is thrown as it is, not as a
  /// [ConnectionException].
  PendingRequest sink(Disk disk, String path) {
    _sink = _DiskSink(disk, path);
    return this;
  }

  /// Streams the body of a successful response to [file], as [sink] does:
  /// through a temporary file beside it, renamed over [file] once complete,
  /// so a failed download leaves [file] as it was. Missing directories are
  /// created.
  PendingRequest sinkToFile(io.File file) {
    _sink = _FileSink(file);
    return this;
  }

  final List<_Attachment> _attachments = [];

  static final RegExp _token = RegExp(r"^[!#$%&'*+\-.^_`|~0-9A-Za-z]+$");

  /// Sends the request as `multipart/form-data` with [contents] as the
  /// part [name], as Laravel's `attach()`: a `String` (UTF-8), bytes, a
  /// `Stream<List<int>>` or a `File`. `form:` fields, or the entries of a
  /// `json:` map, become text parts before the attachments (a nested map
  /// or list as its JSON).
  ///
  /// The body is streamed: a file or stream is read as the connection
  /// takes it, never held in memory. With every length known (a file's
  /// own, a stream's [length]) the request has an exact `Content-Length`;
  /// otherwise it is sent chunked. A stream that gives another length than
  /// [length] fails with a [StateError]. A stream can be read once, so a
  /// request with one is not retried; a file is read again on each try.
  ///
  /// [filename] defaults to a file's name; [contentType] to the type its
  /// extension names (`application/octet-stream` when none does), and to
  /// none for a part without a file name. [headers] are added to the
  /// part. A header that would break the part (a line break, a bad name)
  /// or that the part sets itself (`Content-Disposition`, `Content-Type`)
  /// is an [ArgumentError]. In the part's headers only `"`, CR and LF of
  /// [name] and [filename] are percent-encoded, as browsers do; the rest
  /// goes as UTF-8.
  PendingRequest attach(
    String name,
    Object contents, {
    String? filename,
    String? contentType,
    int? length,
    Map<String, String> headers = const {},
  }) {
    if (contents is! String &&
        contents is! List<int> &&
        contents is! Stream<List<int>> &&
        contents is! io.File) {
      throw ArgumentError.value(
        contents,
        'contents',
        'A String, List<int>, Stream<List<int>> or File',
      );
    }
    if (length != null && length < 0) {
      throw RangeError.range(length, 0, null, 'length');
    }
    _checkHeaderValue(contentType, 'contentType');
    for (final MapEntry(:key, :value) in headers.entries) {
      if (!_token.hasMatch(key)) {
        throw ArgumentError.value(key, 'headers', 'Not a header name');
      }
      final lower = key.toLowerCase();
      if (lower == 'content-disposition' || lower == 'content-type') {
        throw ArgumentError.value(
          key,
          'headers',
          'Set by name, filename and contentType',
        );
      }
      _checkHeaderValue(value, 'headers');
    }
    _attachments.add(
      _Attachment(
        name,
        contents,
        filename:
            filename ??
            (contents is io.File ? p.basename(contents.path) : null),
        contentType: contentType,
        length: length,
        headers: Map.of(headers),
      ),
    );
    return this;
  }

  static void _checkHeaderValue(String? value, String name) {
    if (value != null && (value.contains('\r') || value.contains('\n'))) {
      throw ArgumentError.value(
        value,
        name,
        'A header value has no line break',
      );
    }
  }

  /// Resolves relative URLs against [url].
  PendingRequest baseUrl(String url) {
    _baseUrl = url;
    return this;
  }

  /// Adds [headers].
  PendingRequest withHeaders(Map<String, String> headers) {
    headers.forEach(_headers.set);
    return this;
  }

  /// Sends `Authorization: <type> <token>`.
  PendingRequest withToken(String token, {String type = 'Bearer'}) {
    _headers.set('authorization', '$type $token'.trim());
    return this;
  }

  /// Sends HTTP basic authentication.
  PendingRequest withBasicAuth(String username, String password) {
    _headers.set(
      'authorization',
      'Basic ${base64.encode(utf8.encode('$username:$password'))}',
    );
    return this;
  }

  /// Sets the `User-Agent` header.
  PendingRequest withUserAgent(String userAgent) {
    _headers.set('user-agent', userAgent);
    return this;
  }

  /// Sets the `Accept` header to [contentType].
  PendingRequest accept(String contentType) {
    _headers.set('accept', contentType);
    return this;
  }

  /// Accepts JSON.
  PendingRequest acceptJson() => accept('application/json');

  /// Sends `json:` bodies as JSON (the default).
  PendingRequest asJson() {
    _asForm = false;
    return this;
  }

  /// Sends `json:` maps as `application/x-www-form-urlencoded`, as PHP's
  /// `http_build_query` writes them: `items[0][price]=p_1` for a list and a
  /// map, 1 and 0 for a boolean, and nothing for `null`.
  PendingRequest asForm() {
    _asForm = true;
    return this;
  }

  /// Fails a request after [timeout]; 30 s by default, as in Laravel. It is
  /// one deadline for connecting, sending and reading the whole body, and
  /// when it passes the connection is closed, so the server stops sending.
  PendingRequest timeout(Duration timeout) {
    _timeout = timeout;
    return this;
  }

  /// Returns a redirect (301, 302, 303, 307, 308) as the response instead of
  /// following it, as Laravel's `withoutRedirecting()`: for a URL whose
  /// answer must come from that host and over that scheme. By default up to
  /// five are followed, to any host: those of a `GET` or `HEAD`, and the 303
  /// of a `POST`, with a `GET`.
  ///
  /// Another origin gets no `Authorization` and no `Cookie`, but every other
  /// header, as in Laravel: use this for a request with a key in a header of
  /// its own, such as `X-Api-Key`.
  PendingRequest withoutRedirecting() {
    _followRedirects = false;
    return this;
  }

  bool _followRedirects = true;

  /// Refuses a response body over [bytes] with [ResponseTooLargeException],
  /// closing the connection (`null` for no limit). The default is the
  /// factory's `maxResponseBytes`, 32 MiB.
  PendingRequest maxResponseSize(int? bytes) {
    if (bytes != null && bytes < 0) {
      throw RangeError.range(bytes, 0, null, 'bytes');
    }
    _maxResponseBytes = bytes;
    _maxResponseBytesSet = true;
    return this;
  }

  int? _maxResponseBytes;
  bool _maxResponseBytesSet = false;

  /// Tries up to [times] times in total, waiting [delay] between tries, when
  /// the connection fails or the response is a client or server error (or
  /// when [when] says so: [Http.retryOnConnectionOr5xx] leaves other 4xx
  /// alone). The last response is returned either way; the default retries
  /// every failed response, as Laravel's `Http::retry()` does. It does not
  /// send a `POST` or `PATCH` ([Http.isIdempotent]) again when the connection
  /// fails once the status and all headers of its answer have come: [when]
  /// may. One whose connection fails before that is sent again, though the
  /// server may have done what it asked; [Http.retryOnConnectionOr5xx] does
  /// not do that. A `POST` that
  /// was answered with a `303` is not sent again, whatever [when] says, when
  /// the `GET` that follows fails.
  ///
  /// [backoff] gives the wait after try `attempt` (from 1) instead of
  /// [delay] ([Http.exponentialBackoff], [Http.backoffSequence]); [jitter]
  /// (0 to 1) spreads each wait by up to that fraction either way, so
  /// clients that failed together do not retry together. With
  /// [honorRetryAfter], a `429` or `503` carrying `Retry-After` waits what
  /// it says instead, at most [maxRetryAfter].
  PendingRequest retry(
    int times, {
    Duration delay = const Duration(milliseconds: 100),
    bool Function(ClientResponse? response, Object? error)? when,
    Duration Function(int attempt)? backoff,
    double jitter = 0,
    bool honorRetryAfter = false,
    Duration maxRetryAfter = const Duration(seconds: 10),
  }) {
    if (jitter < 0 || jitter > 1) {
      throw ArgumentError.value(jitter, 'jitter', 'must be from 0 to 1');
    }
    _tries = times < 1 ? 1 : times;
    _retryDelay = delay;
    _retryWhen = when;
    _retryBackoff = backoff;
    _retryJitter = jitter;
    _honorRetryAfter = honorRetryAfter;
    _maxRetryAfter = maxRetryAfter;
    return this;
  }

  /// Stops calling [service] for a while once it keeps failing, so that
  /// with one that hangs not every caller waits for its timeout.
  /// Daravel-only.
  ///
  /// Calls throw [HttpBreakerException] at once when at least [failures]
  /// tries have failed [within] a sliding window (connection errors,
  /// timeouts and 5xx; not 4xx), and they are at least [share] of the tries
  /// that finished: half of them, so that a busy service with a few errors
  /// stays in use. With a [share] of 0 the number alone decides.
  ///
  /// Old successes do not hide that a service has died: the share is met
  /// too when it is met over the latest part of the window, a fifth of it
  /// or more. When every call fails, the breaker opens at the first failure
  /// that is number [failures] or later and comes a fifth of [within]
  /// (12 s) after the first, or sooner; one caller that waits 30 s for each
  /// call never has five of them within a minute.
  ///
  /// A call cut off by the deadline of the request or job that made it is a
  /// failure too once it has run for 10 s. One cut off sooner, or cancelled
  /// for another reason, counts neither way.
  ///
  /// When [coolDown] has passed one call goes through while the others
  /// still fail: an answer below 500 lets every call through again, another
  /// failure starts the cool-down again.
  ///
  /// Every try of [retry] counts. Once the breaker has opened no further
  /// try is made, and the call ends with the answer or the error of its
  /// own last try. A call refused at the start is not retried.
  ///
  /// With [maxConcurrent], a call made while that many run is refused at
  /// once too ([HttpBreakerException.isFull]): it bounds what waits on a
  /// service in the time before its first timeouts.
  ///
  /// Calls that name the same [service] share the count, whatever their
  /// URL; without a name it is the host and port of the URL. The settings are
  /// those of each call, except [within], of which one holds for all calls
  /// to a service: configure a service in one place. The window is counted
  /// in tenths and may be up to one longer. Each isolate counts for
  /// itself.
  PendingRequest breaker({
    String? service,
    int failures = 5,
    double share = 0.5,
    Duration within = const Duration(minutes: 1),
    Duration coolDown = const Duration(seconds: 30),
    int? maxConcurrent,
  }) {
    if (service != null && service.isEmpty) {
      throw ArgumentError.value(service, 'service', 'must not be empty');
    }
    if (failures < 1) {
      throw ArgumentError.value(failures, 'failures', 'must be 1 or more');
    }
    if (!(share >= 0 && share <= 1)) {
      throw ArgumentError.value(share, 'share', 'must be from 0 to 1');
    }
    if (within <= Duration.zero) {
      throw ArgumentError.value(within, 'within', 'must be above zero');
    }
    if (coolDown <= Duration.zero) {
      throw ArgumentError.value(coolDown, 'coolDown', 'must be above zero');
    }
    if (maxConcurrent != null && maxConcurrent < 1) {
      throw ArgumentError.value(
        maxConcurrent,
        'maxConcurrent',
        'must be 1 or more',
      );
    }
    _breaker = (
      service: service,
      failures: failures,
      share: share,
      within: within,
      coolDown: coolDown,
      maxConcurrent: maxConcurrent,
    );
    return this;
  }

  /// The wait after try [attempt], which got [response].
  Duration _retryWait(int attempt, ClientResponse? response) {
    if (_honorRetryAfter &&
        response != null &&
        (response.status == 429 || response.status == 503)) {
      final asked = _retryAfter(response.header('retry-after'));
      if (asked != null) {
        return asked > _maxRetryAfter ? _maxRetryAfter : asked;
      }
    }
    final wait = _retryBackoff?.call(attempt) ?? _retryDelay;
    if (_retryJitter == 0 || wait <= Duration.zero) {
      return wait;
    }
    final spread = 1 + (_factory._random.nextDouble() * 2 - 1) * _retryJitter;
    return Duration(microseconds: (wait.inMicroseconds * spread).round());
  }

  /// `Retry-After` as seconds or an HTTP date; null when absent or bad.
  static Duration? _retryAfter(String? value) {
    if (value == null) {
      return null;
    }
    final seconds = int.tryParse(value.trim());
    if (seconds != null) {
      return Duration(seconds: seconds < 0 ? 0 : seconds);
    }
    try {
      final left = io.HttpDate.parse(value.trim()).difference(DateTime.now());
      return left.isNegative ? Duration.zero : left;
    } on Object {
      return null;
    }
  }

  /// Sends `GET` [url] with the [query] parameters.
  Future<ClientResponse> get(String url, {Map<String, Object?>? query}) =>
      send('GET', url, query: query);

  /// Sends `HEAD` [url].
  Future<ClientResponse> head(String url, {Map<String, Object?>? query}) =>
      send('HEAD', url, query: query);

  /// Sends `POST` [url] with a body.
  Future<ClientResponse> post(
    String url, {
    Object? json,
    Map<String, String>? form,
    String? body,
  }) => send('POST', url, json: json, form: form, body: body);

  /// Sends `PUT` [url] with a body.
  Future<ClientResponse> put(
    String url, {
    Object? json,
    Map<String, String>? form,
    String? body,
  }) => send('PUT', url, json: json, form: form, body: body);

  /// Sends `PATCH` [url] with a body.
  Future<ClientResponse> patch(
    String url, {
    Object? json,
    Map<String, String>? form,
    String? body,
  }) => send('PATCH', url, json: json, form: form, body: body);

  /// Sends `DELETE` [url].
  Future<ClientResponse> delete(
    String url, {
    Object? json,
    Map<String, Object?>? query,
  }) => send('DELETE', url, json: json, query: query);

  /// Sends the request, retrying as configured.
  Future<ClientResponse> send(
    String method,
    String url, {
    Map<String, Object?>? query,
    Object? json,
    Map<String, String>? form,
    String? body,
  }) async {
    final request = _build(method, url, query, json, form, body);
    final mark = WaitMark.enter(WaitKind.http, request.url.host);
    try {
      return await _sendRetrying(request);
    } finally {
      mark?.leave();
    }
  }

  Future<ClientResponse> _sendRetrying(ClientRequest request) async {
    ClientResponse? response;
    ConnectionException? error;
    StackTrace? stackTrace;
    var redirected = false;
    var answering = false;
    ClientResponse outcome() => error == null
        ? response!
        : Error.throwWithStackTrace(error, stackTrace!);

    for (var attempt = 1; ; attempt++) {
      BreakerTry? guard;
      if (_breaker case final settings?) {
        try {
          guard = _factory.breakers.enter(request.url, settings);
        } on HttpBreakerException {
          if (attempt == 1) {
            rethrow;
          }
          // Others opened it during the wait: this call's own last answer
          // says more than the refusal.
          return outcome();
        }
      }
      response = error = stackTrace = null;
      answering = false;
      try {
        response = await _factory._send(
          request,
          _timeout,
          _maxResponseBytesSet ? _maxResponseBytes : _factory.maxResponseBytes,
          _sink,
          _followRedirects,
          guard,
          () => redirected = true,
          () => answering = true,
        );
      } on ConnectionException catch (e, s) {
        error = e;
        stackTrace = s;
      } on _BodyError catch (e) {
        // An attachment failed to read (or gave another length than it
        // said): its own error, not a connection one.
        guard?.excuse();
        Error.throwWithStackTrace(e.error, e.stackTrace);
      } on _SinkError catch (e) {
        // The disk or file failed, maybe with a ConnectionException of its
        // own. The server has answered: a retry would ask it twice.
        guard?.excuse();
        Error.throwWithStackTrace(e.error, e.stackTrace);
      } on OperationCancelledException catch (e) {
        if (e.reason is PastDeadline) {
          guard?.cutOff();
        }
        rethrow;
      } finally {
        guard?.leave(response, error);
      }
      final retryable =
          _retryWhen?.call(response, error) ??
          // An answer that broke off: the server may have done what a POST
          // asked.
          (error != null
              ? !answering || Http.isIdempotent(request.method)
              : response!.failed);
      // A stream attachment was read by this try: it cannot be sent again.
      final once = request._multipart?.oneShot ?? false;
      final refused = guard != null && !guard.mayFollow;
      // The server has done what the POST asked: only the GET it sent the
      // client to has failed, and another try would begin with the POST.
      final done = redirected && request.method == 'POST';
      if (attempt >= _tries || !retryable || once || refused || done) {
        return outcome();
      }
      final wait = _retryWait(attempt, response);
      if (wait > Duration.zero) {
        await HttpClientFactory._unlessCancelled(
          _factory._sleep(wait),
          CancellationToken.current,
        );
      }
    }
  }

  ClientRequest _build(
    String method,
    String url,
    Map<String, Object?>? query,
    Object? json,
    Map<String, String>? form,
    String? body,
  ) {
    var uri = _parseUrl(url);
    final base = _baseUrl;
    if (!uri.hasScheme && base != null) {
      uri = _parseUrl(
        '${base.endsWith('/') ? base.substring(0, base.length - 1) : base}'
        '/${url.startsWith('/') ? url.substring(1) : url}',
      );
    }
    if (query != null && query.isNotEmpty) {
      uri = uri.replace(
        queryParameters: {
          ...uri.queryParametersAll,
          for (final MapEntry(:key, :value) in query.entries)
            if (value != null)
              key: value is Iterable ? [for (final v in value) '$v'] : '$value',
        },
      );
    }
    final headers = Headers();
    for (final MapEntry(:key, :value) in _headers.entries) {
      for (final item in value) {
        headers.add(key, item);
      }
    }
    if (_attachments.isNotEmpty) {
      if (body != null) {
        throw ArgumentError.value(
          body,
          'body',
          'A request with attachments sends a multipart body: give its '
              'fields in form: or a json: map',
        );
      }
      if (json != null && json is! Map) {
        throw ArgumentError.value(
          json,
          'json',
          'A request with attachments takes a json: map, whose entries '
              'become text parts',
        );
      }
      final fields = <String, String>{
        ...?form,
        if (json is Map)
          for (final MapEntry(:key, :value) in json.entries)
            if (value != null)
              '$key': value is Map || value is List
                  ? jsonEncode(value)
                  : '$value',
      };
      final boundary = _Multipart.newBoundary();
      headers.set('content-type', 'multipart/form-data; boundary=$boundary');
      return ClientRequest._multipart(
        method.toUpperCase(),
        uri,
        headers,
        _Multipart(boundary, [
          for (final MapEntry(:key, :value) in fields.entries)
            _Attachment(key, value),
          ..._attachments,
        ]),
      );
    }
    var payload = body ?? '';
    final formData = form != null
        ? Uri(queryParameters: form).query
        : _asForm && json is Map
        ? encodePhpQuery({for (final e in json.entries) '${e.key}': e.value})
              .replaceAll('%20', '+')
        : null;
    if (formData != null) {
      payload = formData;
      headers.set('content-type', 'application/x-www-form-urlencoded');
    } else if (json != null) {
      payload = jsonEncode(json);
      // The caller's own is kept: `application/vnd.api+json`.
      if (!(headers.first('content-type') ?? '').contains('json')) {
        headers.set('content-type', 'application/json');
      }
    }
    return ClientRequest(method.toUpperCase(), uri, headers, payload);
  }
}

/// An outgoing request, as sent (and as recorded by [HttpFake]).
final class ClientRequest {
  /// A request of [method] to [url], as a fake sees it; a multipart one
  /// with its [parts].
  ClientRequest(
    this.method,
    this.url,
    this.headers,
    this.body, {
    List<ClientPart> parts = const [],
  }) : parts = List.unmodifiable(parts),
       _multipart = null;

  ClientRequest._multipart(
    this.method,
    this.url,
    this.headers,
    _Multipart multipart,
  ) : body = '',
      parts = const [],
      _multipart = multipart;

  /// The parts of a multipart request as [HttpFake] records them, in the
  /// order sent: the text fields, then the attachments. Empty otherwise.
  final List<ClientPart> parts;

  /// The body to send of a multipart request; null otherwise.
  final _Multipart? _multipart;

  /// Whether the request is `multipart/form-data` ([PendingRequest.attach]).
  bool get isMultipart =>
      (headers.first('content-type') ?? '').startsWith('multipart/form-data');

  /// Whether a part [name] was sent (Laravel's `hasFile`), holding
  /// [contents] (a `String`, or bytes) and named [filename] when given.
  bool hasFile(String name, {Object? contents, String? filename}) => parts.any(
    (part) =>
        part.name == name &&
        (filename == null || part.filename == filename) &&
        switch (contents) {
          null => true,
          final String text => part.text == text,
          final List<int> bytes => const ListEquality<int>().equals(
            part.bytes,
            bytes,
          ),
          _ => false,
        },
  );

  /// The HTTP method, upper case.
  final String method;

  /// The full URL.
  final Uri url;

  /// The request headers.
  final Headers headers;

  /// The body as text.
  final String body;

  /// The first value of the header [name], or null.
  String? header(String name) => headers.first(name);

  /// Whether the body is JSON.
  bool get isJson => (headers.first('content-type') ?? '').contains('json');

  /// The decoded JSON or form body as a map (empty when there is none).
  /// Of a multipart request: each text part's value, and each file part
  /// as its [ClientPart].
  Map<String, Object?> data() {
    if (parts.isNotEmpty) {
      return {
        for (final part in parts) part.name: part.isFile ? part : part.text,
      };
    }
    if (body.isEmpty) {
      return const {};
    }
    if (isJson) {
      final decoded = jsonDecode(body);
      return decoded is Map<String, Object?> ? decoded : {'': decoded};
    }
    return Uri.splitQueryString(body);
  }

  /// A value of the body by dot path (`customer.email`).
  Object? json([String? key]) {
    final decoded = body.isEmpty ? null : jsonDecode(body);
    return key == null ? decoded : _dig(decoded, key);
  }

  @override
  String toString() => '$method $url';
}

/// One part of a multipart request, as [HttpFake] records it
/// ([ClientRequest.parts]): a text field or an attachment.
final class ClientPart {
  /// The part [name] holding [bytes].
  const ClientPart(
    this.name,
    this.bytes, {
    this.filename,
    this.contentType,
    this.headers = const {},
  });

  /// The field name.
  final String name;

  /// The contents, read.
  final List<int> bytes;

  /// The file name, or null for a part sent without one.
  final String? filename;

  /// The part's `Content-Type`, or null without one.
  final String? contentType;

  /// The part's other headers.
  final Map<String, String> headers;

  /// Whether the part has a file name.
  bool get isFile => filename != null;

  /// The contents as UTF-8 text.
  String get text => utf8.decode(bytes, allowMalformed: true);

  @override
  String toString() =>
      'ClientPart($name${filename == null ? '' : ', $filename'}, '
      '${bytes.length} bytes)';
}

/// An attached part, before it is sent: its contents are read only then.
final class _Attachment {
  _Attachment(
    this.name,
    this.contents, {
    this.filename,
    this.contentType,
    this.length,
    this.headers = const {},
  });

  final String name;

  /// A `String`, a `List<int>`, a `Stream<List<int>>` or an `io.File`.
  final Object contents;
  final String? filename;
  final String? contentType;

  /// The length a stream gives, when known.
  final int? length;
  final Map<String, String> headers;

  String? get type =>
      contentType ??
      (filename == null
          ? null
          : lookupMimeType(filename!) ?? 'application/octet-stream');

  /// The length of the contents, or null for a stream without one.
  Future<int?> size() async => switch (contents) {
    final String text => utf8.encode(text).length,
    final List<int> bytes => bytes.length,
    final io.File file => await file.length(),
    _ => length,
  };

  /// The contents, read as they are sent; of a file no more than the
  /// [measured] bytes that its request has announced.
  Stream<List<int>> read([int? measured]) async* {
    switch (contents) {
      case final String text:
        yield utf8.encode(text);
      case final List<int> bytes:
        yield bytes;
      case final io.File file:
        yield* file.openRead(0, measured);
      case final Stream<List<int>> stream:
        final expected = length;
        var count = 0;
        await for (final chunk in stream) {
          count += chunk.length;
          if (expected != null && count > expected) {
            throw StateError(_mismatch(count, expected));
          }
          yield chunk;
        }
        if (expected != null && count != expected) {
          throw StateError(_mismatch(count, expected));
        }
    }
  }

  String _mismatch(int count, int expected) =>
      'Attachment [$name] gave ${count > expected ? 'more than ' : ''}'
      '$count bytes where its length is $expected.';
}

/// An error of an attachment while the body was sent, told apart from the
/// connection's own errors.
final class _BodyError {
  _BodyError(this.error, this.stackTrace);

  final Object error;
  final StackTrace stackTrace;
}

/// A `multipart/form-data` body (RFC 7578), written part by part.
final class _Multipart {
  _Multipart(this.boundary, this.parts);

  final String boundary;
  final List<_Attachment> parts;

  static final math.Random _random = math.Random.secure();
  static const String _chars =
      'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789';

  /// A boundary no part is expected to contain: 32 random characters.
  static String newBoundary() =>
      'daravel-${String.fromCharCodes([for (var i = 0; i < 32; i++) _chars.codeUnitAt(_random.nextInt(_chars.length))])}';

  /// Whether a part is a stream, which can be read once.
  bool get oneShot => parts.any((part) => part.contents is Stream);

  static const List<int> _crlf = [13, 10];

  /// [value] in a quoted header parameter: `"`, CR and LF percent-encoded,
  /// as the HTML standard writes form data, so a name cannot add headers.
  static String _quote(String value) => value
      .replaceAll('"', '%22')
      .replaceAll('\r', '%0D')
      .replaceAll('\n', '%0A');

  List<int> _head(_Attachment part) {
    final head = StringBuffer('--$boundary\r\n')
      ..write('content-disposition: form-data; name="${_quote(part.name)}"');
    if (part.filename case final filename?) {
      head.write('; filename="${_quote(filename)}"');
    }
    head.write('\r\n');
    if (part.type case final type?) {
      head.write('content-type: $type\r\n');
    }
    for (final MapEntry(:key, :value) in part.headers.entries) {
      head.write('$key: $value\r\n');
    }
    head.write('\r\n');
    return utf8.encode(head.toString());
  }

  List<int> get _tail => utf8.encode('--$boundary--\r\n');

  /// The length of each part, null for a stream's that is unknown. They
  /// belong to one try: another one of the same request may find a file
  /// longer. A missing file throws here, as a [_BodyError].
  Future<List<int?>> lengths() async {
    try {
      return [for (final part in parts) await part.size()];
    } on Object catch (error, stackTrace) {
      throw _BodyError(error, stackTrace);
    }
  }

  /// The length of the whole body whose parts have [lengths], or null when
  /// one is unknown.
  int? total(List<int?> lengths) {
    var total = _tail.length;
    for (final (i, part) in parts.indexed) {
      final size = lengths[i];
      if (size == null) {
        return null;
      }
      total += _head(part).length + size + _crlf.length;
    }
    return total;
  }

  /// The body, each file and stream read as it is sent, a file as long as in
  /// [lengths]. An error of a part comes out as a [_BodyError].
  Stream<List<int>> body(List<int?> lengths) async* {
    for (final (i, part) in parts.indexed) {
      yield _head(part);
      // yield* passes a part's errors on as they are: wrap them.
      yield* part.read(lengths[i]).transform(_wrapErrors);
      yield _crlf;
    }
    yield _tail;
  }

  static final StreamTransformer<List<int>, List<int>> _wrapErrors =
      StreamTransformer.fromHandlers(
        handleError: (error, stackTrace, sink) =>
            sink.addError(_BodyError(error, stackTrace), stackTrace),
      );

  /// [request] as [HttpFake] records it: every part read into memory by
  /// [readAll].
  Future<ClientRequest> recorded(
    ClientRequest request,
    Future<Uint8List> Function(Stream<List<int>> part) readAll,
  ) async {
    final all = BytesBuilder(copy: false);
    final read = <ClientPart>[];
    for (final part in parts) {
      final contents = await readAll(part.read());
      read.add(
        ClientPart(
          part.name,
          contents,
          filename: part.filename,
          contentType: part.type,
          headers: part.headers,
        ),
      );
      all
        ..add(_head(part))
        ..add(contents)
        ..add(_crlf);
    }
    all.add(_tail);
    return ClientRequest(
      request.method,
      request.url,
      request.headers,
      utf8.decode(all.takeBytes(), allowMalformed: true),
      parts: read,
    );
  }
}

/// A response to an outgoing request (Laravel's `Http\Client\Response`).
final class ClientResponse {
  /// A response with [status] and [body]; tests build them for fakes.
  ClientResponse(
    this.status,
    this.body, {
    Headers? headers,
    this._bodyBytes,
    this.bytesWritten,
  }) : headers = headers ?? Headers(),
       _stream = null;

  ClientResponse._streamed(this.status, this.headers, Stream<List<int>> body)
    : body = '',
      _bodyBytes = null,
      bytesWritten = null,
      _stream = body;

  /// A stubbed response: maps and lists become JSON, and a
  /// `Stream<List<int>>` is the body as it comes (read once: a stub that
  /// answers more than one request returns it from a function).
  factory ClientResponse.fake(
    Object? body, {
    int status = 200,
    Map<String, String> headers = const {},
  }) {
    final all = Headers(headers);
    if (body is Stream<List<int>>) {
      return ClientResponse._streamed(status, all, body);
    }
    final String text;
    if (body is String) {
      text = body;
    } else if (body == null) {
      text = '';
    } else {
      text = jsonEncode(body);
      if (!all.has('content-type')) {
        all.set('content-type', 'application/json');
      }
    }
    return ClientResponse(status, text, headers: all);
  }

  /// The status code.
  final int status;

  /// The body as text (UTF-8; malformed bytes become U+FFFD).
  final String body;

  final Uint8List? _bodyBytes;

  /// The body of a fake that streams it, read by the client.
  final Stream<List<int>>? _stream;

  /// The bytes written to the disk or file of [PendingRequest.sink] or
  /// [PendingRequest.sinkToFile]; null when the body was not written there
  /// (no sink, or a failed response).
  final int? bytesWritten;

  /// The body as received, for binary responses (an image, a PDF); for a
  /// response built from text, its UTF-8 encoding.
  Uint8List get bodyBytes => _bodyBytes ?? utf8.encode(body);

  /// The response headers.
  final Headers headers;

  /// Whether the status is 2xx.
  bool get successful => status >= 200 && status < 300;

  /// Whether the status is 200.
  bool get ok => status == 200;

  /// Whether the status is 3xx.
  bool get redirect => status >= 300 && status < 400;

  /// Whether the status is 4xx.
  bool get clientError => status >= 400 && status < 500;

  /// Whether the status is 5xx.
  bool get serverError => status >= 500;

  /// Whether the status is 4xx or 5xx.
  bool get failed => status >= 400;

  /// The first value of the header [name], or null.
  String? header(String name) => headers.first(name);

  /// The decoded JSON body, or a value in it by dot path.
  Object? json([String? key, Object? fallback]) {
    final Object? decoded;
    try {
      decoded = body.isEmpty ? null : jsonDecode(body);
    } on FormatException {
      return fallback;
    }
    if (key == null) {
      return decoded ?? fallback;
    }
    return _dig(decoded, key) ?? fallback;
  }

  /// The decoded JSON object (empty when the body is not one).
  Map<String, Object?> jsonMap() {
    final decoded = json();
    return decoded is Map<String, Object?> ? decoded : const {};
  }

  /// Throws [RequestException] on a 4xx or 5xx response.
  ClientResponse throwIfFailed() {
    if (failed) {
      throw RequestException(this);
    }
    return this;
  }

  /// Throws [RequestException] on a 4xx; returns this response otherwise.
  ClientResponse throwIfClientError() => clientError ? throwIfFailed() : this;

  /// Throws [RequestException] on a 5xx; returns this response otherwise.
  ClientResponse throwIfServerError() => serverError ? throwIfFailed() : this;
}

/// Responses handed out in order by one stub.
final class ResponseSequence {
  /// Answers a stubbed URL with [responses] in turn.
  ResponseSequence(List<ClientResponse> responses)
    : _responses = List.of(responses);

  final List<ClientResponse> _responses;
  ClientResponse? _whenEmpty;

  /// What to answer once the sequence is exhausted (otherwise a request
  /// past the end throws).
  ResponseSequence whenEmpty(ClientResponse response) {
    _whenEmpty = response;
    return this;
  }

  /// Whether every response was used.
  bool get isEmpty => _responses.isEmpty;

  /// The next response; throws when there is none left.
  ClientResponse next() {
    if (_responses.isNotEmpty) {
      return _responses.removeAt(0);
    }
    final fallback = _whenEmpty;
    if (fallback == null) {
      throw StateError('The response sequence is empty.');
    }
    return fallback;
  }
}

/// Stubs and the requests sent while faking (`Http.fake()`).
final class HttpFake {
  HttpFake._();

  final Map<String, Object> _stubs = {};

  /// Every request the fake answered, in order.
  final List<ClientRequest> recorded = [];

  ClientResponse _answer(ClientRequest request, {required bool preventStray}) {
    recorded.add(request);
    final url = request.url.toString();
    for (final MapEntry(key: pattern, value: stub) in _stubs.entries) {
      if (!_matches(pattern, url)) {
        continue;
      }
      return switch (stub) {
        final ClientResponse response => response,
        final ResponseSequence sequence => sequence.next(),
        final ClientResponse Function(ClientRequest) callback => callback(
          request,
        ),
        _ => throw ArgumentError.value(stub, pattern, 'Unsupported stub'),
      };
    }
    if (preventStray) {
      throw StrayRequestException(request);
    }
    return ClientResponse(200, '');
  }

  /// Laravel's `Str::is(Str::start($pattern, '*'), $url)`.
  static bool _matches(String pattern, String url) {
    final start = pattern.startsWith('*') ? pattern : '*$pattern';
    return globMatches(start, url);
  }

  /// Requests matching [test].
  Iterable<ClientRequest> sent([bool Function(ClientRequest)? test]) =>
      test == null ? recorded : recorded.where(test);

  /// Fails unless a request matching [test] was sent.
  void assertSent(bool Function(ClientRequest request) test) {
    if (!recorded.any(test)) {
      throw StateError(
        'No matching request was sent. Sent: ${recorded.join(', ')}',
      );
    }
  }

  /// Fails if a request matching [test] was sent.
  void assertNotSent(bool Function(ClientRequest request) test) {
    final matching = recorded.where(test).toList();
    if (matching.isNotEmpty) {
      throw StateError('Unexpected request sent: ${matching.first}');
    }
  }

  /// Fails unless exactly [count] requests were sent.
  void assertSentCount(int count) {
    if (recorded.length != count) {
      throw StateError('Expected $count request(s), ${recorded.length} sent.');
    }
  }

  /// Fails if any request was sent.
  void assertNothingSent() => assertSentCount(0);
}

/// The server could not be reached, or did not answer in time.
final class ConnectionException extends DaravelException {
  /// The connection failed with [message]; [isTimeout] when it timed out.
  const ConnectionException(
    super.message, {
    this.isTimeout = false,
    this.mayHaveBeenSent = false,
    this.method,
  });

  /// The method of the request (`POST`), for a retry policy deciding
  /// whether a timeout may be sent again ([Http.isIdempotent]); `null`
  /// when unknown.
  final String? method;

  /// Whether the operation ended because its request deadline elapsed.
  final bool isTimeout;

  /// Whether the request had passed connection opening before the failure,
  /// so the server may have received or processed it. A retry policy must
  /// not resend a non-idempotent request when this is true.
  final bool mayHaveBeenSent;
}

/// A call that [PendingRequest.breaker] did not make: its service kept
/// failing, or has as many calls running as it may. Nothing was sent.
///
/// A [ConnectionException], so code that falls back when the service cannot
/// be reached falls back here too. Uncaught in a request it is answered
/// `503 Service Unavailable` with `Retry-After`, and does not name the
/// service. The log has a line when the breaker opens, not one per call.
final class HttpBreakerException extends ConnectionException
    implements HttpException {
  /// A call to [service] refused for [retryAfter]. The message is one a
  /// client may read, as of every [HttpException]; [toString] names the
  /// service.
  HttpBreakerException(this.service, this.retryAfter, {this.isFull = false})
    : super('Service Unavailable');

  /// The name given to `breaker`, or the host and port.
  final String service;

  /// When a call may go through again: the rest of the cool-down, or 1 s
  /// when that hangs on calls that are running.
  final Duration retryAfter;

  /// Whether `maxConcurrent` refused the call, not a failing service.
  final bool isFull;

  @override
  int get status => 503;

  @override
  Map<String, String> get headers => {'retry-after': _seconds(retryAfter)};

  /// Rounded up: a client that comes back sooner is refused again.
  static String _seconds(Duration wait) =>
      '${(wait.inMilliseconds / 1000).ceil()}';

  @override
  bool get prettyJson => true;

  @override
  Response? render(Request request) => null;

  @override
  String toString() => isFull
      ? 'HttpBreakerException: the HTTP service [$service] has as many calls '
            'running as it may (maxConcurrent)'
      : 'HttpBreakerException: the HTTP service [$service] keeps failing and '
            'is not called for another ${_seconds(retryAfter)}s';
}

/// A response body larger than the request allows
/// (`PendingRequest.maxResponseSize`, `HttpClientFactory.maxResponseBytes`).
/// The connection is closed when it is thrown; it is not retried.
final class ResponseTooLargeException extends DaravelException {
  /// The response from [url] went past [maxBytes].
  ResponseTooLargeException(this.url, this.maxBytes)
    : super('The response from ${_shown(url)} is larger than $maxBytes bytes.');

  /// The URL requested.
  final Uri url;

  /// The limit it went past.
  final int maxBytes;
}

/// Where [PendingRequest.sink] writes a response body.
sealed class _Sink {
  /// Writes [body] as it comes; nothing is kept when it fails.
  Future<void> write(Stream<List<int>> body);
}

final class _DiskSink implements _Sink {
  _DiskSink(this.disk, this.path);

  final Disk disk;
  final String path;

  @override
  Future<void> write(Stream<List<int>> body) => disk.putStream(path, body);
}

final class _FileSink implements _Sink {
  _FileSink(this.file);

  final io.File file;

  static final math.Random _random = math.Random();

  @override
  Future<void> write(Stream<List<int>> body) async {
    await file.parent.create(recursive: true);
    final temp = io.File(
      '${file.path}.${_random.nextInt(1 << 32).toRadixString(36)}.part',
    );
    final out = temp.openWrite();
    try {
      await out.addStream(body);
      await out.close();
      await temp.rename(file.path);
    } on Object {
      try {
        await out.close();
      } on Object {
        // Already closed by the failure.
      }
      if (await temp.exists()) {
        await temp.delete();
      }
      rethrow;
    }
  }
}

/// An error of a sink while the body was written, told apart from the
/// connection's own errors.
final class _SinkError {
  _SinkError(this.error, this.stackTrace);

  final Object error;
  final StackTrace stackTrace;
}

/// A 4xx or 5xx response, thrown by [ClientResponse.throwIfFailed].
final class RequestException extends DaravelException {
  /// Thrown by `throw()` and its forms for a failed [response].
  RequestException(this.response)
    : super('HTTP request returned status code ${response.status}.');

  /// The failed response.
  final ClientResponse response;
}

/// A request that matched no stub while stray requests are prevented.
final class StrayRequestException extends DaravelException {
  /// A request no fake matched while stray requests are prevented.
  StrayRequestException(ClientRequest request)
    : super(
        'Attempted request to [${_shown(request.url)}] without a matching '
        'fake.',
      );
}

Object? _dig(Object? source, String key) {
  Object? current = source;
  for (final segment in key.split('.')) {
    if (current is Map) {
      current = current[segment];
    } else if (current is List) {
      final index = int.tryParse(segment);
      if (index == null || index < 0 || index >= current.length) {
        return null;
      }
      current = current[index];
    } else {
      return null;
    }
  }
  return current;
}

/// [url] as an error message shows it: the user-info password and
/// sensitive query values masked (`redactUrl`). The exception keeps the
/// URL itself for code (`ResponseTooLargeException.url`, the request).
String _shown(Object url) => redactUrl('$url');

/// [duration] for a message: milliseconds below a second (`500ms`, not
/// `0s`), seconds otherwise.
String _duration(Duration duration) => duration < const Duration(seconds: 1)
    ? '${duration.inMilliseconds}ms'
    : '${duration.inSeconds}s';

/// [url] parsed, with malformed values reported through [redactUrl].
Uri _parseUrl(String url) {
  try {
    return Uri.parse(url);
  } on FormatException {
    throw FormatException('Malformed request URL: "${redactUrl(url)}".');
  }
}

/// Uncompresses a gzip body. Unlike `gzip.decoder`, and curl, which take what
/// has come for all of it, this fails when the body ends in the middle, as
/// that of a server that died with an orderly end of its connection.
final class _Unzipped implements EventSink<List<int>> {
  _Unzipped(this._out);

  final EventSink<List<int>> _out;
  final io.RawZLibFilter _filter = io.RawZLibFilter.inflateFilter(gzip: true);

  /// The length of the body so far, and of what it became.
  int _length = 0;
  int _given = 0;

  /// The flags of its first header, and its last four bytes as a number: at
  /// the end of a part, the length of what that part became.
  int _flags = 0;
  int _last = 0;

  /// One byte, compressed. zlib does not say whether it is at an end; behind a
  /// whole body it reads this as one more part, and only then gives that byte.
  static final Uint8List _mark = Uint8List.fromList(io.gzip.encode([_marked]));

  /// The same where the body may end in an extra field of a header. zlib reads
  /// the mark as what is left of that, and a field that misses just the length
  /// of the header above would leave the byte. The header here has the longest
  /// field there can be, and so is longer. That takes zlib a few microseconds
  /// more.
  static final Uint8List _longMark = Uint8List.fromList([
    ...[0x1f, 0x8b, 8, 4], // gzip, deflate, an extra field
    ...[0xff, 0xff, 0xff, 0xff, 0xff, 0xff], // Read by nobody.
    ...[0xff, 0xff], ...Uint8List(0xffff),
    ..._mark.skip(10),
  ]);
  static const int _marked = 0x78;

  @override
  void add(List<int> event) {
    if (event.isEmpty) return;
    if (_length <= 3 && _length + event.length > 3) {
      _flags = event[3 - _length];
    }
    _length += event.length;
    for (final byte in event.skip(math.max(0, event.length - 4))) {
      _last = _last >> 8 | byte << 24;
    }
    _filter.process(event, 0, event.length);
    List<int>? bytes;
    while ((bytes = _filter.processed()) != null) {
      _given += bytes!.length;
      _out.add(bytes);
    }
  }

  @override
  void addError(Object error, [StackTrace? stackTrace]) =>
      _out.addError(error, stackTrace);

  @override
  void close() {
    // Without a body, as the answer to a HEAD.
    if (_length > 0 && !_isWhole()) {
      _out.addError(
        const io.HttpException('The compressed body was cut short'),
        StackTrace.current,
      );
    }
    _out.close();
  }

  bool _isWhole() {
    var isMarked = false;
    // One part that is whole, as nearly every body: no header but the first.
    final isOne = _flags & 4 == 0 && _last == _given & 0xffffffff;
    final mark = isOne ? _mark : _longMark;
    try {
      _filter.process(mark, 0, mark.length);
      List<int>? bytes;
      while ((bytes = _filter.processed(end: true)) != null) {
        // Not all of it is read: what was cut in its data can make a lot of
        // the mark.
        if (isMarked || bytes!.length != 1 || bytes.single != _marked) {
          return false;
        }
        isMarked = true;
      }
    } on FormatException {
      return false;
    }
    return isMarked;
  }
}
