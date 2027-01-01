import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:meta/meta.dart';

import '../database/postgres/pg_value_text.dart';
import '../foundation/clock.dart';
import '../foundation/php.dart';
import '../foundation/php_json_writer.dart';
import '../foundation/php_serialize.dart';
import '../foundation/shared_result.dart';
import 'cookies.dart';
import 'file_response.dart';
import 'headers.dart';
import 'json_utf8_writer.dart';
import 'realtime.dart';
import 'request.dart';
import 'request_framing.dart';
import 'server_transport.dart';

part 'json_stream.dart';

/// Objects that know how to turn themselves into a [Response].
abstract interface class Responsable {
  /// The response for [request].
  Response toResponse(Request request);
}

/// A [Responsable] with async work to do first. The kernel awaits [prepare]
/// on what a route returns, then calls `toResponse`: a JSON:API resource loads
/// what `?include=` asks for there, because `toResponse` is synchronous.
abstract interface class PreparedResponsable implements Responsable {
  /// Prepares the object for [request] before it is turned into a response
  /// (loads what the query asks for).
  Future<void> prepare(Request request);
}

/// Objects that provide a JSON representation.
abstract interface class JsonSerializable {
  /// The JSON value of the object.
  Object? toJson();
}

/// Body of a [Response].
sealed class ResponseBody {
  /// Bodies are immutable.
  const ResponseBody();
}

/// No body.
final class EmptyBody extends ResponseBody {
  /// The empty body.
  const EmptyBody()
    : withheldType = null,
      withheldLength = 0,
      _isUnsized = false;

  /// What a `HEAD` leaves of a stream whose length nobody knows: no length is
  /// declared, since 0 is not the one a `GET` gets (RFC 9110, 8.6).
  const EmptyBody._unsized()
    : withheldType = null,
      withheldLength = 0,
      _isUnsized = true;

  /// The body of a `304` whose `200` would have had [withheldLength] bytes
  /// of [withheldType]: `CompressResponseMiddleware` needs both to give the
  /// `304` the headers it would have given the `200`.
  @internal
  const EmptyBody.withheld(this.withheldType, this.withheldLength)
    : _isUnsized = false;

  /// Whether the length of what was left out is not known.
  final bool _isUnsized;

  /// The `Content-Type` of the body left out; null when none was.
  @internal
  final String? withheldType;

  /// The length of the body left out, in bytes.
  @internal
  final int withheldLength;
}

/// A body held in memory.
final class BytesBody extends ResponseBody {
  /// A body of [bytes].
  const BytesBody(this.bytes);

  /// The body bytes.
  final List<int> bytes;
}

/// A body streamed as it is produced.
final class StreamBody extends ResponseBody {
  /// A body read from [stream], of [contentLength] bytes when known.
  const StreamBody(this.stream, {this.contentLength});

  /// The body chunks.
  final Stream<List<int>> stream;

  /// The body length, sent as `Content-Length` when known.
  final int? contentLength;
}

/// Immutable HTTP response (BLUEPRINT_V2 §7.2.3).
final class Response {
  /// A response with a status, headers and body; the named constructors
  /// (`Response.json`, `Response.html`...) are the usual way.
  Response({
    this.status = 200,
    Headers? headers,
    this.body = const EmptyBody(),
    this.contentLengthOverride,
    this.webSocket,
    this.webSocketCompression = false,
    this.webSocketMaxPayloadBytes = defaultWebSocketMaxPayloadBytes,
    this.webSocketMaxBufferedBytes = defaultWebSocketMaxBufferedBytes,
    this.webSocketSlowClientCode = 1008,
    this.webSocketDrainSpread,
    this.webSocketAssembleTimeout = defaultWebSocketAssembleTimeout,
    this.webSocketControlFrameBurst = defaultWebSocketControlFrameBurst,
    this.webSocketControlFramesPerSecond =
        defaultWebSocketControlFramesPerSecond,
    this.exception,
  }) : headers = headers ?? Headers();

  /// Whether the framework made this response for the request it answers,
  /// and no code of the application has seen it: only then may its headers
  /// be changed in place. A response an application has may be one it keeps
  /// and gives to every client, and what is written into it for one (the
  /// request id, a cookie) would go to the others.
  ///
  /// Whoever hands a response to the application takes this back first.
  @internal
  bool isOwn = false;

  /// Laravel's `$response->exception`: what this response was rendered
  /// from. An exception never passes through `next`, so this is how a
  /// middleware that used to catch one sees it, and how one wrapping a
  /// transaction knows to roll back.
  final Object? exception;

  /// Laravel's `withException`, on a copy: a renderer may answer with a
  /// shared response, and requests must not see each other's errors.
  Response withException(Object error) => _copyWith(exception: error);

  /// The largest WebSocket frame a route accepts unless it says otherwise:
  /// 1 MiB. `dart:io` sets no limit of its own (its default is the largest
  /// integer unless the build defines
  /// `dart.io.default.ws.max.payload.length`), so one client could make a
  /// worker buffer a frame of any size.
  static const int defaultWebSocketMaxPayloadBytes = 1 << 20;

  /// How much a WebSocket may have waiting to be sent, unless its route
  /// says otherwise: 4 MiB. A client that reads slower than the server
  /// writes (a bad network, a paused tab) made `dart:io` queue every frame
  /// in memory; past this the connection is closed instead
  /// ([webSocketSlowClientCode]) and the client reconnects.
  static const int defaultWebSocketMaxBufferedBytes = 4 << 20;

  /// How long a WebSocket message may take from its first byte to its last
  /// (all its fragments), unless its route says otherwise: 30 s, enough for
  /// a message of 1 MiB over a slow mobile network. Longer is closed with
  /// 1008.
  static const Duration defaultWebSocketAssembleTimeout = Duration(seconds: 30);

  /// The PING and PONG frames a WebSocket client may send at once, unless
  /// its route says otherwise: 20 (then
  /// [defaultWebSocketControlFramesPerSecond]). More is closed with 1008:
  /// each PING is answered, and the answers count toward the send buffer.
  static const int defaultWebSocketControlFrameBurst = 20;

  /// The PING and PONG frames per second after the burst: 5.
  static const int defaultWebSocketControlFramesPerSecond = 5;

  /// How far a server-sent event stream may fall behind its client before
  /// it ends with a `retry:` line ([Response.sse]): 1 MiB. For a moment, or
  /// while it catches up, up to four times that may wait.
  static const int defaultSseMaxBufferedBytes = 1 << 20;

  /// JSON response (`application/json`). [data] may contain maps, lists,
  /// numbers, strings, booleans, `null`, [DateTime] (ISO-8601 UTC), enums and
  /// [JsonSerializable] objects.
  ///
  /// [phpCompatible] writes the bytes of PHP's `json_encode()` (what a
  /// Laravel response sends), for clients that compare or sign them: `/`,
  /// `Xxxx` for non-ASCII, and `[]` for an empty map (an empty PHP
  /// array). Same values, so any JSON parser reads both alike.
  factory Response.json(
    Object? data, {
    int status = 200,
    Map<String, String>? headers,
    bool phpCompatible = false,
  }) => Response(
    status: status,
    headers: _headersWithOwnType('application/json', headers),
    body: BytesBody(
      phpCompatible
          ? encodePhpJsonUtf8(data, _phpEncoder)
          : encodeJsonUtf8(data, _toEncodable, dates: true),
    ),
  );

  /// `201 Created` JSON response with optional `Location` header.
  factory Response.created(Object? data, {String? location}) => Response.json(
    data,
    status: 201,
    headers: location == null ? null : <String, String>{'location': location},
  );

  /// `204 No Content`.
  factory Response.noContent({Map<String, String>? headers}) =>
      Response(status: 204, headers: Headers(headers));

  /// Plain text response.
  factory Response.text(
    String body, {
    int status = 200,
    Map<String, String>? headers,
  }) => Response(
    status: status,
    headers: _headersWithOwnType('text/plain; charset=utf-8', headers),
    body: BytesBody(utf8.encode(body)),
  );

  /// HTML response.
  factory Response.html(
    String html, {
    int status = 200,
    Map<String, String>? headers,
  }) => Response(
    status: status,
    headers: _headersWithOwnType('text/html; charset=utf-8', headers),
    body: BytesBody(utf8.encode(html)),
  );

  /// Redirect response.
  factory Response.redirect(String location, {int status = 302}) => Response(
    status: status,
    headers: Headers(<String, Object>{'location': location}),
  );

  /// Raw bytes with an explicit content type.
  /// Laravel's `back()`: to the `Referer` when it is a URL of this site
  /// (`Request.isSameOrigin`: the scheme, host and port the client used,
  /// the forwarded ones behind a trusted proxy), else to [previous] (the
  /// session's previous URL) when it is one too, or a path of this site
  /// (one `/`, not `//`), else to [fallback]. A foreign URL in either is
  /// ignored, so it cannot make this an open redirect.
  ///
  /// Inertia needs 303 after PUT, PATCH and DELETE: browsers repeat the
  /// method on a 302.
  factory Response.back(
    Request request, {
    String fallback = '/',
    String? previous,
    int? status,
  }) {
    final referer = request.headers.first('referer');
    return Response.redirect(
      referer != null && request.isSameOrigin(referer)
          ? referer
          : previous != null && _ofThisSite(request, previous)
          ? previous
          : fallback,
      status:
          status ??
          (request.headers.first('x-inertia') == 'true' &&
                  const {'PUT', 'PATCH', 'DELETE'}.contains(request.method)
              ? 303
              : 302),
    );
  }

  static bool _ofThisSite(Request request, String url) => url.startsWith('/')
      ? !url.startsWith('//') &&
            !url.contains(r'\') &&
            !url.codeUnits.any((unit) => unit <= 0x20 || unit == 0x7f)
      : request.isSameOrigin(url);

  /// `response()->download()`: [fileOrPath], a `File` or a path, as an
  /// attachment. [deleteFileAfterSend] removes it once it was sent, for a
  /// report made for this request. A missing file is a 404.
  static Future<Response> download(
    Object fileOrPath, {
    String? name,
    Map<String, String>? headers,
    bool deleteFileAfterSend = false,
    Request? request,
  }) => sendFile(
    fileOrPath,
    inline: false,
    name: name,
    headers: headers,
    request: request,
    deleteAfterSend: deleteFileAfterSend,
  );

  /// A download of content made in memory for this request (a generated
  /// configuration file, a small export): [bytes] as an attachment called
  /// [name]. [contentType] defaults to the type of [name]'s extension
  /// ([mimeTypeOf]), else `application/octet-stream`; the
  /// `Content-Disposition` is [contentDisposition], which also carries a
  /// non-ASCII [name]. [bytes] become the body without a copy.
  ///
  /// ```dart
  /// return Response.downloadBytes(utf8.encode(plist), name: 'exam.seb');
  /// ```
  factory Response.downloadBytes(
    List<int> bytes, {
    required String name,
    String? contentType,
    int status = 200,
    Map<String, String>? headers,
  }) => Response.bytes(
    bytes,
    contentType: contentType ?? mimeTypeOf(name),
    status: status,
    headers: {'content-disposition': contentDisposition(name), ...?headers},
  );

  /// Laravel's `response()->streamDownload()`: [body] written to the client
  /// as it is produced, never held whole (a large CSV export), as an
  /// attachment called [name]. [contentType] defaults to the type of
  /// [name]'s extension ([mimeTypeOf]), else `application/octet-stream`
  /// (in Laravel it is `text/html`); [contentLength], when
  /// known, lets the client show progress.
  ///
  /// A client that goes away cancels [body]'s subscription, so an
  /// `async*` producer stops at its next `yield`; a `HEAD` request gets the
  /// headers and never listens to [body].
  ///
  /// ```dart
  /// return Response.streamDownload(
  ///   DB.table('orders').lazy().map((row) => utf8.encode(csvLine(row))),
  ///   name: 'orders.csv',
  /// );
  /// ```
  factory Response.streamDownload(
    Stream<List<int>> body, {
    required String name,
    String? contentType,
    int? contentLength,
    int status = 200,
    Map<String, String>? headers,
  }) => Response.stream(
    body,
    contentType: contentType ?? mimeTypeOf(name),
    status: status,
    contentLength: contentLength,
    headers: {'content-disposition': contentDisposition(name), ...?headers},
  );

  /// `response()->file()`: shown by the browser. Pass [request] to answer
  /// `Range` (206), which PDF viewers and iOS media players need, and
  /// conditional requests. Never build [fileOrPath] from user input.
  static Future<Response> file(
    Object fileOrPath, {
    Request? request,
    String? name,
    String? contentType,
    Map<String, String>? headers,
  }) => sendFile(
    fileOrPath,
    inline: true,
    name: name,
    contentType: contentType,
    headers: headers,
    request: request,
  );

  /// A binary response of [bytes], with the given content type. [bytes]
  /// become the body as they are, without a copy: do not change them after.
  factory Response.bytes(
    List<int> bytes, {
    required String contentType,
    int status = 200,
    Map<String, String>? headers,
  }) => Response(
    status: status,
    headers: _headersWithType(contentType, headers),
    body: BytesBody(bytes),
  );

  /// A PDF made for this request (minutes, a result card, an invoice):
  /// [bytes] as `application/pdf`, shown by the browser, or downloaded
  /// when [inline] is false. [filename] names it in the
  /// `Content-Disposition` [contentDisposition] writes (a non-ASCII name
  /// included; an empty name, a path or a control character throws an
  /// [ArgumentError]); without it,
  /// an inline PDF has no disposition and a download a bare `attachment`.
  /// A `content-disposition` in [headers] wins. [bytes] become the body as
  /// they are, without a copy, so the buffer `Concurrency.runBytes` moved
  /// from a worker is the one written to the socket.
  ///
  /// ```dart
  /// final [pdf] = await Concurrency.runBytes([() => renderMinutes(data)]);
  /// return Response.pdf(pdf, filename: 'minutes-${session.id}.pdf');
  /// ```
  ///
  /// Daravel does not make PDFs itself: see the PDF guide for the ways to.
  factory Response.pdf(
    List<int> bytes, {
    String? filename,
    bool inline = true,
    int status = 200,
    Map<String, String>? headers,
  }) => Response.bytes(
    bytes,
    contentType: 'application/pdf',
    status: status,
    headers: {
      if (filename != null)
        'content-disposition': contentDisposition(filename, inline: inline)
      else if (!inline)
        'content-disposition': 'attachment',
      ...?headers,
    },
  );

  /// A binary response of [bytes] made on another isolate: a PDF, a CSV, an
  /// image or a compressed body from `Concurrency.runBytes` (ADR-031). As
  /// [Response.bytes], which it is, [bytes] become the body without a copy,
  /// so the buffer moved from the worker is the one written to the socket.
  factory Response.computed(
    Uint8List bytes, {
    required String contentType,
    int status = 200,
    Map<String, String>? headers,
  }) => Response.bytes(
    bytes,
    contentType: contentType,
    status: status,
    headers: headers,
  );

  /// Server-sent events (Laravel's `response()->eventStream()`): each item of
  /// [events] (an [SseEvent], or a value sent as an `update` event) is
  /// written as it comes, a `: keep-alive` comment every [heartbeat] (none for
  /// null or less than a millisecond) keeps
  /// proxies from closing an idle stream, and [endStreamWith] (`</stream>`,
  /// as Laravel; `null` for none) closes it. The stream also ends when the
  /// server starts draining, so `EventSource` reconnects elsewhere. A client
  /// that went away is noticed at the next event or heartbeat (TCP reports
  /// nothing on an idle connection), which then cancels [events]. A client
  /// that stays more than [maxBufferedBytes] behind gets a `retry:` line and
  /// the end of the stream instead of what was queued, so it reconnects and
  /// the server does not queue for it ([defaultSseMaxBufferedBytes]; null
  /// pauses [events] instead, see [sseStream]).
  factory Response.sse(
    Stream<Object?> events, {
    Object? endStreamWith = '</stream>',
    Duration? heartbeat = const Duration(seconds: 15),
    Map<String, String>? headers,
    int? maxBufferedBytes = defaultSseMaxBufferedBytes,
  }) => Response(
    headers: Headers(<String, Object>{
      ...?headers,
      'content-type': 'text/event-stream',
      'cache-control': 'no-cache',
      'x-accel-buffering': 'no',
    }),
    body: StreamBody(
      sseStream(
        events,
        endStreamWith: endStreamWith,
        heartbeat: heartbeat,
        maxBufferedBytes: maxBufferedBytes,
      ),
    ),
  );

  /// Switches the connection to a WebSocket (`router.ws` returns this after
  /// the route's middleware passed); [handler] gets the socket inside the
  /// request's scope.
  ///
  /// [compress] true agrees to permessage-deflate when the client offers
  /// it; it is off by default. Compression keeps zlib state per
  /// connection, and a compressed message can inflate far beyond what
  /// arrived on the wire: [maxPayloadBytes] limits each message after
  /// inflation, but nothing limits what one connection inflates over
  /// many messages. Turn it on for a route whose clients are known and
  /// whose messages are large and repetitive text; leave it off for
  /// public endpoints and for many small messages.
  ///
  /// Once more than [maxBufferedBytes] wait to be sent (the client reads
  /// too slowly) the connection is closed with [slowClientCode].
  /// [drainSpread] spreads the close when the server shuts down
  /// ([webSocketDrainSpread]). A message above [maxPayloadBytes] (all its
  /// fragments together) is closed with 1009, one that takes longer than
  /// [assembleTimeout] to arrive, and PING/PONG frames past
  /// [controlFrameBurst] and [controlFramesPerSecond], with 1008.
  factory Response.webSocket(
    WebSocketHandler handler, {
    bool compress = false,
    int maxPayloadBytes = defaultWebSocketMaxPayloadBytes,
    int maxBufferedBytes = defaultWebSocketMaxBufferedBytes,
    int slowClientCode = 1008,
    Duration? drainSpread,
    Duration assembleTimeout = defaultWebSocketAssembleTimeout,
    int controlFrameBurst = defaultWebSocketControlFrameBurst,
    int controlFramesPerSecond = defaultWebSocketControlFramesPerSecond,
  }) => Response(
    status: 101,
    webSocket: handler,
    webSocketCompression: compress,
    webSocketMaxPayloadBytes: maxPayloadBytes,
    webSocketMaxBufferedBytes: maxBufferedBytes,
    webSocketSlowClientCode: slowClientCode,
    webSocketDrainSpread: drainSpread,
    webSocketAssembleTimeout: assembleTimeout,
    webSocketControlFrameBurst: controlFrameBurst,
    webSocketControlFramesPerSecond: controlFramesPerSecond,
  );

  /// Streamed body with an explicit content type.
  factory Response.stream(
    Stream<List<int>> stream, {
    required String contentType,
    int status = 200,
    int? contentLength,
    Map<String, String>? headers,
  }) => Response(
    status: status,
    headers: _headersWithType(contentType, headers),
    body: StreamBody(stream, contentLength: contentLength),
  );

  /// A JSON array of [items] written as they arrive (Laravel's
  /// `response()->streamJson()`): the same bytes as [Response.json] of the
  /// collected list, in chunks, so a large result set is never held whole.
  /// Feed it `DB.table('users').lazy()` or any stream of encodable values;
  /// [wrap] puts the array under a key, `{"data":[...]}`, and
  /// [phpCompatible] writes PHP's `json_encode()` bytes. See
  /// [jsonArrayBytes].
  factory Response.streamJson(
    Stream<Object?> items, {
    int status = 200,
    Map<String, String>? headers,
    bool phpCompatible = false,
    String? wrap,
  }) => Response.stream(
    jsonArrayBytes(items, phpCompatible: phpCompatible, wrap: wrap),
    contentType: 'application/json',
    status: status,
    headers: headers,
  );

  /// The status code.
  final int status;

  /// The response headers.
  final Headers headers;

  /// The body.
  final ResponseBody body;

  /// Set by [Response.webSocket]: the server upgrades the connection and
  /// hands the socket to this handler.
  final WebSocketHandler? webSocket;

  /// Whether the WebSocket agrees to permessage-deflate for clients that
  /// offer it (off unless asked for; see [Response.webSocket]).
  final bool webSocketCompression;

  /// The largest frame the WebSocket accepts (uncompressed bytes); a
  /// larger one fails the connection ([defaultWebSocketMaxPayloadBytes]).
  final int webSocketMaxPayloadBytes;

  /// How many bytes (characters, for text frames) may wait to be sent
  /// before the WebSocket is closed as a slow client
  /// ([defaultWebSocketMaxBufferedBytes]).
  final int webSocketMaxBufferedBytes;

  /// The close code a slow client gets: 1008 (policy violation) unless the
  /// route says otherwise (the Pusher server sends 4100, which Pusher
  /// clients answer by reconnecting after a backoff).
  final int webSocketSlowClientCode;

  /// Over how long a shutting-down server spreads closing these
  /// WebSockets (each at a random moment within it, bounded by the shutdown
  /// timeout), so their clients do not all reconnect at once; null closes
  /// them at once, with 1001.
  final Duration? webSocketDrainSpread;

  /// How long one message may take to arrive whole
  /// ([defaultWebSocketAssembleTimeout]).
  final Duration webSocketAssembleTimeout;

  /// PING/PONG frames a client may send at once
  /// ([defaultWebSocketControlFrameBurst]).
  final int webSocketControlFrameBurst;

  /// PING/PONG frames per second after the burst
  /// ([defaultWebSocketControlFramesPerSecond]).
  final int webSocketControlFramesPerSecond;

  /// Content length to advertise when the body was stripped (HEAD requests).
  final int? contentLengthOverride;

  static final JsonEncoder _encoder = JsonEncoder(_toEncodable);

  /// Encodes [data] with the framework's JSON conventions.
  static String encodeJson(Object? data) => _encoder.convert(data);

  /// What [Response.json] writes for a [value] that is no JSON value.
  @internal
  static Object? jsonValue(Object? value) => _toEncodable(value);

  static Object? _toEncodable(Object? value) {
    if (value is DateTime) {
      return jsonDate(value);
    }
    if (value is JsonSerializable) {
      final json = value.toJson();
      // An object is asked for once, so nobody sees to the keys of this one.
      return json is Map &&
              json is! Map<String, Object?> &&
              json.keys.any((key) => key is! String)
          ? _jsonMap(json)
          : json;
    }
    if (value is Enum) {
      return value.name;
    }
    if (value is BigInt) {
      return '$value'; // PHP holds it as a string.
    }
    if (value is PhpObject) {
      return value.properties;
    }
    if (value is Map) {
      return _jsonMap(value);
    }
    if (pgValueText(value) case final text?) {
      return text;
    }
    throw JsonUnsupportedObjectError(value);
  }

  /// [map] of another key than text, as `pluck('name', 'id')` gives.
  static Map<String, Object?> _jsonMap(Map<Object?, Object?> map) => {
    for (final MapEntry(:key, :value) in map.entries) _jsonKey(key): value,
  };

  /// [key] of a map as PHP has it in an array, where that can hold it. An
  /// object that is no value of a column is an error, as it is for a value.
  static String _jsonKey(Object? key) => switch (key) {
    final String text => text,
    null => '',
    final bool isTrue => isTrue ? '1' : '0',
    num() || BigInt() => '$key',
    DateTime() || Enum() => '${_toEncodable(key)}',
    _ => pgValueText(key) ?? (throw JsonUnsupportedObjectError(key)),
  };

  /// The bytes of PHP's `json_encode()` for [data] (`phpCompatible`):
  /// escaped slashes and non-ASCII, an empty map as `[]` (an empty PHP
  /// array) and a [PhpObject] as an object, so
  /// `const PhpObject('stdClass', {})` is `{}` as `(object) []` is in PHP.
  ///
  /// One pass ([PhpJsonEncoder]): the same bytes as `jsonEncode` followed by
  /// [phpJsonFromDart], without the intermediate string and its rewrite.
  static String encodePhpJson(Object? data) => _phpEncoder.convert(data);

  static const PhpJsonEncoder _phpEncoder = PhpJsonEncoder(
    toEncodable: _toEncodable,
  );

  static Headers _headersWithType(
    String contentType,
    Map<String, String>? extra,
  ) => Headers(extra)..set('content-type', contentType);

  /// [_headersWithType] for a constant of this file.
  static Headers _headersWithOwnType(
    String contentType,
    Map<String, String>? extra,
  ) => Headers(extra)..setOwn('content-type', contentType);

  /// Copy with [name] set to [value].
  Response withHeader(String name, String value) {
    final copy = headers.copy()..set(name, value);
    return _copyWith(headers: copy);
  }

  /// Copy with all [values] set.
  Response withHeaders(Map<String, String> values) {
    final copy = headers.copy();
    values.forEach(copy.set);
    return _copyWith(headers: copy);
  }

  /// Copy with every value of [name] replaced by [values] (a multi-valued
  /// header such as `Set-Cookie`); an empty list removes the header.
  Response withHeaderList(String name, List<String> values) {
    final copy = headers.copy()..remove(name);
    for (final value in values) {
      copy.add(name, value);
    }
    return _copyWith(headers: copy);
  }

  /// Copy with [headers] in place of this response's.
  @internal
  Response withOwnHeaders(Headers headers) => _copyWith(headers: headers);

  /// Copy with a different [status].
  Response withStatus(int status) => _copyWith(status: status);

  /// A copy with [body] instead of this response's.
  Response withBody(ResponseBody body) => _copyWith(body: body);

  /// Copy with a `Set-Cookie` header added (Laravel's `withCookie`), in
  /// the format Laravel writes. [maxAge] `null` makes a session cookie;
  /// the defaults are Laravel's (`path=/`, `httponly`, `samesite=lax`).
  /// The value is sent as is: Laravel's `EncryptCookies` is not applied.
  /// [partitioned] adds `Partitioned` (CHIPS), as Laravel's
  /// `SESSION_PARTITIONED_COOKIE`.
  Response withCookie(
    String name,
    String value, {
    Duration? maxAge,
    String path = '/',
    String? domain,
    bool secure = false,
    bool httpOnly = true,
    String? sameSite = 'lax',
    bool partitioned = false,
  }) {
    final copy = headers.copy()
      ..add(
        'set-cookie',
        formatSetCookie(
          name,
          value,
          maxAge: maxAge,
          path: path,
          domain: domain,
          secure: secure,
          httpOnly: httpOnly,
          sameSite: sameSite,
          partitioned: partitioned,
        ),
      );
    return _copyWith(headers: copy);
  }

  /// Copy that tells the client to delete the cookie [name] (Laravel's
  /// `withoutCookie` / `Cookie::forget`); [path] and [domain] must match
  /// the ones it was set with.
  Response withoutCookie(String name, {String path = '/', String? domain}) =>
      withCookie(name, '', path: path, domain: domain);

  /// Copy without a body (used for `HEAD`), keeping the advertised length.
  /// A stream is left alone: to cancel it would start its producer.
  Response withoutBody() {
    final length = switch (body) {
      BytesBody(:final bytes) => bytes.length,
      StreamBody(:final contentLength) => contentLength,
      EmptyBody() => contentLengthOverride,
    };
    return Response(
      status: status,
      headers: headers.copy(),
      body: switch (body) {
        StreamBody() when length == null || length < 0 =>
          const EmptyBody._unsized(),
        EmptyBody(_isUnsized: true) => body, // Taken away before.
        _ => const EmptyBody(),
      },
      contentLengthOverride: length,
      exception: exception,
    );
  }

  Response _copyWith({
    int? status,
    Headers? headers,
    Object? exception,
    ResponseBody? body,
  }) => Response(
    status: status ?? this.status,
    headers: headers ?? this.headers,
    body: body ?? this.body,
    contentLengthOverride: contentLengthOverride,
    webSocket: webSocket,
    webSocketCompression: webSocketCompression,
    webSocketMaxPayloadBytes: webSocketMaxPayloadBytes,
    webSocketMaxBufferedBytes: webSocketMaxBufferedBytes,
    webSocketSlowClientCode: webSocketSlowClientCode,
    webSocketDrainSpread: webSocketDrainSpread,
    webSocketAssembleTimeout: webSocketAssembleTimeout,
    webSocketControlFrameBurst: webSocketControlFrameBurst,
    webSocketControlFramesPerSecond: webSocketControlFramesPerSecond,
    exception: exception ?? this.exception,
  );

  /// Collects the body as bytes (consumes stream bodies).
  Future<List<int>> bodyBytes() async {
    switch (body) {
      case EmptyBody():
        return const <int>[];
      case BytesBody(:final bytes):
        return bytes;
      case StreamBody(:final stream):
        final builder = BytesBuilder(copy: false);
        await for (final chunk in stream) {
          builder.add(chunk);
        }
        return builder.takeBytes();
    }
  }

  /// Collects the body as a UTF-8 string.
  Future<String> bodyText() async => utf8.decode(await bodyBytes());

  /// Writes this response to a `dart:io` [HttpResponse] and closes it.
  ///
  /// [sinkZone] is the zone [out] belongs to, the one its server listens
  /// in, for a caller that runs in another error zone, as every request
  /// does. The end of the response is awaited in that zone and its outcome
  /// handed to the caller, which gets an end that failed (a stream that
  /// stops short of its declared length) as a throw. In Dart the error of
  /// a future goes to the listeners of its own error zone only.
  ///
  /// [head] says the request line's method is `HEAD`: `dart:io` then sends
  /// no body, and a streamed one is let go instead of being read to its
  /// end for nothing.
  Future<void> writeTo(
    HttpResponse out, {
    Zone? sinkZone,
    bool head = false,
  }) async {
    _writeHead(out);
    switch (body) {
      case _ when _endsWithHead(head):
        if (body case StreamBody(:final stream)) {
          _letGo(stream);
        }
        _noBody(out);
        // The headers go out as they are; a plain close would add
        // `Content-Length: 0`.
        late final Future<void> written;
        RequestFramingSocket.writeWhole(
          () => written = out.addStream(const Stream<List<int>>.empty()),
        );
        await written;
      case EmptyBody():
        out.contentLength = _declaredLength;
      case BytesBody(:final bytes):
        out.contentLength = bytes.length;
        if (bytes.length <= RequestFramingSocket.largestWhole) {
          RequestFramingSocket.writeWhole(() => out.add(bytes));
        } else {
          out.add(bytes);
        }
      case StreamBody(:final stream, :final contentLength):
        if (contentLength != null) {
          out.contentLength = contentLength;
        } else {
          // Chunked streams (server-sent events) go out as they come.
          out.bufferOutput = false;
        }
        if (head) {
          _letGo(stream);
        } else {
          await out.addStream(stream);
        }
    }
    if (sinkZone == null) {
      await out.close();
    } else {
      await sinkZone.run(() => SharedResult<void>(() => out.close())).value;
    }
  }

  /// The head of this response on [out] for a body the caller writes
  /// itself, to the socket it detaches from [out] (the engine, to a client
  /// that may still be sending): the status, the headers and the length
  /// are set by the rules of [writeTo], and the bytes to write returned
  /// (none for a [head] request). Only for a response held in memory.
  ///
  /// Throws a [StateError] for a streamed body, and for a length declared
  /// for no content, which [writeTo] cannot end either.
  @internal
  List<int> writeHeadTo(HttpResponse out, {required bool head}) {
    final body = this.body;
    if (body is StreamBody) {
      throw StateError('A streamed response is written by writeTo.');
    }
    _writeHead(out);
    if (_endsWithHead(head)) {
      _noBody(out);
      return const <int>[];
    }
    if (body is BytesBody) {
      out.contentLength = body.bytes.length;
      return head ? const <int>[] : body.bytes;
    }
    final declared = _declaredLength;
    if (declared > 0 && !head) {
      throw StateError('A length of $declared is declared for no content.');
    }
    out.contentLength = declared;
    return const <int>[];
  }

  /// [headers] without the length, for a transport: their lists were handed
  /// out, so what they hold now is checked again, or the bytes of a value are
  /// not its characters.
  Headers _checkedHeaders() {
    final checked = Headers();
    headers.forEachList((name, values) {
      if (name != 'content-length') {
        for (final value in values) {
          checked.add(name, Headers.wireValue(name, value));
        }
      }
    });
    return checked;
  }

  /// This response as a `ServerTransport` writes it, by the rules of
  /// [writeTo]: no body and no length for a status without one, the
  /// length of the bytes, of the stream when known, or the one declared
  /// for no content. A [head] answer keeps the length and lets go of a
  /// streamed body, which is not sent. [close] ends the connection after
  /// it.
  @internal
  ServerTransportResponse toTransport({
    required bool head,
    required bool close,
  }) {
    final Headers wireHeaders;
    if (headers.isPlain) {
      wireHeaders = isOwn && headers.valuesOfLower('content-length') == null
          ? headers
          : (headers.copy()..remove('content-length'));
    } else {
      wireHeaders = _checkedHeaders();
    }
    final body = this.body;
    if (_endsWithHead(head)) {
      if (body case StreamBody(:final stream)) {
        _letGo(stream);
      }
      return ServerTransportResponse(
        status: status,
        headers: wireHeaders,
        hasBody: false,
        close: close,
      );
    }
    return switch (body) {
      EmptyBody() => ServerTransportResponse(
        status: status,
        headers: wireHeaders,
        bytes: const <int>[],
        contentLength: _declaredLength,
        close: close,
      ),
      BytesBody(:final bytes) => ServerTransportResponse(
        status: status,
        headers: wireHeaders,
        bytes: head ? const <int>[] : bytes,
        contentLength: bytes.length,
        close: close,
      ),
      StreamBody(:final stream, :final contentLength) =>
        ServerTransportResponse(
          status: status,
          headers: wireHeaders,
          stream: head ? _letGoEmpty(stream) : stream,
          contentLength: contentLength,
          close: close,
        ),
    };
  }

  /// Lets go of [stream] ([_letGo]) and gives an empty one in its place.
  static Stream<List<int>> _letGoEmpty(Stream<List<int>> stream) {
    _letGo(stream);
    return const Stream<List<int>>.empty();
  }

  /// The length declared for no content ([contentLengthOverride]); a
  /// negative one declares none.
  int get _declaredLength {
    final declared = contentLengthOverride ?? 0;
    return declared < 0 ? 0 : declared;
  }

  /// Whether the status has a body. 1xx, 204 and 304 end with their
  /// headers, whatever body the response holds (RFC 9110 §15.2, §15.3.5,
  /// §15.4.5): none is sent and no length is declared. A 204 must not
  /// carry a length (§8.6); a 304 may carry the one of the 200, which
  /// `dart:io` does not send without a body, so it carries none.
  bool get _statusHasBody => status >= 200 && status != 204 && status != 304;

  /// Whether nothing follows the headers and they declare no length: by the
  /// status, or as the answer to a `HEAD` whose `GET` has a length that
  /// nobody knows.
  bool _endsWithHead(bool head) =>
      !_statusHasBody ||
      head &&
          switch (body) {
            EmptyBody(_isUnsized: final unsized) => unsized,
            StreamBody(:final contentLength) =>
              contentLength == null || contentLength < 0,
            BytesBody() => false,
          };

  /// The status and the headers, but for the length.
  void _writeHead(HttpResponse out) {
    out.statusCode = status;
    final isPlain = headers.isPlain;
    headers.forEachList((name, values) {
      if (name != 'content-length') {
        // Replace, never append: a value list inherited from the server's
        // default headers is shared with every other response. One `set`
        // validates the name once and replaces that list with the values.
        if (isPlain) {
          out.headers.set(name, values);
        } else {
          _setBytes(out.headers, name, [
            for (final value in values) Headers.wireValue(name, value),
          ]);
        }
      }
    });
  }

  static final RegExp _pastAscii = RegExp('[\x80-\xff]');

  /// Sets [name] to [values], a character a byte. `dart:io` refuses a value
  /// with a byte past ASCII, yet writes one that is in the list it keeps:
  /// it is given a stand-in, whose place in that list the value takes.
  static void _setBytes(HttpHeaders out, String name, List<String> values) {
    if (!values.any(_pastAscii.hasMatch)) {
      out.set(name, values);
      return;
    }
    out.set(name, [
      for (final value in values) value.replaceAll(_pastAscii, '?'),
    ]);
    final kept = out[name]!;
    // It keeps only the last of a header that may be there once.
    kept.setRange(0, kept.length, values, values.length - kept.length);
  }

  /// No length and no chunks declared, for an answer that is all head.
  static void _noBody(HttpResponse out) =>
      out.headers.chunkedTransferEncoding = false;

  /// Lets go of the source of this response's body, which another response
  /// takes the place of.
  @internal
  void letGoOfBody() {
    if (body case StreamBody(:final stream)) _letGo(stream);
  }

  /// Lets go of the source of a body that is not sent (a file, an
  /// upstream): it is listened to and cancelled at once. The response does
  /// not wait for it, and whatever its listening or its cancelling throws
  /// (a source read already, one that fails as it is cancelled) ends here.
  static void _letGo(Stream<List<int>> stream) {
    try {
      stream.listen(null, onError: (Object _) {}).cancel().ignore();
    } on Object {
      // Nothing to let go of.
    }
  }
}
