import 'dart:async';
import 'dart:io' show InternetAddress, Socket;

import 'package:meta/meta.dart';

import '../foundation/env.dart';
import 'headers.dart';
import 'http_exceptions.dart';
import 'server_engine.dart';
import 'stop_census.dart';

/// An HTTP/1.1 server other than `dart:io`'s that a [ServerEngine] can
/// serve through, chosen with `DARAVEL_ENGINE=<name>`
/// ([ServeOptions.engine]). Experimental (#762): the native engine of
/// `package:daravel_native` is the one there is, and this interface
/// may change in a minor release while it is.
///
/// A transport reads requests off the wire and writes the responses the
/// engine hands it; routing, middleware, the request scope, body limits,
/// header limits and the access log stay the engine's, so an application
/// sees the same [Request] and its client the same response as on
/// `dart:io` (the guide lists what differs on the wire).
///
/// An application registers one under its name with
/// `ApplicationBuilder.withHttpEngine`; a package's builder extension
/// (`withNativeEngine()`) does that for it.
@experimental
abstract interface class ServerTransport {
  /// Starts listening on [options] (`host`, `port`, `shared`,
  /// `idleTimeout`) and hands every request to [onExchange], in the zone
  /// this is called in. Those it has read in one go it hands over one right
  /// after another, with no `await` in between: by that the engine knows what
  /// came together, and begins no more of it in one turn of the event loop
  /// than a turn should last.
  ///
  /// Throws [ServerTransportUnavailable] when it cannot serve in this
  /// process (no library for the platform, a CPU or C library it does not
  /// run on); the engine then logs a warning once and serves with
  /// `dart:io`. Anything else it throws (a port in use) fails the start,
  /// as on `dart:io`.
  Future<ServerTransportListener> bind(
    ServeOptions options,
    void Function(ServerTransportExchange exchange) onExchange,
  );

  /// What serves behind this transport, for `dartisan doctor`: reading it
  /// loads nothing.
  ServerTransportInfo get info;

  /// Why [bind] would throw [ServerTransportUnavailable] in this process,
  /// or `null` when it would not, found by loading what it needs without
  /// serving a request (`dartisan doctor`). Throws a `SocketException` when
  /// it tried that on the loopback address and could not bind there.
  Future<String?> unavailableReason();

  static final Map<String, ServerTransport Function(Env env)> _forTests =
      <String, ServerTransport Function(Env env)>{};

  /// Makes [factory] the engine [name] for every application in this
  /// isolate that registers none of that name itself: for a test suite
  /// that runs applications it does not build on another engine.
  /// Applications use `ApplicationBuilder.withHttpEngine`.
  @visibleForTesting
  static void registerForTests(
    String name,
    ServerTransport Function(Env env) factory,
  ) {
    checkName(name);
    _forTests[name] = factory;
  }

  /// Forgets what [registerForTests] registered as [name].
  @visibleForTesting
  static void unregisterForTests(String name) => _forTests.remove(name);

  /// The engine [registerForTests] registered as [name], or `null`.
  @internal
  static ServerTransport Function(Env env)? forTests(String name) =>
      _forTests[name];

  /// Throws an [ArgumentError] for a name an engine cannot have: empty,
  /// or `io`, which is `dart:io`'s.
  @internal
  static void checkName(String name) {
    if (name.trim().isEmpty || name != name.trim()) {
      throw ArgumentError.value(name, 'name', 'must be a word');
    }
    if (name == ServeOptions.ioEngine) {
      throw ArgumentError.value(name, 'name', 'is reserved for dart:io');
    }
  }
}

/// A [ServerTransport] that tells of a request before it reads it. When more
/// come than the server can begin, they wait for a turn, thousands of them in a
/// storm: with this one waits as the bytes it came in, and what these say is
/// made of them when it is needed.
@experimental
abstract interface class ServerTransportArrivals implements ServerTransport {
  /// As [bind], with each request handed to [onArrival] instead: in the same
  /// zone, and in the same order.
  Future<ServerTransportListener> bindArrivals(
    ServeOptions options,
    void Function(ServerTransportArrival arrival) onArrival,
  );
}

/// A request that came to a [ServerTransportArrivals], and was not read yet.
///
/// It is good only for the call that hands it over, and may be another request
/// after that. The server reads it within the call, or [keep]s it; if it
/// throws instead, the transport ends the connection.
@experimental
abstract interface class ServerTransportArrival {
  /// The method as the request line spells it.
  String get method;

  /// The path of the request line, if [ServerTransportExchange.target] will
  /// have it as it stands there. Null for a request that has to be read to know
  /// that (an absolute target, a `%` in the path), and for one that cannot wait
  /// as it came: its body streams, or its head is over a limit of the
  /// [ServeOptions], and would be kept only to be refused.
  String? get path;

  /// Has the request wait. Only for one with a [path].
  ServerTransportKept keep();

  /// Reads the request. Null for one that is none: the transport has answered
  /// that itself.
  ServerTransportExchange? read();
}

/// A request that waits as it came ([ServerTransportArrival.keep]).
@experimental
abstract interface class ServerTransportKept {
  /// Reads the request, once.
  ServerTransportExchange read();
}

/// What a [ServerTransport] is made of, as `dartisan doctor` names it: the
/// name of an engine says its role, not whose code reads the requests.
@experimental
final class ServerTransportInfo {
  /// The transport of [package], at [version], on the library of
  /// [backend].
  const ServerTransportInfo({
    required this.package,
    required this.version,
    required this.backend,
    required this.backendVersion,
    required this.platform,
    this.closesWithIsolate = false,
    this.note,
  });

  /// The package that registers the engine.
  final String package;

  /// The version of [package].
  final String version;

  /// The package whose code reads and writes the wire.
  final String backend;

  /// The versions of [backend] that [package] takes.
  final String backendVersion;

  /// The machine it would run on, such as `linux_x64, glibc 2.39`.
  final String platform;

  /// Whether an isolate that ends without closing its
  /// [ServerTransportListener] (an [OutOfMemoryError], a kill) takes its
  /// part of the server with it: its connections close, and it is handed
  /// no new one. The supervisor then replaces that isolate alone, as on
  /// `dart:io`. Where it is false (the default), the others share a server
  /// that goes on handing the lost one connections, so the whole process
  /// ends with exit code 1.
  final bool closesWithIsolate;

  /// Why [backend] serves, where the engine chose it and no setting did, in
  /// whole sentences: the server logs it once at its start, and
  /// `dartisan doctor` prints it. Null when there is nothing to say.
  final String? note;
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
abstract interface class ServerTransportListener {
  /// The address it listens on.
  InternetAddress get address;

  /// The port it listens on (the one bound for port 0).
  int get port;

  /// Accepts no new connection from the moment it is called, closes the
  /// idle ones and completes once every request handed over has been
  /// answered and written.
  Future<void> close();

  /// Drops every connection at once, answered or not, and releases what
  /// the transport holds. Called after [close], also when [close] did not
  /// complete in time.
  Future<void> forceClose();
}

/// A [ServerTransportListener] that knows its connections: what the engine
/// asks as it stops, for [ServerEngine.stopCensus]. Without this it says
/// `unknown` there, and so it does once a member here has thrown: that one is
/// asked no more, and the stop goes on.
@experimental
abstract interface class ServerTransportCounted
    implements ServerTransportListener {
  /// How many connections are open, the idle ones too; none that left HTTP
  /// ([ServerTransportUpgradable.detach]), and none once it was closed.
  int get connections;

  /// How many of its requests have no whole answer yet, and a client that
  /// waits for it.
  int get unanswered;

  /// Whether the client of [exchange] left before it had its answer.
  bool hasLeft(ServerTransportExchange exchange);

  /// The server begins to stop: what [stopCensus] tells is counted from now
  /// on.
  void stopBegins();

  /// The answer that comes next on [exchange] is the server's own `503`: its
  /// connection ends as [StopCensus.refused], and not as an answered one.
  void refuses(ServerTransportExchange exchange);

  /// How every connection has ended since [stopBegins], with those that are
  /// open; asked once [forceClose] has ended. `null` for a transport that does
  /// not follow each to its end: the engine then says what it knows from the
  /// other members, and `unknown` for the rest.
  StopCensus? stopCensus({
    required String engine,
    required Duration elapsed,
    required bool isTimedOut,
  });
}

/// One request a [ServerTransport] read, and the way back for its
/// response.
@experimental
abstract interface class ServerTransportExchange {
  /// The method as the request line spells it.
  String get method;

  /// The request target: as the request line holds it (origin form,
  /// `/path?query`), or the absolute URI the transport made of it and of
  /// `Host`, whose authority the engine then takes in place of `Host`.
  Uri get target;

  /// The request headers, names in lower case, each value as received.
  ///
  /// Throws an [HttpException] when the transport refuses the request
  /// before it is routed: the engine answers its status, logs it and
  /// closes the connection.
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
  ///
  /// The future is one of the zone of this call: made in another error zone,
  /// it would tell the request nothing of a failure, and that would never end.
  ///
  /// What is handed over whole within the call may give [written], which
  /// the engine does not wait for.
  Future<void> respond(ServerTransportResponse response);

  /// What [respond] completes with when there is nothing left to wait for.
  /// Of the root zone: a future keeps the zone it was made in, and that of
  /// the first request would keep the request.
  static final Future<void> written = Zone.root.run(Future<void>.value);

  /// Drops the connection without an answer, or in the middle of one.
  void abort();
}

/// A [ServerTransportExchange] whose connection can leave HTTP, as a
/// WebSocket's does. A request for one on a transport without this is
/// answered `501`.
@experimental
abstract interface class ServerTransportUpgradable
    implements ServerTransportExchange {
  /// Writes [head], the status line and the header fields of a `101`, and
  /// gives the connection away: the socket begins with what the client sent
  /// after its request. In place of [respond], for a request without a body.
  Socket detach(List<int> head);
}

/// A response as it goes on the wire, by the rules the engine applies on
/// `dart:io` (`Response.writeTo`): the status, the headers but
/// `Content-Length`, and the body with its length.
@experimental
final class ServerTransportResponse {
  /// A response; [contentLength] is declared when not `null`. One of
  /// [bytes] and [stream] at most.
  const ServerTransportResponse({
    required this.status,
    required this.headers,
    this.bytes,
    this.stream,
    this.contentLength,
    this.hasBody = true,
    this.close = false,
  }) : assert(
         bytes == null || stream == null,
         'A response body is bytes or a stream, not both',
       );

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
