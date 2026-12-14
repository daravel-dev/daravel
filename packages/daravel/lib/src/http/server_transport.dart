import 'dart:async';
import 'dart:io';

import 'package:meta/meta.dart';

import 'headers.dart';
import 'server_engine.dart';

/// An HTTP/1.1 server other than `dart:io`'s that a [ServerEngine] can
/// serve through, chosen with `DARAVEL_ENGINE=<name>`
/// ([ServeOptions.engine]). Experimental (#762): the relic engine of
/// `package:daravel_relic_native` is the one there is, and this interface may
/// change in a minor release while it is.
///
/// A transport reads requests off the wire and writes the responses the
/// engine hands it; routing, middleware, the request scope, body limits,
/// header limits and the access log stay the engine's, so an application
/// sees the same [Request] and its client the same response as on
/// `dart:io` (the guide lists what differs on the wire).
///
/// Register it in every isolate that serves (an `ApplicationBuilder`
/// extension does that, since every worker isolate builds the
/// application), with [ServerTransport.register].
@experimental
abstract interface class ServerTransport {
  /// The name `DARAVEL_ENGINE` selects it by, such as `relic`. Not `io`,
  /// which is `dart:io`'s.
  String get name;

  /// Starts listening on [options] (`host`, `port`, `shared`,
  /// `idleTimeout`) and hands every request to [onExchange], in the zone
  /// this is called in.
  ///
  /// Throws [ServerTransportUnavailable] when it cannot serve in this
  /// process (no library for the platform, a CPU or C library it does not
  /// run on); the engine then logs a warning once and serves with
  /// `dart:io`. Anything else it throws (a port in use) fails the start,
  /// as on `dart:io`.
  Future<TransportListener> bind(
    ServeOptions options,
    void Function(TransportExchange exchange) onExchange,
  );

  static final Map<String, ServerTransport> _registered =
      <String, ServerTransport>{};

  /// Makes [transport] selectable by its [name] in this isolate. A second
  /// transport of the same name replaces the first.
  static void register(ServerTransport transport) {
    final name = transport.name;
    if (name.isEmpty || name == ServeOptions.ioEngine) {
      throw ArgumentError.value(name, 'name', 'is reserved');
    }
    _registered[name] = transport;
  }

  /// The transport registered as [name] in this isolate, or `null`.
  static ServerTransport? named(String name) => _registered[name];

  /// Forgets the transport registered as [name], for a test that
  /// registered one.
  @visibleForTesting
  static void unregister(String name) => _registered.remove(name);
}

/// Thrown by [ServerTransport.bind] when the transport cannot serve in
/// this process; the engine serves with `dart:io` instead.
@experimental
final class ServerTransportUnavailable implements Exception {
  /// Unavailable for [reason], which the engine's warning quotes.
  const ServerTransportUnavailable(this.reason);

  /// Why, in a sentence.
  final String reason;

  @override
  String toString() => 'ServerTransportUnavailable: $reason';
}

/// What a [ServerTransport] listens with.
@experimental
abstract interface class TransportListener {
  /// The address it listens on.
  InternetAddress get address;

  /// The port it listens on (the one bound for port 0).
  int get port;

  /// Accepts no new connection, closes the idle ones and completes once
  /// every request handed over has been answered and written.
  Future<void> close();

  /// Drops every connection at once, answered or not, and releases what
  /// the transport holds. Called after [close], also when [close] did not
  /// complete in time.
  Future<void> forceClose();
}

/// One request a [ServerTransport] read, and the way back for its
/// response.
@experimental
abstract interface class TransportExchange {
  /// The method as the request line spells it.
  String get method;

  /// The request target: as the request line holds it (origin form,
  /// `/path?query`), or the absolute URI the transport made of it and of
  /// `Host`, whose authority the engine then takes in place of `Host`.
  Uri get target;

  /// The request headers, names in lower case, each value as received.
  Headers get headers;

  /// The address of the peer.
  String get remoteAddress;

  /// `1.0` or `1.1`.
  String get protocolVersion;

  /// The whole body, when the transport read it before handing the
  /// request over; `null` when it streams ([bodyStream]).
  List<int>? get body;

  /// The body as it arrives, when [body] is `null`; `null` too for a
  /// request without a body.
  Stream<List<int>>? get bodyStream;

  /// Writes [response]. Completes once it was handed to the connection
  /// whole (a streamed body to its end), and fails when it could not be
  /// (its source failed, or the peer went away while it streamed).
  Future<void> respond(TransportResponse response);

  /// Drops the connection without an answer, or in the middle of one.
  void abort();
}

/// A response as it goes on the wire, by the rules the engine applies on
/// `dart:io` (`Response.writeTo`): the status, the headers but
/// `Content-Length`, and the body with its length.
@experimental
final class TransportResponse {
  /// A response; [contentLength] is declared when not `null`.
  const TransportResponse({
    required this.status,
    required this.headers,
    this.bytes,
    this.stream,
    this.contentLength,
    this.hasBody = true,
    this.close = false,
  });

  /// The status code.
  final int status;

  /// The headers, names in lower case, without `Content-Length`.
  final Headers headers;

  /// The body, when it is held in memory.
  final List<int>? bytes;

  /// The body, when it streams; chunked when [contentLength] is `null`.
  final Stream<List<int>>? stream;

  /// The length to declare: of [bytes], of [stream] when known, or the
  /// one a `HEAD` answer declares without a body.
  final int? contentLength;

  /// Whether the status allows a body: not for 1xx, 204 and 304, which
  /// end with their headers and declare no length.
  final bool hasBody;

  /// Whether the connection closes after this response (the engine is
  /// draining, or a request body is still arriving). It then carries
  /// `Connection: close`.
  final bool close;
}
