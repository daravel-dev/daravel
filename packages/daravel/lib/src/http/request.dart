import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:io';
import 'dart:io' as io show HttpException;
import 'dart:typed_data';

import 'package:meta/meta.dart';

import '../foundation/cancellation.dart';
import '../foundation/slashes.dart';
import '../foundation/container.dart';
import '../foundation/env.dart';
import '../foundation/ids.dart';
import '../foundation/json_keys.dart';
import '../foundation/locale.dart';
import '../logging/logger.dart';
import '../routing/domain_pattern.dart';
import '../routing/route_entry.dart';
import '../support/php_query.dart';
import '../support/request_id.dart';
import '../support/trace_context.dart';
import '../validation/php_compare.dart';
import '../validation/rule_plan.dart';
import '../validation/validated_data.dart';
import '../validation/validator.dart';
import 'accept.dart';
import 'body_chunks.dart';
import 'body_limit_refusal.dart' show BodyLimitArrival;
import 'body_type.dart';
import 'cookies.dart';
import 'csp.dart';
import 'headers.dart';
import 'http_exceptions.dart';
import 'json_body.dart';
import 'json_nesting.dart';
import 'json_reader.dart';
import 'multipart.dart';
import 'request_framing.dart' show RequestFramingSocket;
import 'request_uri.dart';
import 'server_transport.dart';
import 'uploaded_file.dart';

/// Rewrites an input value; used by `TrimStrings` and
/// `ConvertEmptyStringsToNull` style middleware.
///
/// [key] is the value's path in dot notation (`user.password`, `tags.0`),
/// as Laravel's `TransformsRequest::cleanArray` passes it.
typedef InputTransformer = Object? Function(String key, Object? value);

/// Incoming HTTP request (BLUEPRINT_V2 §7.2.2).
///
/// Instances are created by the server engine from `dart:io` requests or by
/// [Request.fake] in tests. The body is read lazily, at most once, and never
/// beyond [maxBodyBytes].
final class Request {
  Request._({
    required String method,
    required this._origin,
    required this._target,
    this._uri,
    required this.headers,
    this._remoteAddress,
    this._source,
    required this._id,
    this.protocolVersion = '1.1',
    this._bodyStream,
    this._bodyBytes,
  }) : _method = method,
       originalMethod = method;

  /// Wraps a `dart:io` request.
  ///
  /// [uri] comes from the request line, the `Host` header and the listener
  /// ([secure]: whether it is TLS; [listenerAuthority]: its address, for a
  /// request without `Host`), never from `X-Forwarded-*` headers, which
  /// any client can send: only `TrustProxiesMiddleware` applies them, for a
  /// trusted peer. `HttpRequest.requestedUri` is not used, because it reads
  /// `X-Forwarded-Proto` and `X-Forwarded-Host` from whoever sent them.
  ///
  /// Throws [BadRequestHttpException] for a request `dart:io` accepted but
  /// that cannot be represented: a `Host` (or absolute-form authority) that
  /// is not `uri-host [":" port]`, which could otherwise change the path or
  /// host the application sees (`/`, `?`, `#`, `@`, a backslash, spaces;
  /// see `parseHostAuthority`), userinfo in an absolute-form target, or a
  /// header value [Headers] refuses (control characters). The path and
  /// query always come from the request line. (Of several `Host` headers `dart:io` keeps the
  /// last; the server engine refuses such a request before, as RFC 9112 §3.2
  /// asks.) The engine answers 400; without this the error would escape the server's
  /// listen callback and take the serving isolate down.
  factory Request.fromHttpRequest(
    HttpRequest httpRequest, {
    required String id,
    bool secure = false,
    String listenerAuthority = 'localhost',
  }) {
    final target = httpRequest.uri;
    final hosts = httpRequest.headers[HttpHeaders.hostHeader];
    final Uri? origin;
    Uri? uri;
    final Headers headers;
    try {
      origin = plainOrigin(
        target,
        hosts,
        secure: secure,
        listenerAuthority: listenerAuthority,
      );
      if (origin == null) {
        uri = requestUriInFull(
          target,
          hosts,
          secure: secure,
          listenerAuthority: listenerAuthority,
        );
      }
      headers = Headers.fromHttpHeaders(httpRequest.headers);
    } on FormatException {
      throw const BadRequestHttpException('Malformed request URI or Host.');
    } on ArgumentError {
      throw const BadRequestHttpException('Malformed request headers.');
    }
    return Request._(
      method: _methodOf(httpRequest.method),
      origin: origin ?? uri!,
      target: uri ?? target,
      uri: uri,
      headers: headers,
      source: httpRequest,
      id: id,
      protocolVersion: httpRequest.protocolVersion,
      bodyStream: httpRequest,
    );
  }

  /// A request a `ServerTransport` read ([exchange]), checked as
  /// [Request.fromHttpRequest] checks one from `dart:io`: the URI from the
  /// target, `Host` and [listenerAuthority], a malformed one a
  /// [BadRequestHttpException]. Its body is the one the transport read
  /// already, or the stream it reads it from.
  @internal
  factory Request.fromTransport(
    ServerTransportExchange exchange, {
    required String id,
    String listenerAuthority = 'localhost',
  }) {
    final target = exchange.target;
    final headers = exchange.headers;
    final hosts = headers.valuesOf('host');
    final Uri? origin;
    Uri? uri;
    try {
      origin = plainOrigin(
        target,
        hosts,
        secure: false,
        listenerAuthority: listenerAuthority,
      );
      if (origin == null) {
        uri = requestUriInFull(
          target,
          hosts,
          secure: false,
          listenerAuthority: listenerAuthority,
        );
      }
    } on FormatException {
      throw const BadRequestHttpException('Malformed request URI or Host.');
    }
    final body = exchange.body;
    return Request._(
      method: _methodOf(exchange.method),
      origin: origin ?? uri!,
      target: uri ?? target,
      uri: uri,
      headers: headers,
      source: exchange,
      id: id,
      protocolVersion: exchange.protocolVersion,
      bodyStream: body == null ? exchange.bodyStream : null,
      bodyBytes: body,
    );
  }

  /// Builds a synthetic request without opening a socket.
  ///
  /// [json] is encoded as the body with `content-type: application/json`,
  /// [form] as `application/x-www-form-urlencoded`, [body] as raw text.
  factory Request.fake({
    String method = 'GET',
    String path = '/',
    Object? json,
    Map<String, String>? form,
    Map<String, Object>? files,
    String? body,
    Map<String, String>? headers,
    Map<String, String>? query,
    String ip = '127.0.0.1',
    String? id,
  }) {
    var uri = Uri.parse(
      path.startsWith('/') ? 'http://localhost$path' : 'http://localhost/$path',
    );
    final requestHeaders = Headers(headers);
    // The socket path takes the host from this header too.
    final hostHeader = requestHeaders.first('host');
    if (hostHeader != null) {
      // `[::1]:8080`: the colons of an IPv6 address are not a port.
      final bracket = hostHeader.lastIndexOf(']');
      final colon = hostHeader.indexOf(':', bracket + 1);
      uri = colon == -1
          ? uri.replace(host: hostHeader)
          : uri.replace(
              host: hostHeader.substring(0, colon),
              port: int.tryParse(hostHeader.substring(colon + 1)),
            );
    }
    if (query != null && query.isNotEmpty) {
      uri = uri.replace(
        queryParameters: <String, String>{...uri.queryParameters, ...query},
      );
    }
    List<int>? bytes;
    if (files != null) {
      // Real multipart bytes, parsed like a browser upload.
      const boundary = '----daravel-fake-boundary';
      bytes = _fakeMultipart(boundary, form ?? const {}, files);
      requestHeaders.set(
        'content-type',
        'multipart/form-data; boundary=$boundary',
      );
    } else if (json != null) {
      bytes = utf8.encode(jsonEncode(json));
      requestHeaders.set('content-type', 'application/json');
    } else if (form != null) {
      bytes = utf8.encode(Uri(queryParameters: form).query);
      requestHeaders.set('content-type', 'application/x-www-form-urlencoded');
    } else if (body != null) {
      bytes = utf8.encode(body);
    }
    if (bytes != null && !requestHeaders.has('content-length')) {
      requestHeaders.set('content-length', '${bytes.length}');
    }
    return Request._(
      method: method.toUpperCase(),
      origin: uri,
      target: uri,
      uri: uri,
      headers: requestHeaders,
      remoteAddress: ip,
      id: id ?? 'fake-${DateTime.now().microsecondsSinceEpoch}',
      bodyBytes: bytes ?? const <int>[],
    );
  }

  /// The method of a request line that says [wire]: upper-cased, so `get`
  /// and `Post` are `GET` and `POST`, except that only the exact token
  /// `HEAD` is a `HEAD` request. A `HEAD` response has headers and no body,
  /// and the socket (`dart:io`) leaves the body out for that token alone;
  /// any other spelling of it (`head`, `Head`) is a `GET`: routed and
  /// answered as one, with its body.
  static String _methodOf(String wire) {
    if (wire == 'GET') {
      return 'GET';
    }
    final upper = wire.toUpperCase();
    return upper == 'HEAD' && wire != 'HEAD' ? 'GET' : upper;
  }

  /// Upper-cased HTTP method, after a `_method` override. `HEAD` only for
  /// a request line that says exactly `HEAD`; another spelling of it is
  /// `GET`.
  String get method => _method;
  String _method;

  /// The most characters of a method [methodText] holds.
  static const int methodTextLength = 32;

  /// [method] for a text (a log line, an error message): its first
  /// [methodTextLength] characters, then `…` when it is longer. A method
  /// is whatever token the request line holds, of any length.
  String get methodText => methodTextOf(_method);

  /// [method], any method as it was sent, for a text: as [methodText].
  static String methodTextOf(String method) => method.length > methodTextLength
      ? '${method.substring(0, methodTextLength)}…'
      : method;

  /// The method on the wire (Laravel's `getRealMethod`), upper-cased as
  /// [method] is.
  final String originalMethod;

  /// The HTTP version from the request line; synthetic requests use 1.1.
  final String protocolVersion;

  /// Used by [MethodOverrideMiddleware].
  void overrideMethod(String method) => _method = method.toUpperCase();

  /// Full request URI as received by the server.
  Uri get uri => _uri ??= joinRequestUri(_origin, _target);
  Uri? _uri;

  /// The scheme, host and port of [uri].
  final Uri _origin;

  /// The path and query of [uri].
  final Uri _target;

  /// Request headers.
  final Headers headers;

  /// Address of the TCP peer (a proxy when one is in front of the app);
  /// empty when the connection cannot tell it.
  ///
  /// Read from the connection when first used: `dart:io` asks the socket
  /// for it on each read of `HttpRequest.connectionInfo`, and a request
  /// that never needs it does not pay for it. The engine's connections
  /// keep the peer they were accepted from, so a read after the client has
  /// gone gives the same address.
  String get remoteAddress => _remoteAddress ??= _readRemoteAddress();
  String? _remoteAddress;

  /// The [HttpRequest] or the [ServerTransportExchange] it came as.
  Object? _source;

  /// The connection's peer address, once: the connection is let go.
  String _readRemoteAddress() {
    final source = _source;
    _source = null;
    return switch (source) {
      ServerTransportExchange() => source.remoteAddress,
      HttpRequest() => source.connectionInfo?.remoteAddress.address ?? '',
      _ => '',
    };
  }

  /// Unique request id, generated by the server (`RequestId.generate`).
  /// A client's `X-Request-Id` header does not set it; only a trusted
  /// proxy's, with `REQUEST_ID_TRUST_HEADER` ([applyForwardedId]).
  /// `RequestIdMiddleware` echoes it as `x-request-id`, and the kernel puts
  /// it in the log context as `request_id`.
  String get id => _id;
  String _id;

  // What only some requests need is in objects of its own, made with the first
  // of it: the VM makes an object of up to 240 bytes, 29 fields, in place, and
  // asks its runtime for a larger one. That costs more than all of the others.

  _Rare? _rareOrNull;
  _Rare get _rare => _rareOrNull ??= _Rare();

  /// Null unless a trusted proxy forwarded the request.
  _Forwarded? _forwarded;

  _QueryRead? _queryRead;

  _BodyState? _bodyOrNull;
  _BodyState get _ofBody => _bodyOrNull ??= _BodyState();

  /// The header a trusted proxy's request id is read from
  /// (`REQUEST_ID_TRUST_HEADER`, [RequestId.trustHeaderFromEnv]); `null`,
  /// the default, reads none. The kernel sets the application's on every
  /// request, served or from the test client.
  String? get requestIdTrustHeader => _rareOrNull?.requestIdTrustHeader;
  set requestIdTrustHeader(String? name) {
    if (name != null || _rareOrNull != null) {
      _rare.requestIdTrustHeader = name;
    }
  }

  /// Takes the request id a trusted proxy sent in [requestIdTrustHeader]
  /// as [id], and returns whether it did. Called by
  /// `TrustProxiesMiddleware` for a trusted peer, as [applyForwarded]:
  /// it does not check the peer itself, so a caller must have decided
  /// that the peer is trusted first, or any client chooses the id.
  ///
  /// The header must come once, with a value [RequestId.isValid] accepts
  /// (8 to 128 of `A-Za-z0-9._-`): otherwise, a comma-separated list
  /// included, the server's id stays and nothing is logged. The
  /// `request_id` of the current scope's log context follows the new id
  /// while it still holds the old one; a `request_id` the application
  /// put there itself is kept.
  bool applyForwardedId() {
    final name = requestIdTrustHeader;
    if (name == null) {
      return false;
    }
    final values = headers.all(name);
    if (values.length != 1 || !RequestId.isValid(values.single)) {
      return false;
    }
    final previous = _id;
    _id = values.single;
    try {
      final context = Container.current.currentScope?.record<LogContext>();
      if (context != null && context.values['request_id'] == previous) {
        context.values['request_id'] = _id;
      }
    } on StateError {
      // No container (a bare kernel in unit tests).
    }
    return true;
  }

  /// The W3C trace context (`traceparent`, `tracestate`) the request
  /// arrived with, from any caller; `null` without a valid `traceparent`
  /// (see [TraceContext.fromHeaders]). Read once: its [TraceContext.spanId]
  /// is this request's own.
  late final TraceContext? traceContext = TraceContext.fromHeaders(headers);

  /// Arbitrary per-request data shared between middleware and handlers.
  late final Map<String, Object?> attributes = <String, Object?>{};

  /// This request's Content-Security-Policy nonce: 16 bytes from a CSPRNG,
  /// base64, made on first read and the same for the rest of the request.
  /// Put it on inline scripts and styles (`<script nonce="...">`); a
  /// `SecurityHeadersMiddleware` policy that lists `Csp.nonce` sends it as
  /// `'nonce-...'`, so those run without `'unsafe-inline'`. Each request has
  /// its own, so a nonce seen in one page is no use to an injected script in
  /// another.
  String get cspNonce => _rare.cspNonce ??= Csp.generateNonce();

  /// Whether [cspNonce] has been made for this request.
  bool get hasCspNonce => _rareOrNull?.cspNonce != null;

  /// The limits a multipart body is read with ([body], [file], [all]):
  /// the defaults, until the kernel sets the application's
  /// (`HTTP_MULTIPART_*`, [MultipartLimits.fromEnv]) on every request,
  /// served or from the test client.
  MultipartLimits multipartLimits = const MultipartLimits();

  /// The most nonempty pairs the query, and a URL-encoded form body, may
  /// each hold (PHP's `max_input_vars`); more is a `400`. The kernel sets
  /// the application's (`HTTP_MAX_INPUT_VARS`, [maxInputVarsFromEnv]) on
  /// each request. `null` turns it off.
  int? maxInputVars = defaultMaxInputVars;

  /// Default maximum for each input source: PHP's `max_input_vars`.
  static const int defaultMaxInputVars = 1000;

  /// [maxInputVars] from `HTTP_MAX_INPUT_VARS`: unset means
  /// [defaultMaxInputVars], `0` no limit; a negative value is an error at
  /// boot (as `HTTP_JSON_MAX_DEPTH` and the body limits are).
  static int? maxInputVarsFromEnv(Env env) {
    final value = env.integer('HTTP_MAX_INPUT_VARS', defaultMaxInputVars);
    if (value < 0) {
      throw ArgumentError.value(
        value,
        'HTTP_MAX_INPUT_VARS',
        'must be a positive number of variables, or 0 for no limit',
      );
    }
    return value == 0 ? null : value;
  }

  /// Maximum body size accepted by [bytes]; `null` means unlimited. A
  /// request starts with `HTTP_MAX_BODY`; the kernel lowers it for JSON and
  /// form bodies, `BodyLimitsMiddleware` replaces that with its own limit
  /// (never above `HTTP_MAX_BODY`), and a route's `bodyLimit` replaces
  /// them all and may be larger.
  int? maxBodyBytes = defaultMaxBodyBytes;

  /// The body limit the request arrived with, kept by
  /// `body_limit_refusal.dart`. A field, not an `Expando`, whose every entry
  /// is an object more for the garbage collector on every request.
  @internal
  BodyLimitArrival? bodyLimitArrival;

  /// Whether `BodyLimitsMiddleware` left the refusal of the body to the
  /// kernel, which knows the route's own limit (`deferBodyRefusal`).
  @internal
  bool get bodyRefusalAwaitsRoute => _bodyOrNull?.refusalAwaitsRoute ?? false;
  @internal
  set bodyRefusalAwaitsRoute(bool awaits) {
    if (awaits || _bodyOrNull != null) {
      _ofBody.refusalAwaitsRoute = awaits;
    }
  }

  /// The body limit every request starts with, served or synthetic
  /// (`Request.fake`, the test client), so both paths behave the same:
  /// 50 MiB, the widest limit `BodyLimitsMiddleware` applies. The engine
  /// replaces it with `ServeOptions.maxBodyBytes` (`HTTP_MAX_BODY`). The
  /// middleware's limits never exceed the limit a request arrived with; a
  /// route's `RouteEntry.bodyLimit` replaces it and may be larger.
  static const int defaultMaxBodyBytes = 50 << 20;

  /// The request being handled, from anywhere in its zone (Laravel's
  /// `request()`): a helper, an observer, a listener run synchronously.
  /// `null` outside a request (a job, a command, a test without one).
  /// Prefer the handler's `request` parameter where there is one.
  static Request? get current {
    try {
      return Container.current.currentScope?.get<Request>();
    } on StateError {
      return null; // No application at all.
    }
  }

  /// The deepest nesting [body] accepts with a `400` (Bad Request), set by
  /// `BodyLimitsMiddleware` (`jsonDepth`, 64); `null` (the default) means
  /// this check is off and only [jsonMaxDepth] applies.
  int? maxJsonDepth;

  /// The JSON depth of the body, with the meaning of PHP's `json_decode`
  /// `$depth` (Laravel's `Request::json()` uses its default, 512): a body
  /// whose arrays and objects nest [jsonMaxDepth] deep **or deeper** is
  /// read as no input at all, as Laravel reads it, not refused. With 512,
  /// `{"a":[[…1…]]}` holding 510 arrays (511 levels) is read, and one more
  /// array (512 levels) gives empty input, so `required` fails with a 422.
  /// This is PHP's count, checked against Laravel 13.40; it is not off by
  /// one.
  ///
  /// The nesting is counted on the bytes: while a plain body is read, which
  /// stops before the first level too many, and for any other in one pass
  /// without recursion before it is decoded. A body past it never reaches
  /// code that walks the input by calling itself for every level. Measured on Dart 3.13
  /// with the limit off, when the rules that walk or compare whole values
  /// still did: the stack overflowed (a 500) from a few thousand nested
  /// levels, between about 2 000 and 20 000 in our runs, depending on the
  /// rule, on the shape of the value, on what the process ran before and
  /// on whether it is compiled. Under `dart run`: `distinct` over `a.*` at
  /// 2 345, a response echoing the input at 3 433, `same` on two maps at
  /// 4 000 and on two lists at 8 000 in one run and not before 12 000 in
  /// others, `jsonEncode` of a list at 4 000. `distinct`, `in_array`,
  /// `same`, `confirmed` and `different` now keep to the pattern's depth
  /// or their own stack. That is said of those five rules only: other
  /// code that reads a whole value may still call itself for every level.
  /// So `dartisan doctor` warns in production above 1 024. The pass of its
  /// own costs about 1 ms per MiB (AOT), a tenth of decoding a typical body;
  /// a body shorter than the limit, which cannot nest that deep, and a
  /// request with no limit go without it.
  ///
  /// The default, [defaultJsonMaxDepth], applies to every request, served
  /// or synthetic; the kernel sets the application's (`HTTP_JSON_MAX_DEPTH`,
  /// [jsonMaxDepthFromEnv]) on each one. `null` turns it off. Form and
  /// multipart bodies are not affected.
  int? jsonMaxDepth = defaultJsonMaxDepth;

  /// PHP's `json_decode` default depth, which Laravel reads request bodies
  /// with: 512 (511 nested levels are read, 512 are not).
  static const int defaultJsonMaxDepth = 512;

  /// [jsonMaxDepth] from `HTTP_JSON_MAX_DEPTH`: unset means
  /// [defaultJsonMaxDepth], `0` no limit; a negative value is an error at
  /// boot.
  static int? jsonMaxDepthFromEnv(Env env) {
    final value = env.integer('HTTP_JSON_MAX_DEPTH', defaultJsonMaxDepth);
    if (value < 0) {
      throw ArgumentError.value(
        value,
        'HTTP_JSON_MAX_DEPTH',
        'must be a positive depth, or 0 for no limit',
      );
    }
    return value == 0 ? null : value;
  }

  Stream<List<int>>? _bodyStream;
  List<int>? _bodyBytes;

  RouteEntry? _route;
  Map<String, String> _routeParams = const <String, String>{};

  static const int _ofAnyLength = 0x7fffffffffffffff;

  /// Path component of the URI.
  String get path => _path ??= _target.path;
  String? _path;

  /// Single-valued query parameters: of a name given more than once, the
  /// last value. Decoded as [queryInput] decodes them: bytes that are not
  /// UTF-8 read as U+FFFD. (A `%` that starts no escape arrives escaped in
  /// [uri] and is kept as it was sent.)
  Map<String, String> get query {
    return _countedQuery().single ??= Map<String, String>.unmodifiable({
      for (final MapEntry(:key, :value) in queryMulti.entries)
        // A pair without a name (`=v`) is in [queryMulti] only, as in `Uri`.
        if (key.isNotEmpty) key: value.last,
    });
  }

  /// Multi-valued query parameters, decoded as [query] decodes them.
  Map<String, List<String>> get queryMulti {
    return _countedQuery().all ??= _queryPairs(_target.query);
  }

  /// Query parameters as Laravel reads them (PHP's `parse_str`):
  /// `ids[]=1&ids[]=2` is a list, `filter[status]=x` a map, and a repeated
  /// plain key keeps its last value.
  Map<String, Object?> get queryInput {
    return _countedQuery().input ??= parseQueryString(_target.query);
  }

  /// The query, counted against [maxInputVars] once per request (it does not
  /// change): over it, the same error on every read.
  _QueryRead _countedQuery() {
    var read = _queryRead;
    if (read == null) {
      read = _queryRead = _QueryRead();
      final limit = maxInputVars;
      if (limit != null) {
        read.error = _overInputVars(
          _countInputVars(_target.query.codeUnits, limit),
          limit,
        );
      }
    }
    if (read.error case final error?) {
      throw error;
    }
    return read;
  }

  /// Client address. Equals [remoteAddress] unless a trusted proxy supplied
  /// `X-Forwarded-For` (see `TrustProxiesMiddleware`).
  String get ip => _forwarded?.ip ?? remoteAddress;

  /// Full forwarding chain, client first; `[remoteAddress]` without proxies.
  List<String> get ips {
    final forwarded = _forwarded;
    if (forwarded?.readIps case final read?) {
      forwarded!
        ..readIps = null
        ..ips = List.unmodifiable(read());
    }
    return forwarded == null || forwarded.ips.isEmpty
        ? <String>[remoteAddress]
        : forwarded.ips;
  }

  /// Scheme as seen by the client (`X-Forwarded-Proto` when trusted).
  String get scheme => _forwarded?.scheme ?? _origin.scheme;

  /// Whether the client connection used HTTPS.
  bool get isSecure => scheme == 'https';

  /// The request cookies (Laravel's `$request->cookies->all()`), parsed
  /// like PHP's `$_COOKIE`: URL-decoded, first occurrence wins. Values are
  /// as sent; Laravel's `EncryptCookies` is not applied.
  Map<String, String> get cookies =>
      _cookies ??= Map.unmodifiable(parseRequestCookies(headers));
  Map<String, String>? _cookies;

  /// Replaces the parsed cookies: what a middleware that decrypts them
  /// (`EncryptCookies`) calls, as Laravel's `$request->cookies->set()`.
  void replaceCookies(Map<String, String> cookies) {
    _cookies = Map.unmodifiable(Map<String, String>.of(cookies));
  }

  /// The cookie [name], or [fallback] (Laravel's `$request->cookie()`).
  String? cookie(String name, [String? fallback]) => cookies[name] ?? fallback;

  /// Whether the request carries the cookie [name].
  bool hasCookie(String name) => cookies.containsKey(name);

  /// Host as seen by the client, without a port (`X-Forwarded-Host` when
  /// trusted; Laravel's `getHost()`). An IPv6 address comes without its
  /// brackets.
  String get host => _forwarded?.host ?? _origin.host;

  /// Port as seen by the client (Laravel's `getPort()`): from a trusted
  /// proxy's `X-Forwarded-Port`, else the port of its `X-Forwarded-Host`,
  /// else the port of the request's `Host`, else the default of [scheme]
  /// (443 for `https`, 80 otherwise).
  int get port {
    if (_forwarded?.port case final int forwarded) {
      return forwarded;
    }
    // A forwarded host without a port says nothing about the Host's.
    if (_forwarded?.host == null && _origin.hasPort) {
      return _origin.port;
    }
    return scheme == 'https' ? 443 : 80;
  }

  /// The host a signed URL of this route covers: the route's own, and
  /// none for a route that answers on any host.
  String? get signedHost =>
      route?.domainPattern == null ? null : DomainPattern.normalize(host);

  /// Scheme, host (with a non-default port) and path, without the query
  /// string or trailing slash (Laravel `$request->url()`), e.g.
  /// `http://localhost/api/users`.
  String get url => trimTrailingSlashes('$schemeAndHttpHost${_target.path}');

  /// Scheme and host, with a non-default port, as the client sees them
  /// (Laravel's `$request->schemeAndHttpHost()`): `https://example.com`,
  /// `http://[::1]:8080`. Behind a trusted proxy, the forwarded ones.
  String get schemeAndHttpHost {
    final defaultPort = scheme == 'https' ? 443 : 80;
    final name = host.contains(':') ? '[$host]' : host;
    return port == defaultPort ? '$scheme://$name' : '$scheme://$name:$port';
  }

  /// Whether [url] is an absolute URL of this request's own origin: the
  /// scheme, host and port of [schemeAndHttpHost], so behind a trusted
  /// proxy the forwarded ones, and an `http` URL is not one of an `https`
  /// site. A URL with user info (`http://evil.com@localhost/`), a
  /// backslash, a space or a control character never is: parsers disagree
  /// on what `http://localhost\@evil.com/` names.
  bool isSameOrigin(String url) {
    if (url.contains(r'\') ||
        url.codeUnits.any((unit) => unit <= 0x20 || unit == 0x7f)) {
      return false;
    }
    final candidate = Uri.tryParse(url);
    if (candidate == null ||
        !candidate.hasAuthority ||
        candidate.userInfo.isNotEmpty) {
      return false;
    }
    final candidateScheme = candidate.scheme.toLowerCase();
    final candidatePort = candidate.hasPort
        ? candidate.port
        : candidateScheme == 'https'
        ? 443
        : 80;
    return candidateScheme == scheme.toLowerCase() &&
        candidate.host.toLowerCase() == host.toLowerCase() &&
        candidatePort == port;
  }

  /// [url] with the query string in the order the client sent it
  /// (Laravel's `$request->fullUrl()`), e.g.
  /// `https://shop.test/posts?page=2`; at the root,
  /// `https://shop.test/?page=2`. Without a query, [url]. Laravel sorts
  /// the query by key and encodes it again; here the order is kept, with
  /// the escapes of characters that need none decoded, as [Uri] reads the
  /// request (`%7e` is `~`).
  String get fullUrl {
    final query = _target.query;
    return query.isEmpty ? url : '$url$_question$query';
  }

  /// [url] with the query merged with [query] (Laravel's
  /// `fullUrlWithQuery()`): a key given replaces the one sent, a `null`
  /// value leaves the key out, and the query is encoded as PHP's
  /// `http_build_query` does (`tags%5B0%5D=a`).
  String fullUrlWithQuery(Map<String, Object?> query) =>
      _withQuery({...queryInput, ...query});

  /// [url] with the query without [keys] (Laravel's
  /// `fullUrlWithoutQuery()`): a key, or a list of them; dots reach into
  /// the query (`filter.status`), as `Arr::forget`.
  String fullUrlWithoutQuery(Object keys) {
    final names = switch (keys) {
      final String key => [key],
      final List<String> list => list,
      _ => throw ArgumentError.value(keys, 'keys', 'A String or List<String>'),
    };
    final query = _copyQuery(queryInput) as Map<String, Object?>;
    for (final name in names) {
      // As Arr::forget: a top-level key that is the name, dots and all,
      // before the dots are a path.
      if (query.containsKey(name)) {
        query.remove(name);
      } else {
        _without(query, name.split('.'));
      }
    }
    return _withQuery(query);
  }

  /// `/?` at the root (where [url] has no path), as Laravel.
  String get _question =>
      _target.path == '/' || _target.path.isEmpty ? '/?' : '?';

  String _withQuery(Map<String, Object?> query) {
    final encoded = encodePhpQuery(query);
    return encoded.isEmpty ? url : '$url$_question$encoded';
  }

  /// A copy of [value] whose maps and lists can be changed.
  static Object? _copyQuery(Object? value) => switch (value) {
    final Map<String, Object?> map => <String, Object?>{
      for (final MapEntry(:key, :value) in map.entries) key: _copyQuery(value),
    },
    final List<Object?> list => <Object?>[
      for (final item in list) _copyQuery(item),
    ],
    _ => value,
  };

  static final RegExp _index = RegExp(r'^(0|[1-9][0-9]*)$');

  /// [node] without what [path] names, as `Arr::forget`: a key of a map,
  /// or an index of a list. A list that loses an element becomes a map of
  /// the indices left, so the others keep theirs, as PHP's arrays do
  /// (`users[1]` stays `users[1]`).
  static Object? _without(Object? node, List<String> path) {
    final step = path.first;
    switch (node) {
      case final Map<String, Object?> map when map.containsKey(step):
        if (path.length == 1) {
          map.remove(step);
        } else {
          map[step] = _without(map[step], path.sublist(1));
        }
      case final List<Object?> list when _index.hasMatch(step):
        final index = int.tryParse(step);
        if (index == null || index >= list.length) {
          return node;
        }
        if (path.length == 1) {
          return <String, Object?>{
            for (var i = 0; i < list.length; i++)
              if (i != index) '$i': list[i],
          };
        }
        list[index] = _without(list[index], path.sublist(1));
    }
    return node;
  }

  /// Whether a trusted proxy's forwarding headers were applied to this
  /// request (`TrustProxiesMiddleware`; Laravel's `isFromTrustedProxy()`).
  /// Without it [scheme], [host] and [url] come from the request line,
  /// the `Host` header and the listener only.
  bool get isFromTrustedProxy => _forwarded?.isTrusted ?? false;

  /// Records forwarding information. Called by `TrustProxiesMiddleware`.
  /// [host] is a host without a port; [port] the forwarded port (from
  /// `X-Forwarded-Port`, else the port `X-Forwarded-Host` carried).
  void applyForwarded({
    String? ip,
    List<String>? ips,
    String? scheme,
    String? host,
    int? port,
  }) {
    final forwarded = _forwarded ??= _Forwarded();
    forwarded.isTrusted = true;
    if (port != null) {
      forwarded.port = port;
    }
    if (ip != null) {
      forwarded.ip = ip;
    }
    if (ips != null) {
      forwarded
        ..readIps = null
        ..ips = List.unmodifiable(ips);
    }
    if (scheme != null) {
      forwarded.scheme = scheme;
    }
    if (host != null) {
      forwarded.host = host;
    }
  }

  /// The `ips` of [applyForwarded], [read] when [ips] is first asked for: a
  /// client may have written thousands, and most applications never ask.
  @internal
  void applyForwardedIps(List<String> Function() read) =>
      (_forwarded ??= _Forwarded()).readIps = read;

  /// The matched route (set by the kernel).
  RouteEntry? get route => _route;

  /// Raw route parameters (set by the kernel).
  Map<String, String> get routeParams => _routeParams;

  /// Binds the matched route and its parameters. Called by the HTTP kernel.
  void bindRoute(RouteEntry route, Map<String, String> params) {
    _route = route;
    _routeParams = params.isEmpty
        ? const <String, String>{}
        : Map.unmodifiable(params);
  }

  /// Cancelled when the request runs past its timeout and
  /// `HTTP_CANCEL_ON_TIMEOUT` is `enforce`; with `observe` it never is. The
  /// handler and the route's middleware run with it as
  /// [CancellationToken.current], so queries and transactions follow it by
  /// themselves: a long loop of the handler's own checks
  /// `request.cancellation.throwIfCancelled()`.
  CancellationToken get cancellation =>
      _rare.cancellation ??= CancellationToken();

  /// [bindRoute] for the kernel, whose [params] is a map of its own, fresh
  /// for this request and changed by nothing after: held behind an
  /// unmodifiable view instead of copied.
  @internal
  void bindMatchedRoute(RouteEntry route, Map<String, String> params) {
    _route = route;
    _routeParams = params.isEmpty
        ? const <String, String>{}
        : UnmodifiableMapView(params);
  }

  /// [handlerBegan] in its lowest bit and [answeredStatus], 0 for none, in the
  /// others: one field for both, of the few there are (see [_rareOrNull]).
  int _progress = 0;

  /// Whether the route's handler was called, which may have written something
  /// by now. Not yet while the middleware or the declared validation runs.
  @internal
  bool get handlerBegan => _progress.isOdd;
  @internal
  set handlerBegan(bool began) =>
      _progress = began ? _progress | 1 : _progress & ~1;

  /// Set once `RouteEntry.idempotent()` refused this request for now, before
  /// its handler. A transaction around the route can be lost by then (a
  /// deadlock), and fails for itself while the refusal is on its way: this
  /// tells its errors, which are answered as the refusal, a `503`. Any other
  /// error is one of its own.
  @internal
  bool Function(Object error)? get lostWithRefusal =>
      _rareOrNull?.lostWithRefusal;
  @internal
  set lostWithRefusal(bool Function(Object error)? tells) =>
      _rare.lostWithRefusal = tells;

  /// First value of header [name].
  String? header(String name) => headers.first(name);

  /// Declared `content-length`, if present and valid.
  int? get contentLength {
    final raw = headers.first('content-length');
    return raw == null ? null : int.tryParse(raw);
  }

  /// Whether the body is JSON.
  bool get isJson => BodyType.of(headers.contentType).isJson;

  /// The types of `Accept`, the preferred one first.
  List<String> get _acceptable => acceptableTypes(headers.all('accept'));

  static bool _isJsonType(String? type) {
    final lower = type?.toLowerCase() ?? '';
    return lower.contains('/json') || lower.contains('+json');
  }

  /// Whether JSON is what the client prefers: the type `Accept` gives the
  /// highest `q`, the first of several with the same.
  bool get wantsJson => _isJsonType(_acceptable.firstOrNull);

  /// Whether the client expects a JSON response: it [wantsJson], or it is a
  /// script (`X-Requested-With: XMLHttpRequest`, without `X-PJAX`) that
  /// takes any type.
  bool get expectsJson {
    final first = _acceptable.firstOrNull;
    if (_isJsonType(first)) {
      return true;
    }
    // Laravel's `ajax() && ! pjax() && acceptsAnyContentType()`: an Inertia
    // visit is an XHR that asks for HTML.
    return headers.first('x-requested-with') == 'XMLHttpRequest' &&
        (first == null || first == '*/*' || first == '*') &&
        const {null, '', '0'}.contains(headers.first('x-pjax'));
  }

  /// Whether `Accept` names HTML, in any place. Unlike Laravel's, false for
  /// a client that takes any type (`*/*`, or no `Accept`) and names none.
  bool get acceptsHtml =>
      _acceptable.any((type) => type.toLowerCase() == 'text/html');

  /// Token from an `Authorization: Bearer <token>` header, the scheme in any
  /// case.
  String? bearerToken() {
    final value = headers.first('authorization');
    if (value == null) {
      return null;
    }
    const prefix = 'bearer ';
    if (value.length < prefix.length ||
        value.substring(0, prefix.length).toLowerCase() != prefix) {
      return null;
    }
    final token = value.substring(prefix.length).trim();
    return token.isEmpty ? null : token;
  }

  /// Reads the raw body (once; cached). Throws
  /// [PayloadTooLargeHttpException] when [maxBodyBytes] is exceeded, checking
  /// `content-length` first and the actual stream second, and a [StateError]
  /// when it is first asked for after the answer ([detachBody]).
  Future<List<int>> bytes() async => _bytes();

  /// [bytes], at once when the body is here already.
  FutureOr<List<int>> _bytes() {
    if (_bodyOrNull case final body? when body.hasBegun) {
      return _bytesOnceRead(body);
    }
    final cached = _bodyBytes;
    if (cached != null) {
      _enforceLimit(cached.length);
      _ofBody.cacheHandedOut = true;
      return cached;
    }
    _refuseGone();
    final declared = contentLength;
    if (declared != null) {
      _enforceLimit(declared);
    }
    final stream = _bodyStream;
    _bodyStream = null;
    if (stream == null) {
      return _bodyBytes = const <int>[];
    }
    final body = _ofBody..isReading = true;
    try {
      return _readAll(stream);
    } on Object catch (error, stackTrace) {
      // Somebody listens to it already.
      body
        ..unreadable = (error, stackTrace)
        ..end();
      rethrow;
    }
  }

  /// What the read of [body] that is under way gives, or gave: whoever asks
  /// meanwhile or afterwards gets that, and not an empty body. Not the future
  /// of the one that began it: it may be of another zone, which an error does
  /// not leave.
  Future<List<int>> _bytesOnceRead(_BodyState body) async {
    if (body.isReading) {
      await body.whenRead;
    }
    if (body.unreadable case (final error, final stackTrace)?) {
      Error.throwWithStackTrace(error, stackTrace);
    }
    return _bytes();
  }

  /// All of [source] as [_bodyBytes], limited as [_guarded] limits it, with
  /// one subscription and no stream in between.
  Future<List<int>> _readAll(Stream<List<int>> source) {
    final read = Completer<List<int>>();
    final body = BodyChunks();
    late final StreamSubscription<List<int>> subscription;
    void refuse(Object error) {
      _ofBody.abortRead = null;
      // It hears nothing of [subscription] from here on.
      _refuseRest(subscription);
      _ofBody
        ..unreadable = (error, StackTrace.empty)
        ..end();
      read.completeError(error);
    }

    subscription = source.listen(
      (chunk) {
        body.add(chunk);
        _ofBody.streamedBytes += chunk.length;
        final limit = maxBodyBytes;
        if (limit != null && body.length > limit) {
          refuse(const PayloadTooLargeHttpException());
        }
      },
      // The connection, not the application ([_bodyReadError]).
      onError: (Object error, StackTrace stackTrace) {
        _ofBody.abortRead = null;
        // Nobody waits for the source to clean up: that may wait for the
        // answer, and the answer for this.
        subscription.cancel().ignore();
        final failure = _bodyReadError(error);
        _ofBody
          ..unreadable = (failure, stackTrace)
          ..end();
        read.completeError(failure, stackTrace);
      },
      onDone: () {
        _ofBody.abortRead = null;
        if (body.isEmpty) {
          _ofBody.isStreamedAway = false; // There was none.
        }
        read.complete(_bodyBytes = body.take());
        _ofBody.end();
      },
    );
    _ofBody.abortRead = refuse;
    return read.future;
  }

  /// [source] limited to [maxBodyBytes] as it arrives. Going over it is a
  /// [PayloadTooLargeHttpException], and the rest of the body is left to
  /// the server ([bodyRefusedWhileReading]) instead of cancelled: on a
  /// socket, cancelling it closed the connection before the `413` was
  /// written, so the client got no response at all.
  ///
  /// Small chunks that are here at the same time are handed on as one: the
  /// client chooses their size ([BodyChunks]), and what is done with each,
  /// down to a write to the disk, costs the same for a byte as for 64 KiB.
  Stream<List<int>> _guarded(Stream<List<int>> source) {
    StreamSubscription<List<int>>? subscription;
    var refused = false;
    var ended = false;
    var total = 0;
    final controller = StreamController<List<int>>(sync: true);
    final held = BodyChunks();
    void handOn() {
      if (held.isNotEmpty) {
        controller.add(held.take());
      }
    }

    // `dart:io` gives all chunks of one read of the socket in one call, but
    // those that a pause kept back one by one, each in a microtask that queues
    // the next. So no more are here once the microtasks queued meanwhile
    // brought none. Nothing else happens before that, not even a timer.
    var queued = false;
    var quiet = false;
    void handOnSoon() {
      if (quiet) {
        queued = false;
        handOn();
        return;
      }
      quiet = true;
      scheduleMicrotask(handOnSoon);
    }

    void refuse(Object error) {
      if (refused) {
        return;
      }
      refused = true;
      _ofBody
        ..abortRead = null
        ..unreadable = (error, StackTrace.empty)
        ..forgetEmpty();
      _refuseRest(subscription!);
      handOn();
      controller
        ..addError(error)
        ..close();
    }

    controller
      ..onListen = () {
        _ofBody.abortRead = refuse;
        try {
          subscription = source.listen(
            (chunk) {
              total += chunk.length;
              _ofBody.streamedBytes += chunk.length;
              final limit = maxBodyBytes;
              if (limit != null && total > limit) {
                refuse(const PayloadTooLargeHttpException());
                return;
              }
              if (chunk.length >= BodyChunks.small) {
                handOn();
                // Whoever got that may have refused the rest ([abortBodyRead]).
                if (!refused) {
                  controller.add(chunk);
                }
                return;
              }
              held.add(chunk);
              if (held.length >= BodyChunks.most) {
                handOn();
                return;
              }
              quiet = false;
              if (!queued) {
                queued = true;
                scheduleMicrotask(handOnSoon);
              }
            },
            // The connection, not the application ([_bodyReadError]).
            onError: (Object error, StackTrace stackTrace) {
              handOn();
              if (!refused) {
                final failure = _bodyReadError(error);
                _ofBody
                  ..unreadable ??= (failure, stackTrace)
                  ..forgetEmpty();
                controller.addError(failure, stackTrace);
              }
            },
            onDone: () {
              ended = true;
              _ofBody.abortRead = null;
              if (total == 0) {
                // There was none.
                _ofBody
                  ..isStreamedAway = false
                  ..isFormSpent = false;
              }
              handOn();
              unawaited(controller.close());
            },
          );
        } on Object catch (error, stackTrace) {
          // Somebody listens to it already: an error of whoever reads this, not
          // of the zone.
          refused = true;
          _ofBody
            ..abortRead = null
            ..unreadable = (error, stackTrace);
          controller
            ..addError(error, stackTrace)
            ..close();
        }
      }
      ..onPause = (() => subscription?.pause())
      ..onResume = (() => subscription?.resume())
      ..onCancel = () {
        if (refused) {
          return null;
        }
        _ofBody.abortRead = null;
        // Whoever read it has seen enough. To cancel the rest would end a
        // connection of the engine, and the answer with it.
        if (ended ||
            source is! HttpRequest ||
            RequestFramingSocket.of(source) == null) {
          return subscription!.cancel();
        }
        refused = true;
        _refuseRest(subscription!);
        if (subscription!.isPaused) {
          subscription!.resume();
        }
        return null;
      };
    return controller.stream;
  }

  /// Stops the read of the body under way with [error], as going over
  /// [maxBodyBytes] does: what reads it (the body parser) fails, and the
  /// rest is left to the server ([bodyRefusedWhileReading]). Used when the
  /// read takes too long. Nothing happens when no read is under way.
  void abortBodyRead(Object error) => _bodyOrNull?.abortRead?.call(error);

  /// How many bytes of the body have been read so far, by anything.
  int get bodyBytesRead => switch (_bodyOrNull) {
    null => 0,
    _BodyState(cacheHandedOut: true, :final streamedBytes) => math.max(
      _bodyBytes?.length ?? 0,
      streamedBytes, // What a stream gave away is in no cache.
    ),
    final body => body.streamedBytes,
  };

  /// Throws [PayloadTooLargeHttpException] when more of the body than
  /// [maxBodyBytes] was already read: a limit set after something read the
  /// body early (a route's `bodyLimit`, applied after the global
  /// middleware, which may have parsed a form to find `_method`).
  void enforceLimitOnBodyRead() => _enforceLimit(bodyBytesRead);

  /// At most this much of a body refused while reading is thrown away
  /// before the response; then the body is paused (the client waits) until
  /// the server answers and closes the connection.
  static const int refusedBodyDiscardBytes = 256 * 1024;

  /// Takes [subscription] (the body source of a read just refused) away
  /// from the read, which is closed: from now on everything it delivers is
  /// dropped, its data counted (and paused past [refusedBodyDiscardBytes]),
  /// and also an error or its end, which the read can no longer take (a
  /// source cancelled midway reports an error, which went to the closed
  /// read as an uncaught one). Its end does not clear
  /// [_BodyState.refusedRest]: the server still closes the connection, as it
  /// does for any body refused while it was read.
  void _refuseRest(StreamSubscription<List<int>> subscription) {
    var discarded = 0;
    subscription
      ..onData(
        _ofBody.passesRest
            ? (_) {}
            : (chunk) {
                discarded += chunk.length;
                if (discarded >= refusedBodyDiscardBytes &&
                    !subscription.isPaused) {
                  subscription.pause();
                }
              },
      )
      ..onError((Object _) {})
      ..onDone(() {});
    _ofBody.refusedRest = subscription;
  }

  /// Whether the body went over [maxBodyBytes] while it was read (a
  /// chunked body, or one longer than it declared), or whoever read it stopped
  /// before its end, on a connection of the `dart:io` engine: the rest is still
  /// on the connection, so the server answers and then closes it.
  bool get bodyRefusedWhileReading => _bodyOrNull?.refusedRest != null;

  /// The answer is being written. From here on the rest of a body that is
  /// refused, or was, is thrown away however much that is: a client that sends
  /// all before it reads takes nothing of the answer as long as the body is
  /// paused.
  @internal
  void passRefusedBody() {
    final body = _bodyOrNull;
    if (body == null) {
      return; // Nobody has begun to read one.
    }
    body.passesRest = true;
    // Cancelled by [releaseRefusedBody].
    // ignore: cancel_subscriptions
    final rest = body.refusedRest?..onData((_) {});
    if (rest != null && rest.isPaused) {
      rest.resume();
    }
  }

  /// Cancels the body [bodyRefusedWhileReading] kept, which ends the
  /// connection: only once the response has been written and flushed (a
  /// streamed one). A socket detached to answer reads the rest off itself.
  Future<void> releaseRefusedBody() async {
    final body = _bodyOrNull;
    final subscription = body?.refusedRest;
    body?.refusedRest = null;
    await subscription?.cancel();
  }

  /// Lets go of the socket's body once the request is answered: the server
  /// takes an unread one off the connection, one upgraded to a WebSocket has
  /// none, and the stream would keep the whole HTTP request (parser,
  /// headers, response) alive as long as the connection.
  ///
  /// A body that the client did send, and that nothing has read, is gone with
  /// it: who asks for it from now on (a handler past its timeout, a
  /// `terminate()`) gets a [StateError], not an empty one. One that was read,
  /// or that came whole with its request, stays.
  void detachBody() {
    if (_bodyStream != null && _declaresBody) {
      _ofBody.isGone = true;
    } else if (!(_bodyOrNull?.hasBegun ?? false)) {
      _bodyBytes ??= const <int>[];
    }
    _bodyStream = null;
  }

  /// Whether the client announced a body: `dart:io` has a stream for a request
  /// without one too.
  bool get _declaresBody =>
      headers.has('transfer-encoding') || (contentLength ?? 0) > 0;

  bool get _isBodyGone => _bodyOrNull?.isGone ?? false;

  /// Throws when the body went unread with the answer ([detachBody]).
  void _refuseGone() {
    if (!_isBodyGone) {
      return;
    }
    final declared = contentLength;
    if (declared != null) {
      _enforceLimit(declared);
    }
    throw StateError(
      'The body of $methodText $path cannot be read any more: nothing had '
      'read it when the request was answered. Read it before the answer, and '
      'before the timeout of the request.',
    );
  }

  /// Whether the body is still on the socket, unread and unclaimed:
  /// nothing called [bytes], [body] or [bodyStream] for it, or the call was
  /// refused before reading (a declared `Content-Length` above
  /// [maxBodyBytes]). The server takes such a body off the connection
  /// itself before it answers, so the response never waits for a client
  /// that sends it slowly. Always false for [Request.fake].
  bool get hasUnreadBody => _bodyStream != null;

  /// The raw body as it arrives, once, never above [maxBodyBytes]: for
  /// forwarding it ([UpstreamProxy]) or writing it somewhere without
  /// buffering. After [bytes] it replays the cached bytes.
  ///
  /// The call claims the body (see [hasUnreadBody]) even before the
  /// stream is listened to.
  Stream<List<int>> bodyStream() {
    if (_bodyBytes == null && _bodyStream != null && contentLength != 0) {
      _ofBody.isStreamedAway = true;
    }
    return _limitedBody();
  }

  /// Whether [bodyStream] gave a body away that nothing else has: [bytes] and
  /// [body] are empty since, though the client sent one.
  @internal
  bool get bodyStreamedAway => _bodyOrNull?.isStreamedAway ?? false;

  /// Whether the client sent a body that nothing has as it came any more:
  /// [bodyStream] gave it away, or a form was parsed as it arrived. After
  /// [bytes] it is there each time.
  @internal
  bool get isBodySpent =>
      bodyStreamedAway || (_bodyOrNull?.isFormSpent ?? false);

  /// The body as a stream that never exceeds [maxBodyBytes] (multipart
  /// bodies are parsed as they arrive instead of being buffered).
  Stream<List<int>> _limitedBody() {
    if (_bodyOrNull case final body? when body.hasBegun) {
      return _streamOnceRead(body);
    }
    final cached = _bodyBytes;
    final stream = _bodyStream;
    if (cached == null && !_isBodyGone) {
      _bodyStream = null;
      _bodyBytes = const <int>[];
    }
    return _limited(cached, stream);
  }

  Stream<List<int>> _streamOnceRead(_BodyState body) async* {
    yield await _bytesOnceRead(body);
  }

  Stream<List<int>> _limited(
    List<int>? cached,
    Stream<List<int>>? stream,
  ) async* {
    if (cached != null) {
      _enforceLimit(cached.length);
      _ofBody.cacheHandedOut = true;
      yield cached;
      return;
    }
    _refuseGone();
    final declared = contentLength;
    if (declared != null) {
      try {
        _enforceLimit(declared);
      } on PayloadTooLargeHttpException {
        // Refused unread: it stays the server's to discard.
        if (stream != null) {
          _bodyStream = stream;
          _bodyBytes = null;
          _ofBody
            ..isStreamedAway = false
            ..isFormSpent = false
            ..forgetEmpty();
        }
        rethrow;
      }
    }
    if (stream == null) {
      return;
    }
    yield* _guarded(stream);
  }

  /// The uploaded file at [key] (dot notation: `photos.0`), or `null`
  /// (`$request->file('avatar')`).
  Future<UploadedFile?> file(String key) async {
    final value = _dig(await all(), key);
    return value is UploadedFile ? value : null;
  }

  /// Whether [key] holds an uploaded file, or a list with at least one
  /// (`$request->hasFile('photos')`).
  Future<bool> hasFile(String key) async {
    final value = _dig(await all(), key);
    return value is UploadedFile ||
        (value is List && value.any((item) => item is UploadedFile));
  }

  /// Every file uploaded with this request, whatever its name, also one that no
  /// rule has looked at. What a rule has let through stands in the validated
  /// data.
  Future<List<UploadedFile>> uploadedFiles() async {
    await body();
    return List.unmodifiable(_ofBody.uploads);
  }

  /// Deletes the temporary files of the uploads; runs when the request
  /// scope ends (after the response is sent).
  Future<void> deleteUploads() async {
    if (_bodyOrNull case final body?) {
      await deleteUploadedFiles(body.uploads);
    }
  }

  void _scheduleCleanup() {
    final body = _ofBody;
    if (body.isCleanupScheduled) {
      return;
    }
    body.isCleanupScheduled = true;
    Scope? scope;
    try {
      scope = Container.current.currentScope;
    } on StateError {
      scope = null; // No container (a bare kernel in unit tests).
    }
    if (scope != null) {
      scope.onDispose(deleteUploads);
    } else {
      defer(deleteUploads);
    }
  }

  bool _isTooLarge(int size) {
    final limit = maxBodyBytes;
    return limit != null && size > limit;
  }

  void _enforceLimit(int size) {
    if (_isTooLarge(size)) {
      // Laravel's ValidatePostSize message; the limit is not disclosed.
      throw const PayloadTooLargeHttpException();
    }
  }

  /// Parses the body according to its content type:
  /// JSON → decoded value, form → a map read like PHP's `parse_str` (see
  /// [parseQueryString]), otherwise the raw text (or `null` when empty).
  Future<Object?> body() async {
    final body = _body();
    return _handOut(body is Future<Object?> ? await body : body);
  }

  /// [parsed], which whoever gets it may change: the input has its own then,
  /// if it was read before ([_readInput]).
  Object? _handOut(Object? parsed) {
    if (parsed != null) {
      if (identical(_ofBody.input, parsed)) {
        _ofBody.input = <String, Object?>{..._ofBody.input!};
      }
      _ofBody.read = _BodyRead.handedOut;
    }
    return parsed;
  }

  /// [body], at once when its bytes are here already.
  FutureOr<Object?> _body() {
    final body = _ofBody..throwIfUnparsable();
    if (body.read != _BodyRead.not) {
      return body.parsed;
    }
    _refuseGone();
    final declared = headers.contentType;
    final type = BodyType.of(declared);
    final boundary = type.isMultipart ? multipartBoundary(declared) : null;
    if (boundary != null) {
      return body.isReading || body.isParsing
          ? _bodyOnceRead(body)
          : _multipartBody(boundary);
    }
    final raw = _bytes();
    return raw is Future<List<int>>
        ? raw.then((raw) => _parseBody(raw, BodyType.of(headers.contentType)))
        : _parseBody(raw, type);
  }

  /// What [_body] gives once the form that is being read is there.
  Future<Object?> _bodyOnceRead(_BodyState body) async {
    await body.whenRead;
    return _body();
  }

  Future<Object?> _multipartBody(String boundary) async {
    final arrives = _bodyBytes == null && _bodyStream != null;
    final form = _limitedBody();
    final body = _ofBody
      ..isParsing = true
      ..isFormSpent = arrives;
    try {
      final multipart = await parseMultipart(
        form,
        boundary,
        limits: multipartLimits,
      );
      body.uploads.addAll(multipart.files);
      if (multipart.files.isNotEmpty) {
        _scheduleCleanup();
      }
      if (body.read == _BodyRead.not) {
        body
          ..read = _BodyRead.parsed
          ..parsed = multipart.fields;
      }
      return body.parsed; // Another one, if [replace] came meanwhile.
    } catch (error, stackTrace) {
      // Refused unread, a higher limit may let it in; and [replace] may have
      // put another in its place.
      if (!hasUnreadBody &&
          !_isTooLarge(_bodyBytes?.length ?? 0) &&
          body.read == _BodyRead.not) {
        body.unparsable = (error, stackTrace);
      }
      rethrow;
    } finally {
      body.end();
    }
  }

  /// [raw] as [body] has it. One that cannot be parsed is refused each time
  /// it is asked for: it is not an empty one.
  Object? _parseBody(List<int> raw, BodyType type) {
    final body = _ofBody..throwIfUnparsable();
    if (body.read != _BodyRead.not) {
      return body.parsed; // Two asked while it was read.
    }
    try {
      body.parsed = _parsed(raw, type);
    } on HttpException catch (error, stackTrace) {
      body.unparsable = (error, stackTrace);
      rethrow;
    }
    body.read = _BodyRead.parsed;
    return body.parsed;
  }

  Object? _parsed(List<int> raw, BodyType type) {
    if (raw.isEmpty) {
      return null;
    }
    if (type.isJson) {
      final refuseAbove = maxJsonDepth;
      final emptyFrom = jsonMaxDepth;
      // The nesting at which a limit applies; each level takes a byte, so
      // a body shorter than the lowest of them is not counted at all.
      final refuseAt = refuseAbove == null ? null : refuseAbove + 1;
      final lowest = refuseAt == null || emptyFrom == null
          ? refuseAt ?? emptyFrom
          : math.min(refuseAt, emptyFrom);
      // The reader looks at the depth before each array and object it opens,
      // and gives up at the lowest limit: what it has read is within both.
      if (raw is Uint8List && (lowest == null || lowest > 0)) {
        final reader = JsonReader(raw, below: lowest);
        final value = reader.read();
        if (!reader.gaveUp) {
          return value;
        }
        if (reader.keysCollide) {
          _refuseKeys();
        }
      }
      if (lowest != null && raw.length >= lowest) {
        // Counted on the bytes, before the decoder: nothing that walks the
        // decoded value recursively ever sees a nesting past the limits.
        final nesting = jsonNesting(
          raw,
          stopAt: math.max(refuseAt ?? 0, emptyFrom ?? 0),
        );
        if (refuseAbove != null && nesting > refuseAbove) {
          throw BadRequestHttpException(
            'JSON body nesting exceeds the limit of $refuseAbove levels.',
          );
        }
        if (emptyFrom != null && nesting >= emptyFrom) {
          // PHP's json_decode gives null past its depth, and Laravel's
          // `(array) null` is no input at all.
          return <String, Object?>{};
        }
      }
      if (jsonKeysCollide(raw)) {
        _refuseKeys();
      }
      try {
        return decodeJsonBody(raw);
      } on FormatException catch (error) {
        throw BadRequestHttpException('Malformed JSON body: ${error.message}');
      }
    }
    if (type.isForm) {
      // Counted on the bytes, before anything is decoded: `&` (0x26) is
      // never part of a multibyte UTF-8 sequence, so the pairs are the
      // same, and a body over the limit is refused without decoding it.
      final limit = maxInputVars;
      if (limit != null) {
        if (_overInputVars(_countInputVars(raw, limit), limit)
            case final error?) {
          throw error;
        }
      }
      return parseQueryString(_lenientUtf8.decode(raw));
    }
    return _lenientUtf8.decode(raw);
  }

  static Never _refuseKeys() => throw const BadRequestHttpException(
    'JSON body has an object whose keys collide.',
  );

  /// Registers a transformer applied to every input value returned by
  /// [all] and [input] (strings are visited recursively inside maps/lists).
  ///
  /// It is given the whole key of each. A body in which one name of
  /// thousands of characters stands above thousands of values has keys that
  /// are together many times as long as itself, and is a `413` then.
  void addInputTransformer(InputTransformer transformer) {
    _ofBody.longestKey = _ofAnyLength;
    _addTransformer((key, value) => transformer(key!, value));
  }

  /// As [addInputTransformer], for a transformer to which only [keys] matter:
  /// it is given null for a key that is longer than all of them. The client
  /// writes the keys: one may be long and have many values below it.
  @internal
  void addInputTransformerOf(
    Set<String> keys,
    Object? Function(String? key, Object? value) transformer,
  ) {
    for (final key in keys) {
      _ofBody.longestKey = math.max(_ofBody.longestKey, key.length);
    }
    _addTransformer(transformer);
  }

  void _addTransformer(
    Object? Function(String? key, Object? value) transformer,
  ) {
    _ofBody.transformers.add(transformer);
    _ofBody.input = null;
    _queryRead?.transformed = null;
  }

  /// Merged input: the body fields, then the query parameters the body does
  /// not have (Laravel's `input + query`: the body wins key by key, and its
  /// keys come first), with input transformers applied. Computed once per
  /// request (until a transformer is added); each call returns a fresh
  /// top-level map.
  ///
  /// Transformers apply to the input as the client sent it, like Laravel's
  /// `TransformsRequest`, which rewrites the request's parameter bags when
  /// the middleware runs. Fields set later by [merge] or [replace] are kept
  /// as given.
  Future<Map<String, Object?>> all() async {
    final input = _all();
    return input is Future<Map<String, Object?>> ? await input : input;
  }

  /// [all], at once when the body is here already.
  FutureOr<Map<String, Object?>> _all() {
    final input = _readInput();
    return input is Future<Map<String, Object?>>
        ? input.then((input) => <String, Object?>{...input})
        : <String, Object?>{...input};
  }

  /// [_all] for who only reads it: the map that is kept, not a copy.
  FutureOr<Map<String, Object?>> _readInput() {
    final cached = _ofBody.input;
    if (cached != null) {
      return cached;
    }
    final parsed = _body();
    return parsed is Future<Object?>
        ? parsed.then((_) => _inputOnceRead())
        : _inputOnceRead();
  }

  /// The input once the body is parsed: the map of the body itself where
  /// nothing is to be added to it or changed, and nobody else has it. Who
  /// waited for the body together with others gets what the first one made.
  Map<String, Object?> _inputOnceRead() {
    final body = _ofBody;
    if (body.input case final input?) {
      return input;
    }
    final parsed = body.parsed;
    final query = _query;
    if (parsed is Map<String, Object?> &&
        body.read == _BodyRead.parsed &&
        body.transformedBy >= body.transformers.length &&
        query.isEmpty) {
      return body.input = parsed;
    }
    final input = _fieldsOf(parsed);
    for (final MapEntry(:key, :value) in query.entries) {
      if (!input.containsKey(key)) {
        input[key] = value;
      }
    }
    return body.input = input;
  }

  /// The body's fields as [all] sees them, without the query (Laravel's
  /// `getInputSource()->all()`): the transformers the fields have not been
  /// through yet applied, so a body sent by the client gets all of them and
  /// a [replace]d one only those registered since. A middleware that
  /// rebuilds the body with [replace] starts from this, so the fields the
  /// client sent keep what `TrimStrings` made of them.
  ///
  /// A JSON body that is a list at the top (`[{"email": ...}, ...]`, a bulk
  /// import) gives its elements under the keys `'0'`, `'1'`, ..., as PHP
  /// reads a list: `input('0.email')` and a rule on `*.email` reach them,
  /// and next to the query the body wins key by key, as Laravel's
  /// `input + query` does.
  Future<Map<String, Object?>> bodyInput() async => _bodyInput();

  /// [bodyInput], at once when the body is here already.
  FutureOr<Map<String, Object?>> _bodyInput() {
    final parsed = _body();
    return parsed is Future<Object?>
        ? parsed.then(_fieldsOf)
        : _fieldsOf(parsed);
  }

  Map<String, Object?> _fieldsOf(Object? parsed) {
    final fields = <String, Object?>{
      if (parsed is Map<String, Object?>)
        ...parsed
      else if (parsed is Map<Object?, Object?>)
        for (final MapEntry(:key, :value) in parsed.entries) '$key': value
      else if (parsed is List<Object?>)
        for (final (index, value) in parsed.indexed) '$index': value,
    };
    if (_ofBody.transformedBy >= _ofBody.transformers.length) {
      return fields;
    }
    return _transform(fields, _ofBody.transformedBy);
  }

  /// Adds [input] to the body's fields, overwriting those of the same name,
  /// like Laravel's `$request->merge()`: [all], [input] and validation see
  /// it from now on. The body is read first when it was not.
  ///
  /// The fields already there keep what the input transformers made of
  /// them, and [input] is kept as given (Laravel merges into a parameter
  /// bag that `TrimStrings` and `ConvertEmptyStringsToNull` cleaned
  /// earlier).
  Future<void> merge(Map<String, Object?> input) async {
    await _body();
    // It is here now, and nothing is waited for from here on: two that merge
    // at once keep the fields of both.
    _setBody({..._fieldsOf(_ofBody.parsed), ...input});
  }

  /// Replaces the body's fields with [input], like Laravel's
  /// `$request->replace()`; query parameters stay. A body not read yet is
  /// discarded. [input] is kept as given: the input transformers registered
  /// so far do not apply to it.
  void replace(Map<String, Object?> input) => _setBody({...input});

  void _setBody(Map<String, Object?> fields) {
    _ofBody.parsed = fields;
    _ofBody.unparsable = null;
    _ofBody.read = _BodyRead.parsed;
    _ofBody.transformedBy = _ofBody.transformers.length;
    _ofBody.input = null;
  }

  /// Runs the transformers from index [from] on every leaf of [fields]. The
  /// key is the leaf's path in dot notation (`user.password`, `tags.0`), as
  /// `TransformsRequest::cleanArray` builds it; null when it is longer than
  /// [_BodyState.longestKey].
  ///
  /// Where every key is asked for, what they have beyond 256 characters each
  /// may be 16 Mi characters together. More is a `413`, as in Laravel, whose
  /// limit is 20 MiB for the keys and all that is before them
  /// (`TransformsRequest::$maxKeyBytes`).
  Map<String, Object?> _transform(Map<String, Object?> fields, [int from = 0]) {
    var beyond = 0;
    String? keyOf(String path) {
      if (path.length > _ofBody.longestKey) {
        return null;
      }
      if (path.length > 256 && (beyond += path.length - 256) > 16 << 20) {
        throw const PayloadTooLargeHttpException(
          'The cumulative size of the input keys is too large.',
        );
      }
      return path;
    }

    String? below(String? key, Object? child) =>
        key == null ? null : keyOf('$key.$child');

    Object? walk(Object? value, String? key) {
      if (value is Map<Object?, Object?>) {
        return <String, Object?>{
          for (final entry in value.entries)
            '${entry.key}': walk(entry.value, below(key, entry.key)),
        };
      }
      if (value is List<Object?>) {
        return <Object?>[
          for (var i = 0; i < value.length; i++) walk(value[i], below(key, i)),
        ];
      }
      var current = value;
      for (var i = from; i < _ofBody.transformers.length; i++) {
        current = _ofBody.transformers[i](key, current);
      }
      return current;
    }

    return {
      for (final MapEntry(:key, :value) in fields.entries)
        key: walk(value, keyOf(key)),
    };
  }

  /// Dot-notation input lookup across body and query (`user.email`).
  ///
  /// Query and form values are strings; for `int`, `double`, `num` and
  /// `bool` they are converted (`?page=5` → `input<int>('page')` is `5`).
  /// A value that cannot be converted yields [fallback].
  Future<T?> input<T>(String key, [T? fallback]) async {
    final value = _dig(await all(), key);
    if (value is T) {
      return value;
    }
    final converted = value is String ? _convert<T>(value) : null;
    return converted ?? fallback;
  }

  bool get _mayHaveBody =>
      !const {'GET', 'HEAD', 'OPTIONS'}.contains(method) &&
      (int.tryParse(headers.first('content-length') ?? '') ?? 0) > 0;

  /// [input] for code that cannot wait, such as a model scope. It sees the
  /// body only once something awaited the input of this request (a
  /// validation, a filter, [all]) or [replace]d it; until then the query
  /// string.
  ///
  /// With asserts on (tests, `dart run --enable-asserts`) a key the query
  /// lacks on a request whose body was not read yet fails loudly, because
  /// the body would be skipped without a word.
  T? inputSync<T>(String key, [T? fallback]) {
    final isRead = switch (_bodyOrNull) {
      null => false,
      final body => body.input != null || body.read != _BodyRead.not,
    };
    final value = _dig(isRead ? _inputOnceRead() : queryInput, key);
    assert(
      isRead || value != null || !_mayHaveBody,
      'Request.inputSync("$key") ran before the body was read: await '
      'request.all() or validate() first.',
    );
    if (value is T) {
      return value;
    }
    final converted = value is String ? _convert<T>(value) : null;
    return converted ?? fallback;
  }

  /// `$request->integer('page', 1)`: the input as an `int` (a boolean as 1 or
  /// 0), or [fallback] when it is missing or not a number.
  Future<int> integer(String key, [int fallback = 0]) async =>
      _asInt(_dig(await all(), key), fallback);

  /// `$request->float('price')`: the input as a `double` (a boolean as 1 or
  /// 0), or [fallback].
  Future<double> float(String key, [double fallback = 0]) async =>
      _asDouble(_dig(await all(), key), fallback);

  /// `$request->boolean('remember')`: `true` for `true`, `1`, `"1"`,
  /// `"true"`, `"on"` and `"yes"` (PHP's `FILTER_VALIDATE_BOOLEAN`), `false`
  /// for anything else, and [fallback] when the key is missing.
  Future<bool> boolean(String key, [bool fallback = false]) async =>
      _asBool(_dig(await all(), key), fallback);

  /// `$request->string('name')`: the input as a `String` (numbers and
  /// booleans are converted), or [fallback] when it is missing.
  Future<String> string(String key, [String fallback = '']) async =>
      _asString(_dig(await all(), key), fallback);

  // Query string, synchronously: it is in memory from the start, so these
  // need no `await` (the body has `request.validated()` for that).

  /// The query parameter [key] (dot notation) as an `int`, without `await`
  /// (`?page=2` → `2`), or [fallback]. Converted like [integer].
  int queryInt(String key, [int fallback = 0]) =>
      _asInt(_dig(_query, key), fallback);

  /// The query parameter [key] as a `double`, or [fallback].
  double queryDouble(String key, [double fallback = 0]) =>
      _asDouble(_dig(_query, key), fallback);

  /// The query parameter [key] as a `bool` (like [boolean]), or [fallback]
  /// when it is missing.
  bool queryBool(String key, [bool fallback = false]) =>
      _asBool(_dig(_query, key), fallback);

  /// The query parameter [key] as a `String`, or [fallback] when it is
  /// missing.
  String queryString(String key, [String fallback = '']) =>
      _asString(_dig(_query, key), fallback);

  /// [queryInput] with the input transformers applied (`TrimStrings`
  /// changes query values too, as in Laravel).
  Map<String, Object?> get _query {
    if (_bodyOrNull?.transformers.isEmpty ?? true) {
      return queryInput;
    }
    return _countedQuery().transformed ??= _transform(queryInput);
  }

  static int _asInt(Object? value, int fallback) => switch (value) {
    final int value => value,
    final num value => _finiteInt(value) ?? fallback,
    final String value => _convert<int>(value) ?? fallback,
    final bool value => value ? 1 : 0,
    _ => fallback,
  };

  static double _asDouble(Object? value, double fallback) => switch (value) {
    final num value => value.toDouble(),
    final String value => _convert<double>(value) ?? fallback,
    final bool value => value ? 1 : 0,
    _ => fallback,
  };

  static bool _asBool(Object? value, bool fallback) => switch (value) {
    null => fallback,
    final bool value => value,
    final num value => value == 1,
    final String value => _truthy.contains(value.trim().toLowerCase()),
    _ => false,
  };

  static String _asString(Object? value, String fallback) =>
      value == null ? fallback : phpTextOfInput(value) ?? fallback;

  /// [value] as an integer, or null when it is not a finite number: `NaN`,
  /// an infinity and what overflows to one (`1e999`) have no integer, and
  /// `toInt` throws on them.
  static int? _finiteInt(num? value) =>
      value == null || !value.isFinite ? null : value.toInt();

  static const Set<String> _truthy = {'1', 'true', 'on', 'yes'};
  static const Set<String> _falsy = {'0', 'false', 'off', 'no', ''};

  static Type _type<X>() => X;

  static T? _convert<T>(String raw) {
    final value = raw.trim();
    bool wants<X>() => T == X || T == _type<X?>();
    final lower = value.toLowerCase();
    // Numbers as PHP reads them: `NaN`, `Infinity` and `0x1A` are none.
    final Object? converted = wants<int>()
        ? _finiteInt(phpNumeric(value))
        : wants<double>()
        ? phpNumeric(value)?.toDouble()
        : wants<num>()
        ? phpNumeric(value)
        : wants<bool>()
        ? (_truthy.contains(lower)
              ? true
              : (_falsy.contains(lower) ? false : null))
        : null;
    return converted is T ? converted : null;
  }

  /// Whether [key] is present in the input, even if it is empty or null.
  Future<bool> has(String key) async {
    final input = await all();
    final dot = key.lastIndexOf('.');
    final parent = dot < 0 ? input : _dig(input, key.substring(0, dot));
    final last = key.substring(dot + 1);
    if (parent is Map<Object?, Object?>) {
      return parent.containsKey(last);
    }
    final index = int.tryParse(last);
    return parent is List<Object?> &&
        index != null &&
        '$index' == last &&
        index >= 0 &&
        index < parent.length;
  }

  /// Typed route parameter. Supports `String`, `int`, `double`, `bool`.
  /// Throws [NotFoundHttpException] when missing or unparsable, so a route
  /// like `/users/{id}` with `id = abc` yields a 404 (Laravel parity).
  ///
  /// Typed ids (opt-in): an extension type over `int` or `String`
  /// (`param<UserId>('user')`) works as its representation. To validate
  /// further, pass [parse] (`parse: UserId.parse`), or register a parser
  /// for the parameter name in `bootstrap/ids.dart` (`IdParsers`, see
  /// `ApplicationBuilder.withIds`); every read of that name then goes
  /// through it. A [FormatException] or [ArgumentError] from a parser
  /// yields a 404.
  T param<T>(String key, {T Function(String raw)? parse}) {
    final raw = _routeParams[key];
    if (raw == null) {
      throw NotFoundHttpException('Route parameter [$key] is missing.');
    }
    final Object? Function(String raw)? parser =
        parse ?? Container.currentOrNull?.tryMake<IdParsers>()?.parserFor(key);
    if (parser != null) {
      final Object? parsed;
      try {
        parsed = parser(raw);
      } on FormatException {
        throw NotFoundHttpException(
          'Route parameter [$key] with value "$raw" is not a valid id.',
        );
      } on ArgumentError {
        throw NotFoundHttpException(
          'Route parameter [$key] with value "$raw" is not a valid id.',
        );
      }
      if (parsed is T) {
        return parsed;
      }
    }
    final Object? parsed = switch (T) {
      const (String) => raw,
      const (int) => switch (phpNumeric(raw)) {
        final int number => number,
        _ => null,
      },
      const (double) => phpNumeric(raw)?.toDouble(),
      const (bool) => switch (raw.toLowerCase()) {
        'true' || '1' => true,
        'false' || '0' => false,
        _ => null,
      },
      _ => raw,
    };
    if (parsed is T) {
      return parsed;
    }
    throw NotFoundHttpException(
      'Route parameter [$key] with value "$raw" is not a valid $T.',
    );
  }

  /// Resolves [T] from the container of the active request scope.
  T make<T extends Object>({String? name}) =>
      Container.current.make<T>(name: name);

  /// Request attribute holding the result of the route's declared
  /// validation (`.validates()` / `.rules()`).
  static const String validatedAttribute = 'daravel.validated';

  /// The input validated by the route's `.validates(FormRequest)` or
  /// `.rules({...})` (Laravel's `$request->validated()`); throws a
  /// [StateError] when the route declares neither.
  ValidatedData validated() {
    final data = attributes[validatedAttribute];
    if (data is ValidatedData) {
      return data;
    }
    throw StateError(
      'This route declares no validation. Add .validates(FormRequest) or '
      '.rules({...}) to the route, or call request.validate(...).',
    );
  }

  /// Validates the merged input (Laravel `$request->validate()`): throws a
  /// 422 [ValidationException] on failure, otherwise returns only the
  /// validated attributes.
  Future<ValidatedData> validate(
    Map<String, Object> rules, {
    Map<String, String> messages = const <String, String>{},
    Map<String, String> attributes = const <String, String>{},
  }) async {
    final plan = RulePlan.of(rules);
    PlanRun? refused;
    if (plan != null) {
      final input = _readInput();
      final fields = input is Future<Map<String, Object?>>
          ? await input
          : input;
      _checkLocale();
      final data = plan.validated(fields);
      if (data != null) {
        if (plan.waits) {
          final run = plan.run(fields, data, Container.currentOrNull);
          for (var answer = run.next(); answer != null; answer = run.next()) {
            run.take(await answer);
          }
          if (run.refusals != null) {
            refused = run;
          }
        }
        if (refused == null) {
          return data;
        }
      }
    }
    final input = refused?.checked ?? _all();
    final answer = Validator(
      input is Future<Map<String, Object?>> ? await input : input,
      refused?.refusals ?? rules,
      messages: messages,
      attributes: attributes,
      container: Container.currentOrNull,
      locale: this.attributes['locale'] as String? ?? currentLocale(),
    ).validateNow();
    return answer is Future<ValidatedData> ? await answer : answer;
  }

  /// The locale is for the messages of a failure, but one that cannot be had
  /// ends a validation that passes as well.
  void _checkLocale() {
    final own = attributes.isEmpty ? null : attributes['locale'] as String?;
    if (own == null) {
      checkCurrentLocale();
    }
  }

  /// Schedules [callback] to run after the response has been sent
  /// (Laravel's `defer()` helper); errors are reported, never surfaced to
  /// the client.
  void defer(FutureOr<void> Function() callback) =>
      (_rare.deferred ??= []).add(callback);

  /// The status this request was answered with, once the kernel has the
  /// answer: for what ends with the request ([Scope.onDispose]) and has to
  /// know whether it failed.
  @internal
  int? get answeredStatus => _progress < 2 ? null : _progress >> 1;
  @internal
  set answeredStatus(int? status) =>
      _progress = (status ?? 0) << 1 | _progress & 1;

  /// Whether [defer] was called, and its callbacks not taken yet.
  @internal
  bool get hasDeferred => _rareOrNull?.deferred?.isNotEmpty ?? false;

  /// Deferred callbacks registered with [defer]. Consumed by the kernel.
  List<FutureOr<void> Function()> takeDeferred() {
    final deferred = _rareOrNull?.deferred;
    final callbacks = <FutureOr<void> Function()>[...?deferred];
    deferred?.clear();
    return callbacks;
  }

  /// Stores the object bound to route parameter [param]. Called by the router.
  void setBinding(String param, Object? value) => _rare.bindings[param] = value;

  /// The object bound to route parameter [param] (see `Router.bind`).
  /// Throws [StateError] when nothing was bound.
  T binding<T>(String param) {
    final bindings = _rareOrNull?.bindings;
    if (bindings == null || !bindings.containsKey(param)) {
      throw StateError('No binding resolved for route parameter [$param].');
    }
    return bindings[param] as T;
  }

  static Object? _dig(Object? source, String key) {
    Object? current = source;
    for (final segment in key.split('.')) {
      if (current is Map<String, Object?>) {
        current = current[segment];
      } else if (current is Map<Object?, Object?>) {
        current = current[segment];
      } else if (current is List<Object?>) {
        final index = int.tryParse(segment);
        if (index == null ||
            index < 0 ||
            index >= current.length ||
            '$index' != segment) {
          return null; // `01` is another key, as in PHP.
        }
        current = current[index];
      } else {
        return null;
      }
    }
    return current;
  }

  @override
  String toString() => 'Request($method ${_target.path})';
}

/// Of a [Request] that a trusted proxy forwarded.
final class _Forwarded {
  bool isTrusted = false;
  String? ip;
  List<String> ips = const <String>[];
  List<String> Function()? readIps;
  String? scheme;
  String? host;
  int? port;
}

/// What was read of the query of a [Request].
final class _QueryRead {
  /// It has more pairs than [Request.maxInputVars].
  BadRequestHttpException? error;
  Map<String, String>? single;
  Map<String, List<String>>? all;
  Map<String, Object?>? input;
  Map<String, Object?>? transformed;
}

/// What was read of the body of a [Request], and its input.
final class _BodyState {
  _BodyRead read = _BodyRead.not;
  Object? parsed;

  /// Whether the bytes are being read.
  bool isReading = false;

  /// Whether the form is.
  bool isParsing = false;

  /// Why the bytes could not be read.
  (Object, StackTrace)? unreadable;

  /// Why the body could not be parsed: it is refused each time, and is not an
  /// empty one.
  (Object, StackTrace)? unparsable;

  /// Whether what the client sent is no longer to be had from the connection.
  bool get hasBegun => isReading || unreadable != null;

  Completer<void>? _ended;

  /// Completes, never with an error, when what is under way has ended.
  Future<void> get whenRead => (_ended ??= Completer<void>()).future;

  void end() {
    isReading = isParsing = false;
    _ended?.complete();
    _ended = null;
  }

  /// Whoever asked for the fields while a stream had the body found none. It
  /// was refused since, or broke off: that is no empty body.
  void forgetEmpty() {
    if (parsed == null) {
      read = _BodyRead.not;
      input = null;
    }
  }

  void throwIfUnparsable() {
    if (unparsable case (final error, final stackTrace)?) {
      Error.throwWithStackTrace(error, stackTrace);
    }
  }

  /// See [Request.all].
  Map<String, Object?>? input;

  late final List<UploadedFile> uploads = [];
  bool isCleanupScheduled = false;

  final List<Object? Function(String? key, Object? value)> transformers = [];

  /// The longest key that the [transformers] ask for; a longer one is not
  /// written for them.
  int longestKey = 0;

  /// How many of [transformers] the body's fields have been through
  /// already. 0 for the body as the client sent it. [Request.merge] and
  /// [Request.replace] set it to the count at that moment: Laravel transforms
  /// its parameter bags when the middleware runs, so input merged afterwards
  /// is kept as given, and only a transformer registered later still sees it.
  int transformedBy = 0;

  /// Ends the read that is under way.
  void Function(Object error)? abortRead;
  int streamedBytes = 0;
  bool cacheHandedOut = false;

  /// See [Request.bodyRefusedWhileReading].
  StreamSubscription<List<int>>? refusedRest;

  /// See [Request.passRefusedBody].
  bool passesRest = false;
  bool refusalAwaitsRoute = false;
  bool isGone = false;
  bool isStreamedAway = false;

  /// Whether a form was read off the connection as it was parsed.
  bool isFormSpent = false;
}

/// What few requests have.
final class _Rare {
  String? requestIdTrustHeader;
  String? cspNonce;
  CancellationToken? cancellation;
  bool Function(Object error)? lostWithRefusal;
  List<FutureOr<void> Function()>? deferred;
  late final Map<String, Object?> bindings = <String, Object?>{};
}

/// What became of a request's body.
enum _BodyRead {
  /// Not parsed yet.
  not,

  /// Parsed, for the request alone.
  parsed,

  /// Given to the application, which may change it.
  handedOut,
}

/// Parses a query string (or form body) the way PHP's `parse_str` fills
/// Laravel's input: `a[]=1&a[]=2` is a list, `f[status]=x` a map, keys nest
/// up to [maxDepth] levels, and a repeated plain key keeps its last value.
/// Maps whose keys are exactly `0..n-1` become lists, as in Laravel's JSON.
/// With [maxInputVars], more nonempty pairs than that throws
/// [BadRequestHttpException] before any is decoded; without it (the
/// default) there is no limit: [Request] passes its own for what a client
/// sends, and a query string an application builds or parses itself is
/// not limited.
Map<String, Object?> parseQueryString(
  String query, {
  int maxDepth = 32,
  int? maxInputVars,
}) {
  if (maxInputVars != null) {
    if (maxInputVars <= 0) {
      throw ArgumentError.value(
        maxInputVars,
        'maxInputVars',
        'must be positive, or null for no limit',
      );
    }
    if (_overInputVars(
          _countInputVars(query.codeUnits, maxInputVars),
          maxInputVars,
        )
        case final error?) {
      throw error;
    }
  }
  if (query.isEmpty) {
    return <String, Object?>{};
  }
  final pairs = <(String, Object)>[];
  var start = 0;
  while (start < query.length) {
    final separator = query.indexOf('&', start);
    final end = separator < 0 ? query.length : separator;
    final pair = query.substring(start, end);
    start = separator < 0 ? query.length : separator + 1;
    if (pair.isEmpty) {
      continue;
    }
    final equals = pair.indexOf('=');
    final String key;
    final String value;
    try {
      key = _decodeFormComponent(
        equals == -1 ? pair : pair.substring(0, equals),
      );
      value = equals == -1
          ? ''
          : _decodeFormComponent(pair.substring(equals + 1));
    } on ArgumentError {
      continue; // Malformed percent-encoding: the pair is left out.
    }
    pairs.add((key, value));
  }
  return buildInput(pairs, maxDepth: maxDepth);
}

/// UTF-8 that reads bytes that are not UTF-8 as U+FFFD instead of throwing.
const Utf8Codec _lenientUtf8 = Utf8Codec(allowMalformed: true);

/// What reading a request body throws for [error] of its source.
///
/// `dart:io` reports two different things on the body stream as its own
/// `HttpException`: the connection closing before the body has arrived
/// ("Connection closed while receiving data"), and a body whose framing it
/// cannot parse (a chunk size that is not hexadecimal, a chunk longer than
/// its size). The first, like a `SocketException`, is the client going
/// away: a [ClientDisconnectedException]. The second is a malformed
/// request: a 400 for the exception handler and the access log (`dart:io`
/// closes the connection once the read of such a body is given up, so no
/// response reaches the client). Neither is a server error. Anything else
/// is handed on.
Object _bodyReadError(Object error) => switch (error) {
  io.HttpException(:final message)
      when !message.startsWith('Connection closed') =>
    const BadRequestHttpException('Malformed request body.'),
  IOException() => ClientDisconnectedException('Client Closed Request', error),
  _ => error,
};

/// The pairs of [query] by name, each with its values in order, as
/// `Uri.queryParametersAll` gives them but decoded with
/// [_decodeFormComponent]: nothing a client sends makes it throw.
Map<String, List<String>> _queryPairs(String query) {
  final pairs = <String, List<String>>{};
  for (final pair in query.split('&')) {
    if (pair.isEmpty) {
      continue;
    }
    final equals = pair.indexOf('=');
    try {
      final key = _decodeFormComponent(
        equals == -1 ? pair : pair.substring(0, equals),
      );
      final value = equals == -1
          ? ''
          : _decodeFormComponent(pair.substring(equals + 1));
      (pairs[key] ??= <String>[]).add(value);
    } on ArgumentError {
      continue; // Malformed percent-encoding: the pair is left out.
    }
  }
  return Map<String, List<String>>.unmodifiable({
    for (final MapEntry(:key, :value) in pairs.entries)
      key: List<String>.unmodifiable(value),
  });
}

/// [text] of a query string or a form body without its percent-encoding,
/// `+` read as a space.
///
/// Not `Uri.decodeQueryComponent`, which throws for two things any client
/// can send: bytes that are not UTF-8 (`%FF`, a 500 until 1.27.14), read
/// here as U+FFFD as in a multipart field, and a character that is not
/// percent-encoded (`name=café`, whose pair was dropped), kept here as PHP
/// keeps it. A `%` without two hex digits after it is an [ArgumentError].
String _decodeFormComponent(String text) {
  var plain = true;
  for (var i = 0; i < text.length; i++) {
    final unit = text.codeUnitAt(i);
    if (unit == 0x25 || unit == 0x2B) {
      plain = false;
      break;
    }
  }
  if (plain) {
    return text;
  }
  int hex(int at) {
    if (at >= text.length) {
      return -1;
    }
    final unit = text.codeUnitAt(at);
    return switch (unit) {
      >= 0x30 && <= 0x39 => unit - 0x30,
      >= 0x41 && <= 0x46 => unit - 0x37,
      >= 0x61 && <= 0x66 => unit - 0x57,
      _ => -1,
    };
  }

  final bytes = <int>[];
  for (var i = 0; i < text.length; i++) {
    final unit = text.codeUnitAt(i);
    if (unit == 0x2B) {
      bytes.add(0x20);
    } else if (unit == 0x25) {
      final high = hex(i + 1);
      final low = hex(i + 2);
      if (high < 0 || low < 0) {
        throw ArgumentError.value(text, 'text', 'Malformed percent-encoding');
      }
      bytes.add(high * 16 + low);
      i += 2;
    } else if (unit < 0x80) {
      bytes.add(unit);
    } else {
      // Characters sent as they are: their UTF-8 bytes, the whole run at
      // once (the encoder takes a surrogate pair as the one character it
      // is, and a lone surrogate as U+FFFD; a text without `%` or `+` was
      // returned above as it is).
      var end = i + 1;
      while (end < text.length && text.codeUnitAt(end) >= 0x80) {
        end++;
      }
      bytes.addAll(utf8.encode(text.substring(i, end)));
      i = end - 1;
    }
  }
  return _lenientUtf8.decode(bytes);
}

/// The nonempty `&`-separated pairs in [units] (the code units of a query
/// or the bytes of a form body: `&` is 0x26 in both, and never part of a
/// multibyte UTF-8 sequence), counted up to one past [limit] and no
/// further.
int _countInputVars(List<int> units, int limit) {
  var count = 0;
  var inPair = false;
  for (var i = 0; i < units.length; i++) {
    if (units[i] == 0x26) {
      inPair = false;
    } else if (!inPair) {
      inPair = true;
      if (++count > limit) {
        return count;
      }
    }
  }
  return count;
}

/// The `400` for [count] pairs over [limit], or null within it.
BadRequestHttpException? _overInputVars(int count, int limit) => count > limit
    ? BadRequestHttpException('Input exceeds the limit of $limit variables.')
    : null;

/// Nests `name[key][]`-style [pairs] into maps and lists, as PHP fills
/// `$_GET`, `$_POST` and `$_FILES` (used for query strings, form bodies and
/// multipart fields and files).
Map<String, Object?> buildInput(
  Iterable<(String, Object)> pairs, {
  int maxDepth = 32,
}) {
  final result = <String, Object?>{};
  // The next `[]` index of every map built here (PHP's nNextFreeElement):
  // finding it by scanning the map's keys made `a[]=` pairs quadratic.
  final nextIndex = HashMap<Map<String, Object?>, int>.identity();
  for (final (key, value) in pairs) {
    final open = key.indexOf('[');
    final segments = <String>[];
    if (open > 0) {
      var cursor = open;
      while (cursor < key.length && key[cursor] == '[') {
        final close = key.indexOf(']', cursor);
        if (close == -1) {
          break;
        }
        segments.add(key.substring(cursor + 1, close));
        cursor = close + 1;
      }
    }
    if (segments.length > maxDepth) {
      continue;
    }
    _putQueryValue(
      result,
      segments.isEmpty ? key : key.substring(0, open),
      segments,
      value,
      nextIndex,
    );
  }
  // The top level stays a map even for keys like `0`, `1`.
  return <String, Object?>{
    for (final entry in result.entries) entry.key: _listify(entry.value),
  };
}

void _putQueryValue(
  Map<String, Object?> map,
  String key,
  List<String> segments,
  Object value,
  Map<Map<String, Object?>, int> nextIndex,
) {
  if (segments.isEmpty) {
    _noteKey(map, key, nextIndex);
    map[key] = value;
    return;
  }
  var child = map[key];
  if (child is! Map<String, Object?>) {
    child = <String, Object?>{};
    _noteKey(map, key, nextIndex);
    map[key] = child;
  }
  var next = segments.first;
  if (next.isEmpty) {
    // `[]` appends at the next integer index, as in PHP: one past the
    // highest integer key so far.
    final index = nextIndex[child] ?? 0;
    if (index < 0) {
      return; // Nothing goes behind the largest number, as in PHP.
    }
    next = '$index';
  }
  _putQueryValue(child, next, segments.sublist(1), value, nextIndex);
}

/// Keeps the next `[]` index of [map] one past its highest integer key: a
/// number as PHP writes it, so not `05` or `+5`. Negative once the largest
/// number is taken.
void _noteKey(
  Map<String, Object?> map,
  String key,
  Map<Map<String, Object?>, int> nextIndex,
) {
  if (key != '0') {
    // What int.tryParse takes besides: a sign, leading zeros, 0x, spaces.
    final first = key.isEmpty ? 0 : key.codeUnitAt(0);
    if (first < 0x31 || first > 0x39) {
      return;
    }
    final last = key.codeUnitAt(key.length - 1);
    if (last < 0x30 || last > 0x39) {
      return;
    }
  }
  final number = int.tryParse(key);
  final next = nextIndex[map] ?? 0;
  if (number != null && next >= 0 && number >= next) {
    nextIndex[map] = number + 1;
  }
}

Object? _listify(Object? value) {
  if (value is! Map<String, Object?>) {
    return value;
  }
  final converted = <String, Object?>{
    for (final entry in value.entries) entry.key: _listify(entry.value),
  };
  var index = 0;
  final sequential = converted.keys.every((key) => key == '${index++}');
  if (sequential && converted.isNotEmpty) {
    return converted.values.toList();
  }
  return converted;
}

/// A `multipart/form-data` body with [fields] and [files] (an
/// [UploadedFile] or a list of them per name, sent as `name[]`).
List<int> _fakeMultipart(
  String boundary,
  Map<String, String> fields,
  Map<String, Object> files,
) {
  final out = BytesBuilder();
  void text(String value) => out.add(utf8.encode(value));
  for (final MapEntry(:key, :value) in fields.entries) {
    text('--$boundary\r\n');
    text('Content-Disposition: form-data; name="$key"\r\n\r\n');
    text('$value\r\n');
  }
  for (final MapEntry(:key, :value) in files.entries) {
    final uploads = switch (value) {
      UploadedFile() => [(key, value)],
      List<Object?>() => [
        for (final item in value) ('$key[]', item! as UploadedFile),
      ],
      _ => throw ArgumentError.value(value, key, 'UploadedFile or List'),
    };
    for (final (name, file) in uploads) {
      text('--$boundary\r\n');
      text(
        'Content-Disposition: form-data; name="$name"; '
        'filename="${file.clientName}"\r\n',
      );
      text('Content-Type: ${file.clientMimeType}\r\n\r\n');
      out.add(file.readAsBytesSync());
      text('\r\n');
    }
  }
  text('--$boundary--\r\n');
  return out.takeBytes();
}
