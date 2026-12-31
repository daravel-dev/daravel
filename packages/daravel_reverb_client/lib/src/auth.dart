import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import 'auth_support.dart';

/// How a private, encrypted or presence channel is authorized: Laravel's
/// `/broadcasting/auth` (or Daravel's), answered with `auth`, and for
/// presence `channel_data`, for encrypted channels `shared_secret`.
abstract interface class EchoAuth {
  /// POSTs `socket_id` and `channel_name` (a form, as Laravel Echo does) to
  /// [endpoint] with `Authorization: Bearer <token>` when [token] gives one.
  ///
  /// An authorization that takes longer than [timeout], the wait for [token]
  /// included, fails (status 0, `timeout`). Without a [client], one is made when first needed, used
  /// for every authorization and closed by `Echo.disconnect` and when the
  /// connection is lost; a request that fails before any answer began (a
  /// keep-alive socket the server closed) is then sent once more, within
  /// the same [timeout]. A [client] that is given is asked once and never
  /// closed.
  factory EchoAuth.bearer(
    FutureOr<String?> Function() token, {
    required String endpoint,
    Map<String, String> headers,
    http.Client? client,
    Duration timeout,
  }) = _HttpAuth;

  /// POSTs to [endpoint] with [headers] (a session cookie, say); [timeout]
  /// and the client as for [EchoAuth.bearer].
  factory EchoAuth.endpoint(
    String endpoint, {
    Map<String, String> headers,
    http.Client? client,
    Duration timeout,
  }) = _HttpAuth.plain;

  /// Asks [authorize], which answers the auth response's JSON map; it
  /// has no time limit but its own.
  factory EchoAuth.custom(
    FutureOr<Map<String, Object?>> Function(String socketId, String channel)
    authorize,
  ) = _CustomAuth;

  /// The auth response for [channel] of connection [socketId].
  Future<Map<String, Object?>> authorize(String socketId, String channel);
}

/// The auth endpoint refused or failed.
final class EchoAuthException implements Exception {
  /// Authorizing [channel] failed with [status] (0: no HTTP answer, as for
  /// a timeout or an [EchoAuth.custom] authorizer).
  const EchoAuthException(this.channel, this.status, [this.message = '']);

  /// The channel.
  final String channel;

  /// The HTTP status, or 0.
  final int status;

  /// More about it.
  final String message;

  @override
  String toString() =>
      'EchoAuthException: $channel ($status)${message.isEmpty ? '' : ': $message'}';
}

final class _HttpAuth implements EchoAuth, ClosableEchoAuth {
  _HttpAuth(
    FutureOr<String?> Function() token, {
    required this.endpoint,
    this.headers = const {},
    this.client,
    this.timeout = const Duration(seconds: 30),
  }) : _token = token;

  _HttpAuth.plain(
    this.endpoint, {
    this.headers = const {},
    this.client,
    this.timeout = const Duration(seconds: 30),
  }) : _token = null;

  final String endpoint;
  final Map<String, String> headers;
  final http.Client? client;
  final Duration timeout;
  final FutureOr<String?> Function()? _token;

  /// The client made here when none was given: kept for the next
  /// authorizations, closed by [close].
  http.Client? _own;

  /// The connections an authorization is on its way for, by socket id. One
  /// that is gone ([close]) leaves it, and its authorizations send nothing
  /// more; those that begin afterwards are for another connection with the
  /// same id. Other connections sharing this authorizer go on.
  final Map<String, _Connection> _connections = {};

  /// The clients made for a second request, each with the socket id it
  /// authorizes for, while that request is on its way.
  final Map<http.Client, String> _second = {};

  @override
  void close(String? socketId) {
    if (socketId != null) {
      _connections.remove(socketId)?.gone = true;
      _second.removeWhere((client, id) {
        if (id != socketId) {
          return false;
        }
        client.close();
        return true;
      });
    }
    _own?.close();
    _own = null;
  }

  /// [request] sent by [client] within [limit], or a [TimeoutException].
  /// Then it is aborted, or each one that gets no answer would keep a
  /// connection. A client of the application may not know that: a response
  /// that arrives after all has no reader, and would keep its socket and
  /// what the server still writes to it, so it is cancelled.
  static Future<http.StreamedResponse> _within(
    http.Client client,
    http.Request Function(Future<void> aborted) request,
    Duration limit,
  ) {
    final aborted = Completer<void>();
    final sending = client.send(request(aborted.future));
    return sending.timeout(
      limit,
      onTimeout: () {
        aborted.complete();
        sending
            .then((late) => late.stream.listen(null).cancel())
            .catchError((Object _) {})
            .ignore();
        throw TimeoutException(null);
      },
    );
  }

  /// The most bytes of an answer: far above any `channel_data`.
  static const int _longest = 1 << 20;

  /// [answered] with its whole body, or a [TimeoutException] when nothing
  /// is [left]. A body that takes longer, or is too long, is not read on.
  static Future<http.Response> _read(
    http.StreamedResponse answered,
    Duration Function() left,
    String channel,
  ) async {
    final chunks = StreamIterator(answered.stream);
    final body = BytesBuilder(copy: false);
    try {
      while (await chunks.moveNext().timeout(left())) {
        body.add(chunks.current);
        if (body.length > _longest) {
          throw EchoAuthException(
            channel,
            answered.statusCode,
            'longer than 1 MiB',
          );
        }
      }
    } finally {
      chunks.cancel().ignore();
    }
    return http.Response.bytes(
      body.takeBytes(),
      answered.statusCode,
      headers: answered.headers,
    );
  }

  @override
  Future<Map<String, Object?>> authorize(
    String socketId,
    String channel,
  ) async {
    final connection = _connections.putIfAbsent(socketId, _Connection.new);
    connection.asking++;
    try {
      return await _authorize(connection, socketId, channel);
    } finally {
      if (--connection.asking == 0 && !connection.gone) {
        _connections.remove(socketId);
      }
    }
  }

  Future<Map<String, Object?>> _authorize(
    _Connection connection,
    String socketId,
    String channel,
  ) async {
    // One deadline for the whole authorization, the token and a second
    // request included.
    final elapsed = Stopwatch()..start();
    Duration left() {
      final left = timeout - elapsed.elapsed;
      return left > Duration.zero ? left : Duration.zero;
    }

    final token = switch (_token?.call()) {
      // A token that comes later than that has no reader, nor has its error.
      final Future<String?> asked => await asked.timeout(
        left(),
        onTimeout: () => throw EchoAuthException(channel, 0, 'timeout'),
      ),
      final String? token => token,
    };
    if (connection.gone) {
      throw EchoAuthException(channel, 0, 'closed');
    }
    // A callback that was busy, not waiting, has met no timeout.
    if (left() == Duration.zero) {
      throw EchoAuthException(channel, 0, 'timeout');
    }
    final requestHeaders = {
      'accept': 'application/json',
      ...headers,
      if (token != null && token.isNotEmpty) 'authorization': 'Bearer $token',
    };
    final uri = Uri.parse(endpoint);
    http.Request request(Future<void> aborted) =>
        http.AbortableRequest('POST', uri, abortTrigger: aborted)
          ..headers.addAll(requestHeaders)
          ..bodyFields = {'socket_id': socketId, 'channel_name': channel};
    final http.Response response;
    http.Client? second;
    try {
      http.StreamedResponse answered;
      try {
        answered = await _within(
          client ?? (_own ??= http.Client()),
          request,
          left(),
        );
      } on http.ClientException {
        // No answer began: a pooled keep-alive socket closed by a draining
        // worker or proxy fails like this, and so does a request on the
        // shared client when [close] closes it for another connection.
        // Authorizing is idempotent, so the request is sent once more, on
        // a client made for it alone: the shared one stays as it is for
        // the requests still using it. A client the application gave is
        // not asked twice, and nothing is sent for a connection that is
        // gone.
        if (client != null || connection.gone) {
          rethrow;
        }
        if (left() == Duration.zero) {
          throw TimeoutException(null);
        }
        second = http.Client();
        _second[second] = socketId;
        answered = await _within(second, request, left());
      }
      // The endpoint answered: a body that fails from here on is an error,
      // not a reason to ask again.
      response = await _read(answered, left, channel);
    } on TimeoutException {
      throw EchoAuthException(channel, 0, 'timeout');
    } on EchoAuthException {
      rethrow;
    } on Object catch (error) {
      throw EchoAuthException(channel, 0, '$error');
    } finally {
      if (second != null) {
        _second.remove(second);
        second.close();
      }
    }
    final status = response.statusCode;
    if (status < 200 || status >= 300) {
      throw EchoAuthException(channel, status);
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(response.body);
    } on FormatException {
      // A login page, an empty body: the status alone said yes.
      throw EchoAuthException(channel, status, 'invalid json');
    }
    return checkedAuthorization(channel, decoded, status);
  }
}

/// A connection that authorizations are on their way for.
final class _Connection {
  /// How many.
  int asking = 0;

  /// Whether it is closed.
  bool gone = false;
}

final class _CustomAuth implements EchoAuth {
  _CustomAuth(this._authorize);

  final FutureOr<Map<String, Object?>> Function(String, String) _authorize;

  @override
  Future<Map<String, Object?>> authorize(
    String socketId,
    String channel,
  ) async =>
      checkedAuthorization(channel, await _authorize(socketId, channel), 0);
}
