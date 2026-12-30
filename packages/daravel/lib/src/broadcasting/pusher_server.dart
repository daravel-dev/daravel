import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:meta/meta.dart';

import '../foundation/clock.dart';
import '../foundation/detached.dart';
import '../foundation/glob.dart';
import '../foundation/shared_result.dart';
import '../foundation/untrusted_json.dart';
import '../http/request.dart';
import '../http/response.dart';
import '../server/broadcast.dart';
import '../server/coordinator.dart';
import '../server/coordinator_ops.dart';
import 'app_provider.dart';
import 'broadcast_config.dart';
import 'cluster.dart';
import 'pusher_observer.dart';
import 'pusher_signature.dart';

/// A Pusher protocol server (version 7), as Laravel Reverb is: Laravel
/// Echo and pusher-js connect to `/app/{key}`, and Laravel (or anything
/// with a Pusher HTTP client) publishes through `/apps/{id}/events`.
///
/// Messages reach the connections of every worker isolate through the
/// [Broadcaster]; who is on which channel, and a presence channel's
/// members, live in the coordinator (`ChannelMembershipService`). With
/// several servers (`REVERB_SCALING_ENABLED`), [state] and [relay] share
/// both through the database instead.
final class PusherServer {
  /// A Pusher-protocol WebSocket server (Reverb's) inside the application.
  PusherServer(
    this.config,
    this._broadcaster,
    CoordinatorChannel coordinator, {
    ChannelState? state,
    this.relay,
    this.onError,
    this.onRejected,
    BroadcastAppProvider? apps,
    this.observer = const PusherObserver(),
  }) : _coordinator = coordinator,
       _state = state ?? _CoordinatorChannelState(coordinator),
       apps = apps ?? SingleAppProvider.fromConfig(config);

  final CoordinatorChannel _coordinator;

  /// Told about connections, subscriptions, messages, fan-out and
  /// refusals, per application (metrics, Pulse, the dashboard).
  final PusherObserver observer;

  /// The application id of [topic] ([topicOf]).
  String appOf(String topic) {
    final colon = topic.indexOf(':');
    return colon < 0 ? config.appId : topic.substring(0, colon);
  }

  void _rejected(String reason, BroadcastApp app) {
    onRejected?.call(reason);
    observer.rejected(app.id, reason);
  }

  /// The applications served (`withBroadcasting(apps:)`); by default the
  /// one of the `REVERB_APP_*` settings.
  final BroadcastAppProvider apps;

  /// Where [app]'s [channel] lives in the broadcaster, the coordinator and
  /// the relay: the channel itself for the settings' application
  /// (`REVERB_APP_ID`), so a single-app server and its state are as
  /// before, and `<app id>:<channel>` for any other, which no Pusher
  /// channel name can be (`:` is not allowed in one).
  String topicOf(BroadcastApp? app, String channel) =>
      app == null || app.id == config.appId ? channel : '${app.id}:$channel';

  /// The channel name a client sees for [topic] ([topicOf]).
  static String channelOf(String topic) {
    final colon = topic.indexOf(':');
    return colon < 0 ? topic : topic.substring(colon + 1);
  }

  /// Told about failures no client can be told about: a channel left on
  /// close whose `leave` failed twice, a relay that would not start.
  final void Function(String message, Object error)? onError;

  /// Told when a connection, message or subscription is refused, with why:
  /// `connection_quota` (4004), `rate_limit` (4301, `rate_limiting`),
  /// `client_event_rate` (4301, client events per second),
  /// `channel_limit` (4300), `presence_limit` (4300, a full presence
  /// channel) or `presence_user` (4300, a presence member's `user_id` or
  /// `user_info` past its limit); the `reverb_rejected_total` metric.
  final void Function(String reason)? onRejected;

  /// The broadcasting settings.
  final BroadcastConfig config;
  final Broadcaster _broadcaster;
  final ChannelState _state;

  /// Carries frames to the other servers, and theirs to this one.
  final BroadcastRelay? relay;

  /// Compares what the clients on presence channels were told with the state
  /// the servers share. Null for one server, whose coordinator tells them as it
  /// changes the list, and when [BroadcastConfig.scalingReconcile] is zero.
  late final _Comparisons? _comparisons =
      relay == null ||
          _state is _CoordinatorChannelState ||
          config.scalingReconcile <= Duration.zero
      ? null
      : _Comparisons(this, config.scalingReconcile);

  /// The relay that says it was away, listened to.
  StreamSubscription<void>? _resumed;

  /// Starts reading the other servers' frames (once, at the first client).
  /// Shared by the connections that arrive meanwhile, each in a zone of
  /// its own: a [SharedResult], so a relay that fails to start reaches
  /// every one of them, not only the first. Cleared when the start fails,
  /// so a later client tries again.
  SharedResult<void>? _relaying;

  /// How long the start of [_relaying] takes by now.
  final Stopwatch _relayStarting = Stopwatch();

  /// When the relay last failed to start (wall clock: a pause between
  /// tries, not domain time).
  DateTime? _relayFailedAt;

  /// After a failed relay start, clients are refused (4100) without a new
  /// try for this long, so a flood of connections does not hammer a Redis
  /// or a database that is down. One second; tests shorten it.
  @visibleForTesting
  Duration relayRetryPause = const Duration(seconds: 1);

  /// How long a subscription to a presence channel waits for a relay that is
  /// away ([ReconnectingRelay.away]): as long as its longest pause between two
  /// tries. Then it goes on, and [_Comparisons] mends what it misses.
  @visibleForTesting
  Duration relayWait = const Duration(seconds: 5);

  /// Whether nothing comes through the relay now.
  bool get _relayAway => switch (relay) {
    null => true,
    ReconnectingRelay(:final away) => away,
    _ => false,
  };

  /// The wait for a relay that is away, which every subscription shares: one
  /// that comes when it is over goes on at once.
  Future<void>? _waiting;

  /// Completes when the relay is not away, or was waited for as long as
  /// [relayWait].
  Future<void> _relayBack() async {
    final relay = this.relay;
    if (relay is ReconnectingRelay && relay.away) {
      await (_waiting ??= relay.resumed.first
          .then<void>((_) {}, onError: (Object _) {}) // it was closed
          .whenComplete(() => _waiting = null)
          .timeout(relayWait, onTimeout: () {}));
    }
  }

  /// Completes when what the other servers had sent by now has arrived, with
  /// the database, where that takes until its next read: the last event of a
  /// cache channel is known before it, and older ones came after it, then it
  /// once more. So they do still when it takes over a second, or when that
  /// event was kept and is not sent yet: the two are not one step.
  Future<void> _relayCaughtUp() async {
    if (relay case final DatabaseBroadcastRelay relay) {
      await relay.caughtUp();
    }
  }

  /// The relay start to wait on: the one in progress or done, a new one,
  /// or null while the pause after a failed start lasts.
  SharedResult<void>? _relayStart(BroadcastRelay relay) {
    final running = _relaying;
    if (running != null) {
      return running;
    }
    final failedAt = _relayFailedAt;
    if (failedAt != null &&
        DateTime.now().difference(failedAt) < relayRetryPause) {
      return null;
    }
    _relayStarting
      ..reset()
      ..start();
    return _relaying = SharedResult(() async {
      try {
        // Detached: the relay's loop (reads, LISTEN, heartbeats) outlives
        // the connection whose request starts it (Review #149). It stops
        // with close(), at the application's shutdown.
        await runDetachedAsync(() async {
          await relay.start(_broadcaster.deliverLocally);
          _comparisons?.zone = Zone.current;
          if (relay is ReconnectingRelay) {
            _resumed = relay.resumed.listen((_) => _comparisons?.hurry());
          }
        }, name: 'broadcast relay').value;
        _relayFailedAt = null;
      } on Object {
        // Not kept: a client after the pause starts it again.
        _relayFailedAt = DateTime.now();
        _relaying = null;
        rethrow;
      }
    });
  }

  /// How long a subscription may take before its client is given up on
  /// (closed with 4100, over capacity): the shared state waits for a lock,
  /// or hangs. As long as a statement may run by default
  /// (`DB_QUERY_TIMEOUT`), and before a client that hears nothing gives up
  /// itself. Tests shorten it.
  @visibleForTesting
  Duration subscriptionLimit = const Duration(seconds: 30);

  /// The connections being served, each until it has left its channels, and
  /// what a connection that ended left to do ([_outlives]).
  final Set<Future<void>> _serving = {};

  /// [work] of a connection that ends without waiting for it (the shared
  /// state does not answer): a [close] waits for it as for a connection.
  void _outlives(Future<void> work) {
    _serving.add(work);
    unawaited(work.whenComplete(() => _serving.remove(work)));
  }

  /// Completes once a connection could not leave a channel, its retry
  /// neither, while a [close] waits. One for every [close].
  Completer<void>? _leaveFailed;

  /// How long the retry of a leave has while a [close] waits: a state that
  /// answers does so sooner, and one that hangs would hold the stop for
  /// another of its timeouts.
  static const Duration _retryWithin = Duration(milliseconds: 250);

  /// Ends when nothing is served: a connection that ends may leave work
  /// that outlives it.
  Future<void> _served() async {
    while (_serving.isNotEmpty) {
      await Future.wait([..._serving]);
    }
  }

  void _endWait() {
    if (_leaveFailed case final failed? when !failed.isCompleted) {
      failed.complete();
    }
  }

  /// Stops relaying (application shutdown).
  ///
  /// It tells no connection to go. With [within], the connections still open
  /// have that long to leave their channels first, for which the others get
  /// `member_removed`: for a server that has told each to go, before what
  /// holds the channels' state closes (Redis, the database, a worker's
  /// channel to the coordinator). In a server that keeps the state itself
  /// there is nobody left to tell, and no wait. The wait also ends once a
  /// connection could not leave and its retry failed or hangs: with a Redis
  /// that is down nobody can. Without [within] nobody is waited for.
  Future<void> close({Duration within = Duration.zero}) async {
    _comparisons?.stop();
    unawaited(_resumed?.cancel());
    if (within > Duration.zero &&
        (relay != null || _coordinator.isRemote) &&
        _serving.isNotEmpty) {
      final failed = _leaveFailed ??= Completer<void>();
      await Future.any([_served(), failed.future])
          .timeout(within, onTimeout: () => null);
    }
    await relay?.close();
  }

  /// The close code of a client too slow to read what it is sent (Pusher's
  /// 4100, "over capacity": reconnect after a backoff).
  static const int slowClientCode = 4100;

  static final Random _random = Random.secure();

  /// Publishes [event] with [data] (a string, sent as it is, or anything
  /// else as JSON) to [channels] of [app] (the settings' application by
  /// default), except to the connection [exceptSocket].
  Future<void> publish(
    String event,
    List<String> channels,
    Object? data, {
    String? exceptSocket,
    BroadcastApp? app,
  }) async {
    final failed = await publishEach(
      event,
      channels,
      data,
      exceptSocket: exceptSocket,
      app: app,
    );
    if (failed.firstOrNull case (channel: _, :final error, :final stackTrace)) {
      Error.throwWithStackTrace(error, stackTrace);
    }
  }

  /// [publish], with the channels it failed on, and why, in place of an
  /// error: the clients of the others have the event.
  @internal
  Future<List<({String channel, Object error, StackTrace stackTrace})>>
  publishEach(
    String event,
    List<String> channels,
    Object? data, {
    String? exceptSocket,
    BroadcastApp? app,
  }) async {
    for (final channel in channels) {
      if (_scopedName(channel)) {
        throw ArgumentError.value(
          channel,
          'channels',
          'a channel name cannot contain ":"',
        );
      }
    }
    final text = data is String ? data : jsonEncode(data);
    final failed = <({String channel, Object error, StackTrace stackTrace})>[];
    Future<void> send(String channel) async {
      try {
        await _send(topicOf(app, channel), {
          'event': event,
          'channel': channel,
          'data': text,
        }, exceptSocket);
      } on Object catch (error, stackTrace) {
        failed.add((channel: channel, error: error, stackTrace: stackTrace));
      }
    }

    // Channels at once: each is its own round trip, and only the order
    // within a channel matters.
    await Future.wait([for (final channel in channels) send(channel)]);
    return failed;
  }

  /// One frame, encoded once, to every connection on [topic] ([topicOf])
  /// but [except]: `<socket id>\n<frame>`. A cache channel also keeps it
  /// for the next subscribers, unless [internal] (member_added and
  /// _removed). When it is [relayed] the other servers have it already.
  Future<void> _send(
    String topic,
    Map<String, Object?> frame,
    String? except, {
    bool internal = false,
    bool relayed = false,
  }) async {
    final text = jsonEncode(frame);
    if (!internal && isCacheChannel(channelOf(topic))) {
      await _call(CacheFrame(channel: topic, frame: text));
    }
    final envelope = '${except ?? ''}\n$text';
    final watch = Stopwatch()..start();
    await _broadcaster.publish(topic, envelope);
    if (!relayed) {
      await relay?.send(topic, envelope);
    }
    observer.published(appOf(topic), watch.elapsed);
  }

  /// The last envelope read.
  _Frame? _lastFrame;

  /// The frame in [envelope], or null for anything else on the topic, which
  /// is not for clients.
  ///
  /// The broadcaster hands one publish to every connection of this isolate
  /// as the same string, one connection after the other: it is taken apart
  /// (and on a presence channel decoded) for the first and kept for the
  /// rest. A string that is not the last one is only read again.
  _Frame? _read(String envelope) {
    final last = _lastFrame;
    if (last != null && identical(last.envelope, envelope)) {
      return last;
    }
    final newline = envelope.indexOf('\n');
    return newline < 0 ? null : _lastFrame = _Frame(this, envelope, newline);
  }

  /// The frames decoded to look for a member event: one a publish on a
  /// presence channel, not one a connection.
  @visibleForTesting
  int framesDecoded = 0;

  /// Pusher's channel name rule: at most 164 characters of `A-Z a-z 0-9`
  /// and `_ - = @ , . ;` (prefixes included).
  static bool isValidChannelName(String channel) =>
      channel.length <= 164 && _channelName.hasMatch(channel);

  static final RegExp _channelName = RegExp(r'^[A-Za-z0-9_=@,.;-]+$');

  /// A name with `:`, which [topicOf] reserves for the channels of other
  /// applications: refused even when channel names are not validated, so
  /// no client reaches another application's channel.
  static bool _scopedName(String channel) => channel.contains(':');

  /// `cache-…`, `private-cache-…` and `presence-cache-…` channels.
  static bool isCacheChannel(String channel) =>
      channel.startsWith('cache-') ||
      channel.startsWith('private-cache-') ||
      channel.startsWith('presence-cache-');

  /// The connections of this isolate.
  final Set<_Connection> _connections = {};

  /// The topic on which every isolate of every server is told whose
  /// connections to close. No client reaches it: a channel name has no `:`.
  static const String _terminations = ':terminate';

  SharedResult<void>? _listening;

  /// Listens to [_terminations], once, from the first presence member of
  /// this isolate on. Detached, as it outlives the connection that starts it.
  Future<void> _listen() => (_listening ??= SharedResult(() async {
    try {
      await runDetachedAsync(() async {
        final orders = await _broadcaster.subscribe(_terminations);
        orders.messages.listen((message) {
          if (jsonDecode(message) case [final String app, final String user]) {
            for (final connection in [..._connections]) {
              connection.terminate(app, user);
            }
          }
        });
      }, name: 'broadcast terminations').value;
    } on Object {
      _listening = null; // the next member tries again
      rethrow;
    }
  })).value;

  Future<Object?> _call(ChannelsOp call) =>
      _state.call(call.name, call.toArgs());

  // ---------------------------------------------------------------------
  // WebSocket connections (`/app/{key}`).

  /// Serves one client connection until it closes. [lookup] finds the
  /// application with [appKey] in the place of [apps], for a caller that has
  /// asked already: null is an unknown key, and what it throws refuses the
  /// connection as a failure of [apps] does.
  Future<void> connect(
    WebSocket socket,
    Request request,
    String appKey, {
    FutureOr<BroadcastApp?> Function()? lookup,
  }) async {
    final ended = Completer<void>();
    _serving.add(ended.future);
    try {
      await _connect(socket, request, lookup ?? () => apps.byKey(appKey));
    } finally {
      _serving.remove(ended.future);
      ended.complete();
    }
  }

  Future<void> _connect(
    WebSocket socket,
    Request request,
    FutureOr<BroadcastApp?> Function() lookup,
  ) async {
    final BroadcastApp? app;
    try {
      app = await lookup();
    } on BroadcastAppRefused {
      // Its settings are refused (a `reverb_apps` row that cannot work):
      // the provider reported it. 4100, so the client comes back after a
      // backoff once the row is corrected; it costs no query meanwhile.
      socket.add(_error(4100, _refusedApp));
      await socket.close(4100, 'Application unavailable');
      return;
    }
    if (app == null) {
      socket.add(_error(4001, 'Application does not exist'));
      await socket.close();
      return;
    }
    final id =
        '${_random.nextInt(1000000000) + 1}.${_random.nextInt(1000000000) + 1}';
    // Reverb checks the quota first, before the origin.
    if (app.maxConnections > 0) {
      if (!await _open(id, app)) {
        _rejected('connection_quota', app);
        socket.add(_error(4004, 'Application is over connection quota'));
        await socket.close();
        return;
      }
      try {
        await _serve(socket, request, id, app);
      } finally {
        await _close(id);
      }
      return;
    }
    await _serve(socket, request, id, app);
  }

  /// Counts connection [id] against [app]'s quota in the coordinator, every
  /// worker isolate together; true when it fits. A coordinator that fails
  /// lets the connection in (and is reported): a quota is a guard, not a
  /// reason to refuse every client.
  Future<bool> _open(String id, BroadcastApp app) async {
    try {
      final call = OpenConnection(
        socket: id,
        max: app.maxConnections,
        app: app.id,
        worker: Isolate.current.debugName,
      );
      return await _coordinator.call(_channels, call.name, call.toArgs()) !=
          false;
    } on Object catch (error) {
      onError?.call('Connection quota could not be checked', error);
      return true;
    }
  }

  Future<void> _close(String id) async {
    try {
      final call = CloseConnection(id);
      await _coordinator.call(_channels, call.name, call.toArgs());
    } on Object catch (error) {
      onError?.call('Connection $id could not leave the quota', error);
    }
  }

  Future<void> _serve(
    WebSocket socket,
    Request request,
    String id,
    BroadcastApp app,
  ) async {
    if (!_originAllowed(app, request.header('origin'))) {
      socket.add(_error(4009, 'Origin not allowed'));
      await socket.close();
      return;
    }
    final relay = this.relay;
    if (relay != null) {
      final relaying = _relayStart(relay);
      Object? failure;
      if (relaying == null) {
        failure = 'paused after a failed start';
      } else {
        try {
          // As long as a subscription may take, from when it began: a start
          // that hangs refuses the clients, and one that ends after all
          // serves the next. No second start beside it: two would hand out
          // each frame twice.
          final left = subscriptionLimit - _relayStarting.elapsed;
          await relaying.value.timeout(left.isNegative ? Duration.zero : left);
        } on Object catch (error) {
          failure = error;
          onError?.call('Broadcast relay did not start', error);
        }
      }
      if (failure != null) {
        socket.add(_error(4100, 'Over capacity'));
        await socket.close(4100, 'Over capacity');
        return;
      }
    }
    final connection = _Connection(this, socket, id, app);
    observer.connectionOpened(app.id);
    socket.pingInterval = Duration(seconds: app.activityTimeout);
    connection.send(
      jsonEncode({
        'event': 'pusher:connection_established',
        'data': jsonEncode({
          'socket_id': connection.id,
          'activity_timeout': app.activityTimeout,
        }),
      }),
    );
    _connections.add(connection);
    try {
      await connection.run();
    } finally {
      _connections.remove(connection);
      try {
        await connection.close();
      } finally {
        observer.connectionClosed(app.id);
      }
    }
  }

  static bool _originAllowed(BroadcastApp app, String? origin) {
    if (app.allowedOrigins.contains('*')) {
      return true;
    }
    final uri = origin == null ? null : Uri.tryParse(origin);
    if (uri == null || uri.host.isEmpty) {
      return false;
    }
    return app.allowedOrigins.any((pattern) {
      final withPort = _originPort.firstMatch(pattern);
      if (withPort != null && int.parse(withPort[3]!) != uri.port) {
        return false;
      }
      // Linear: the host comes from the handshake's Origin header.
      return globMatches(
        withPort == null ? pattern : withPort[1] ?? withPort[2]!,
        uri.host,
        caseSensitive: false,
      );
    });
  }

  /// An allowed origin with a port: `app.example.com:8443`, `[::1]:3000`.
  static final RegExp _originPort = RegExp(
    r'^(?:\[([^\]]*)\]|([^:]*)):([0-9]{1,5})$',
  );

  static String _error(int code, String message) => jsonEncode({
    'event': 'pusher:error',
    'data': jsonEncode({'code': code, 'message': message}),
  });

  /// What a client (closed with 4100) or a caller of the HTTP API (403) is
  /// told about an application whose settings the [apps] provider refuses
  /// ([BroadcastAppRefused]).
  static const String _refusedApp =
      'Application unavailable: its settings are refused (see the server log)';

  // ---------------------------------------------------------------------
  // The HTTP API (`/apps/{id}/...`), signed with the app secret.

  /// The application [appId] names, when [request] is signed with its
  /// secret; otherwise the refusal to answer with.
  Future<(BroadcastApp?, Response?)> _verify(
    Request request,
    String appId,
  ) async {
    final BroadcastApp? app;
    try {
      app = await apps.byId(appId);
    } on BroadcastAppRefused {
      return (null, Response.json({'message': _refusedApp}, status: 403));
    }
    if (app == null) {
      return (
        null,
        Response.json({
          'message': 'No matching application for ID [$appId].',
        }, status: 404),
      );
    }
    final body = utf8.decode(await request.bytes(), allowMalformed: true);
    if (!PusherSignature.verifyRequest(
      secret: app.secret,
      method: request.method,
      path: request.path,
      query: request.query,
      body: body,
    )) {
      return (
        null,
        Response.json({
          'message': 'Authentication signature invalid.',
        }, status: 401),
      );
    }
    return (app, null);
  }

  Future<Map<String, Object?>?> _json(Request request) async {
    try {
      final decoded = decodeUntrustedJson(await request.bytes());
      return decoded is Map<String, Object?> ? decoded : null;
    } on FormatException {
      return null;
    }
  }

  /// `POST /apps/{id}/events`: `{"name", "data", "channels" | "channel",
  /// "socket_id"?, "info"?}`, as Pusher's HTTP clients send it. With `info`
  /// (`user_count,subscription_count`) the answer has the counts of each
  /// channel.
  Future<Response> events(Request request, String appId) async {
    final (app, refused) = await _verify(request, appId);
    if (refused != null) {
      return refused;
    }
    final body = await _json(request);
    final name = body?['name'];
    final data = body?['data'];
    final channels = switch (body?['channels'] ?? body?['channel']) {
      final String channel => [channel],
      // Another value is no channel's name: `null` as a text is one.
      final List<Object?> list when list.every((name) => name is String) =>
        list.cast<String>(),
      _ => null,
    };
    if (name is! String ||
        data is! String ||
        channels == null ||
        channels.isEmpty) {
      return _invalid('name, data and channels (or channel) are required.');
    }
    if (channels.any(_scopedName)) {
      return _invalid('Channel names cannot contain ":".');
    }
    // A number here was a TypeError, answered 500; a newline split the
    // envelope.
    final socketId = body?['socket_id'];
    if (!_socketIdOrNone(socketId)) {
      return _invalid('socket_id must be a socket id such as "123.456".');
    }
    final info = body?['info'];
    if (info is! String?) {
      return _invalid('info must be a text such as "user_count".');
    }
    await publish(
      name,
      channels,
      data,
      exceptSocket: socketId as String?,
      app: app,
    );
    if (info == null) {
      return Response.json(<String, Object?>{});
    }
    final described = await _describe(app, channels);
    return Response.json({
      'channels': {
        for (final MapEntry(key: channel, :value) in described.entries)
          channel: _counts(channel, value, info),
      },
    });
  }

  /// Each of [channels] as the shared state describes it, read once and one
  /// after the other: the event is out, so the answer must not fail because
  /// many lists of members came at once.
  Future<Map<String, Map<Object?, Object?>>> _describe(
    BroadcastApp? app,
    Iterable<String> channels,
  ) async {
    final described = <String, Map<Object?, Object?>>{};
    for (final channel in channels) {
      described[channel] ??=
          (await _call(DescribeChannel(topicOf(app, channel))))! as Map;
    }
    return described;
  }

  /// The counts of [channel] that [info] names (`user_count` of a presence
  /// channel, `subscription_count`), as [channel] of the HTTP API gives them.
  static Map<String, Object?> _counts(
    String channel,
    Map<Object?, Object?> described,
    String info,
  ) {
    final wanted = info.split(',');
    return {
      if (wanted.contains('subscription_count'))
        'subscription_count': described['subscription_count'],
      if (wanted.contains('user_count') && channel.startsWith('presence-'))
        'user_count': described['user_count'],
    };
  }

  /// `POST /apps/{id}/batch_events`: `{"batch": [{"name", "data",
  /// "channel", "socket_id"?, "info"?}, ...]}`. When an item has `info`, the
  /// answer has the counts of each item's channel, `{}` for one without.
  Future<Response> batchEvents(Request request, String appId) async {
    final (app, refused) = await _verify(request, appId);
    if (refused != null) {
      return refused;
    }
    final batch = (await _json(request))?['batch'];
    if (batch is! List<Object?> ||
        batch.any(
          (item) =>
              item is! Map<String, Object?> ||
              item['name'] is! String ||
              item['data'] is! String ||
              item['channel'] is! String ||
              _scopedName(item['channel']! as String) ||
              !_socketIdOrNone(item['socket_id']) ||
              item['info'] is! String?,
        )) {
      return _invalid(
        'Each batch item needs name, data and a channel without ":" '
        '(and socket_id, when given, a socket id such as "123.456", and '
        'info, when given, a text such as "user_count").',
      );
    }
    final items = batch.cast<Map<String, Object?>>();
    for (final item in items) {
      await publish(
        item['name']! as String,
        [item['channel']! as String],
        item['data'],
        exceptSocket: item['socket_id'] as String?,
        app: app,
      );
    }
    if (items.every((item) => item['info'] == null)) {
      return Response.json({'batch': <String, Object?>{}});
    }
    final described = await _describe(app, [
      for (final item in items)
        if (item['info'] != null) item['channel']! as String,
    ]);
    return Response.json({
      'batch': [
        for (final item in items)
          if (item case {
            'channel': final String channel,
            'info': final String info,
          })
            _counts(channel, described[channel]!, info)
          else
            const <String, Object?>{},
      ],
    });
  }

  /// `GET /apps/{id}/channels?filter_by_prefix=&info=user_count,subscription_count`.
  Future<Response> channels(Request request, String appId) async {
    final (app, refused) = await _verify(request, appId);
    if (refused != null) {
      return refused;
    }
    final prefix = request.query['filter_by_prefix'] ?? '';
    final wanted = (request.query['info'] ?? '').split(',');
    final scoped = topicOf(app, prefix);
    final counts =
        (await _call(ListChannels(scoped)))! as Map<Object?, Object?>;
    final out = <String, Object?>{};
    for (final topic in counts.keys.cast<String>()) {
      // The settings' application owns the unscoped topics only.
      if (topicOf(app, channelOf(topic)) != topic) {
        continue;
      }
      final name = channelOf(topic);
      out[name] = <String, Object?>{
        if (wanted.contains('subscription_count'))
          'subscription_count': counts[topic],
        if (wanted.contains('user_count') && name.startsWith('presence-'))
          'user_count':
              ((await _call(DescribeChannel(topic)))! as Map)['user_count'],
      };
    }
    return Response.json({'channels': out});
  }

  /// `GET /apps/{id}/channels/{channel}?info=user_count,subscription_count`.
  Future<Response> channel(Request request, String appId, String name) async {
    final (app, refused) = await _verify(request, appId);
    if (refused != null) {
      return refused;
    }
    if (_scopedName(name)) {
      return _invalid('Channel names cannot contain ":".');
    }
    final info = (await _call(DescribeChannel(topicOf(app, name))))! as Map;
    return Response.json({
      'occupied': info['occupied'],
      ..._counts(name, info, request.query['info'] ?? ''),
    });
  }

  /// `GET /apps/{id}/connections`: how many connections are subscribed to a
  /// channel of the application, on every server, as Reverb counts them.
  Future<Response> connections(Request request, String appId) async {
    final (app, refused) = await _verify(request, appId);
    if (refused != null) {
      return refused;
    }
    final own = app!.id == config.appId;
    return Response.json({
      'connections': await _call(CountConnections(app: own ? '' : app.id)),
    });
  }

  /// `GET /apps/{id}/channels/{channel}/users` (presence channels).
  Future<Response> users(Request request, String appId, String name) async {
    final (app, refused) = await _verify(request, appId);
    if (refused != null) {
      return refused;
    }
    if (!name.startsWith('presence-') || _scopedName(name)) {
      return _invalid('Only presence channels have users.');
    }
    final ids = (await _call(ListUsers(topicOf(app, name))))! as List;
    return Response.json({
      'users': [
        for (final id in ids) {'id': id},
      ],
    });
  }

  /// `POST /apps/{id}/users/{userId}/terminate_connections`: closes the
  /// connections that are on a presence channel as [userId], on every server.
  /// The close has no code, as Reverb's, so a Pusher client connects again and
  /// asks for its channels anew: refuse the user there first.
  Future<Response> terminateConnections(
    Request request,
    String appId,
    String userId,
  ) async {
    final (app, refused) = await _verify(request, appId);
    if (refused != null) {
      return refused;
    }
    final order = jsonEncode([app!.id, userId]);
    await _broadcaster.publish(_terminations, order);
    await relay?.send(_terminations, order);
    return Response.json(<String, Object?>{});
  }

  static Response _invalid(String message) =>
      Response.json({'message': message}, status: 422);

  /// Null, or a socket id as Pusher writes them (`\d+\.\d+`).
  static bool _socketIdOrNone(Object? value) =>
      value == null || (value is String && _socketId.hasMatch(value));

  static final RegExp _socketId = RegExp(r'^\d+\.\d+$');
}

/// Compares, now and then, what the clients on the presence channels of this
/// isolate were told with who is there, and tells them the difference: between
/// servers a message can be lost, or overtake another one.
///
/// It is two steps, a read of the state for a few channels and the comparison.
/// What happens between them is newer than the read, so it counts: the users a
/// message was about and the clients who subscribed are left to the next time.
/// The orders of steps are those of `test_models/broadcasting/Reconcile.tla`.
final class _Comparisons {
  _Comparisons(this._server, this._every);

  final PusherServer _server;

  /// How often each channel is read.
  final Duration _every;

  /// In how many steps the channels are gone through in that time.
  static const int _steps = 30;

  /// The most channels of one read.
  static const int _most = 100;

  /// The most members of one read, but for a channel that has more, and the
  /// most compared before others have their turn.
  static const int _atOnce = 10000;

  /// Where it runs: beside the relay, not in the request of a connection.
  Zone zone = Zone.current;

  /// Who watches each channel ([PusherServer.topicOf]) here, in the order in
  /// which the channels are read.
  final Map<String, Set<_Connection>> _watched = {};

  /// The users a message was about since the read that is on its way began, by
  /// the channels it is of.
  final Map<String, Set<String>> _heard = {};

  /// The channels due by now, in parts of one. It begins anywhere, so servers
  /// that started together do not read together.
  double _due = PusherServer._random.nextDouble();

  /// How many channels are read without waiting for their turn ([hurry]).
  int _behind = 0;

  Timer? _timer;
  bool _reading = false;
  bool _failed = false;
  bool _stopped = false;

  /// [connection] was told the members of [topic].
  void watch(String topic, _Connection connection) {
    (_watched[topic] ??= {}).add(connection);
    _next();
  }

  /// [connection] is told of [topic] no longer.
  void leave(String topic, _Connection connection) {
    final watching = _watched[topic];
    if (watching != null && watching.remove(connection) && watching.isEmpty) {
      _watched.remove(topic);
    }
  }

  /// A message about [userId] on [topic] came.
  void heard(String topic, String userId) => _heard[topic]?.add(userId);

  /// The relay was away, and what was sent meanwhile is lost: reads every
  /// channel, one step after the other.
  void hurry() {
    _behind = _watched.length;
    _timer?.cancel();
    _timer = null;
    _next();
  }

  /// No more of it.
  void stop() {
    _stopped = true;
    _timer?.cancel();
  }

  void _next() {
    if (_timer != null || _reading || _stopped || _watched.isEmpty) {
      return;
    }
    var step = _every ~/ _steps;
    if (_behind > 0 && step > const Duration(seconds: 1)) {
      step = const Duration(seconds: 1);
    }
    // A little before or after its time, for the same reason as [_due].
    final wait = step * (0.5 + PusherServer._random.nextDouble());
    _timer = zone.run(() => Timer(wait, _step));
  }

  Future<void> _step() async {
    _timer = null;
    _due = min(_due + _watched.length / _steps, _most.toDouble());
    final due = _due.floor();
    final topics = _nextTopics(max(due, min(_behind, _most)));
    // Those there was no room for are still due.
    _due -= min(due, topics.length);
    _behind = max(_behind - topics.length, 0);
    if (topics.isNotEmpty) {
      for (final topic in topics) {
        _watched[topic] = _watched.remove(topic)!; // the last one now
      }
      _reading = true;
      await _compare(topics);
      _reading = false;
    }
    _next();
  }

  /// The first [count] of [_watched], or as many as have [_atOnce] members
  /// together, by what a client of each was told.
  List<String> _nextTopics(int count) {
    final topics = <String>[];
    var members = 0;
    for (final MapEntry(key: topic, value: watching) in _watched.entries) {
      members +=
          watching.first._members[PusherServer.channelOf(topic)]?.length ?? 0;
      if (topics.length >= count || topics.isNotEmpty && members > _atOnce) {
        break;
      }
      topics.add(topic);
    }
    return topics;
  }

  Future<void> _compare(List<String> topics) async {
    final shown = {
      for (final topic in topics)
        topic: [
          for (final connection in _watched[topic]!)
            if (connection._shown(PusherServer.channelOf(topic))
                case final users?)
              (connection, users),
        ],
    };
    for (final topic in topics) {
      _heard[topic] = {};
    }
    try {
      final read = await _server
          ._call(ListMembers(topics))
          .timeout(_server.subscriptionLimit);
      if (read is Map) {
        await _tell(shown, read);
      }
      _failed = false;
    } on Object catch (error) {
      // Once, not with every step until the state is back.
      if (!_failed && !_stopped) {
        _failed = true;
        _server.onError?.call('Presence members could not be compared', error);
      }
    } finally {
      topics.forEach(_heard.remove);
    }
  }

  Future<void> _tell(
    Map<String, List<(_Connection, Set<String>)>> shown,
    Map<Object?, Object?> read,
  ) async {
    var compared = 0;
    for (final MapEntry(key: topic, value: clients) in shown.entries) {
      final {
        'members': Map<Object?, Object?> members,
        'silent': List<Object?> silent,
      } = read[topic]! as Map;
      final unsure = _heard[topic]!..addAll(silent.cast());
      final frames = <String, String>{};
      for (final (connection, users) in clients) {
        connection._catchUp(
          PusherServer.channelOf(topic),
          users,
          members,
          unsure: unsure,
          frames: frames,
        );
        compared += members.length;
        if (compared > _atOnce) {
          compared = 0;
          await Future<void>.delayed(Duration.zero);
        }
      }
    }
  }
}

/// The name [ChannelMembershipService] is registered under.
const String _channels = 'channels';

/// The coordinator's `ChannelMembershipService`: one server, every isolate.
final class _CoordinatorChannelState implements ChannelState {
  _CoordinatorChannelState(this._coordinator);

  final CoordinatorChannel _coordinator;

  @override
  Future<Object?> call(String op, Map<String, Object?> args) =>
      _coordinator.call(_channels, op, args);
}

/// What [PusherServer._send] published, read for the connections of this
/// isolate.
final class _Frame {
  _Frame(this._server, this.envelope, int newline)
    : except = envelope.substring(0, newline),
      text = envelope.substring(newline + 1);

  final PusherServer _server;

  /// `<except>\n<text>`.
  final String envelope;

  /// The connection that sent it and does not get it, or empty.
  final String except;

  /// The frame for the client.
  final String text;

  /// Who joined or left, when the frame says so (`member_added` and
  /// `member_removed`); decoded when the first connection of a presence
  /// channel asks.
  late final ({String userId, bool joined})? member = _member();

  ({String userId, bool joined})? _member() {
    _server.framesDecoded++;
    final message = _decodeMap(text);
    final joined = switch (message['event']) {
      'pusher_internal:member_added' => true,
      'pusher_internal:member_removed' => false,
      _ => null,
    };
    if (joined == null) {
      return null;
    }
    final data = switch (message['data']) {
      final String text => _decodeMap(text),
      final Map<String, Object?> map => map,
      _ => const <String, Object?>{},
    };
    return (userId: '${data['user_id']}', joined: joined);
  }
}

Map<String, Object?> _decodeMap(String text) {
  try {
    final decoded = decodeUntrustedJsonText(text);
    return decoded is Map<String, Object?> ? decoded : const {};
  } on FormatException {
    return const {};
  }
}

/// One client connection.
final class _Connection {
  _Connection(this._server, this._socket, this.id, this._app);

  final PusherServer _server;
  final WebSocket _socket;

  /// The application this client connected to (`/app/{key}`).
  final BroadcastApp _app;

  /// Where [channel] of this connection's application lives.
  String _topic(String channel) => _server.topicOf(_app, channel);

  /// The socket id (`123.456`): signed into channel authorizations and
  /// sent as `X-Socket-ID` for `toOthers()`.
  final String id;

  final Map<String, BroadcastSubscription> _subscriptions = {};

  /// The channels of [_subscriptions] whose join was confirmed, which are
  /// those the observer counts: the others are on their way.
  final Set<String> _joined = {};

  /// Frames of a channel that arrived before its `subscription_succeeded`
  /// went out; sent after it, as Pusher clients expect.
  final Map<String, List<_Frame>> _early = {};

  /// What waits in [_early], measured as [BroadcastConfig.maxBufferedBytes]
  /// is (characters). One subscription is on its way at a time.
  int _earlyBytes = 0;

  /// Channels unsubscribed whose leave has not succeeded.
  final Set<String> _leaving = {};

  /// The members of each presence channel this connection was told about:
  /// its `subscription_succeeded` snapshot, then `member_added` and
  /// `member_removed`. Across servers a member event can arrive after the
  /// snapshot already holds its change; those are dropped, so a client
  /// never hears that a member it has joined.
  final Map<String, Set<String>> _members = {};

  /// The user this connection is on each presence channel. While it is on
  /// the channel its user is: a `member_removed` for it is that of another
  /// connection that left as this one joined, and comes too late.
  final Map<String, String> _selves = {};

  /// The members this client was told of on [channel]; null while it is not
  /// told of any, or a subscription is on its way.
  Set<String>? _shown(String channel) =>
      _over || _early.containsKey(channel) ? null : _members[channel];

  /// Tells this client the difference between [shown], which it was told of as
  /// a read of the [members] of [channel] began, and what that read found:
  /// nothing when it subscribed again since. Not of those who are [unsure], and
  /// not that it left itself. The clients of a channel share the [frames].
  void _catchUp(
    String channel,
    Set<String> shown,
    Map<Object?, Object?> members, {
    required Set<String> unsure,
    required Map<String, String> frames,
  }) {
    if (!identical(_shown(channel), shown)) {
      return;
    }
    final before = shown.length;
    var known = 0;
    for (final MapEntry(:key, value: userInfo) in members.entries) {
      final userId = '$key';
      if (shown.contains(userId)) {
        known++;
      } else if (!unsure.contains(userId)) {
        shown.add(userId);
        send(
          frames[userId] ??= jsonEncode(
            _memberAdded(channel, userId, userInfo),
          ),
        );
      }
    }
    if (known == before) {
      return;
    }
    for (final userId in shown.toList()) {
      if (!members.containsKey(userId) &&
          userId != _selves[channel] &&
          !unsure.contains(userId)) {
        shown.remove(userId);
        send(frames[userId] ??= jsonEncode(_memberRemoved(channel, userId)));
      }
    }
  }

  /// This client is told of the members of [channel] no longer.
  void _unwatch(String channel) {
    _members.remove(channel);
    _selves.remove(channel);
    _server._comparisons?.leave(_topic(channel), this);
  }

  void _deliver(String channel, _Frame frame) {
    final early = _early[channel];
    if (early != null) {
      early.add(frame);
      _earlyBytes += frame.text.length;
      if (_earlyBytes > _server.config.maxBufferedBytes) {
        // As much as may wait for a client that reads too slowly, and for
        // the same reason: the server holds it.
        _giveUp();
      }
      return;
    }
    final members = _members[channel];
    if (members != null) {
      if (frame.member case (:final userId, :final joined)) {
        _server._comparisons?.heard(_topic(channel), userId);
        if (!joined && userId == _selves[channel]) {
          return;
        }
        final fresh = joined ? members.add(userId) : members.remove(userId);
        if (!fresh) {
          return;
        }
      }
    }
    send(frame.text);
  }

  /// Delivers what waited for a subscription to [channel].
  void _handOver(String channel) {
    for (final frame in _early.remove(channel) ?? const <_Frame>[]) {
      _deliver(channel, frame);
    }
  }

  void send(String text) {
    if (_socket.closeCode != null) {
      return;
    }
    try {
      _socket.add(text);
      _server.observer
        ..sent(_app.id)
        ..frame(_app.id, id, 'out', text);
    } on StateError {
      // Closed by this side and not done yet (dart:io keeps closeCode null
      // until the peer answers): nothing more goes out.
    }
  }

  void _error(int code, String message) =>
      send(PusherServer._error(code, message));

  /// Refuses a subscription to [channel]; the connection stays open.
  ///
  /// `pusher:error` names no channel, so a client could not tell which of
  /// its channels waits for nothing. `pusher:subscription_error`, with what
  /// pusher-js itself gives it (`type`, `error`, `status`), reaches the
  /// `error` listeners of that channel in Laravel Echo.
  void _refuse(String channel, String type, int code, String message) {
    _error(code, message);
    send(
      jsonEncode({
        'event': 'pusher:subscription_error',
        'data': jsonEncode({'type': type, 'error': message, 'status': code}),
        'channel': channel,
      }),
    );
  }

  /// The client left, or this side closed the connection: nothing it sent
  /// subscribes any more.
  bool _over = false;

  /// Completes when the connection is over and nothing it sent is left to
  /// handle ([run]).
  final Completer<void> _ended = Completer<void>();

  late final StreamSubscription<Object?> _reading;

  /// The message being handled, by number: one that is given up on is no
  /// longer the current one, and how it ends counts for nothing.
  int _turn = 0;
  bool _handling = false;

  /// What arrived while a message was handled, and its size.
  ListQueue<Object?>? _waiting;
  int _waitingSize = 0;

  /// Ends a wait that may have no end: for a message that holds up others
  /// ([_waiting]), or the end of the connection.
  Timer? _patience;

  /// The subscription on its way.
  _Subscribing? _subscribing;

  /// The close this side began.
  Future<void>? _closing;

  /// Handles what the client sends, each message after the one before it,
  /// until the connection is over.
  ///
  /// The socket is listened to while a message is handled too, so that its
  /// end is seen then: a subscription may wait for a shared state that does
  /// not answer, and the end of the connection does not wait with it.
  Future<void> run() {
    _reading = _socket.listen(
      _arrived,
      // The connection dropped.
      onError: (Object _) => _peerLeft(),
      onDone: _peerLeft,
    );
    return _ended.future;
  }

  void _arrived(Object? message) {
    if (_over) {
      return;
    }
    if (!_handling) {
      _handle(message);
      return;
    }
    (_waiting ??= ListQueue<Object?>()).add(message);
    _waitingSize +=
        1 +
        switch (message) {
          final String text => text.length,
          final List<int> bytes => bytes.length,
          _ => 0,
        };
    // A client event or an unsubscribe waits for the relay or the shared
    // state as a subscription does, whose limit comes first.
    _patience ??= Timer(_server.subscriptionLimit, _fail);
    // About one of the largest messages is read ahead; the rest waits in
    // the socket, as all of it would without the look for its end.
    if (_waitingSize > _app.maxMessageSize && !_reading.isPaused) {
      _reading.pause();
    }
  }

  void _handle(Object? message) {
    _handling = true;
    final turn = ++_turn;
    receive(message).then<void>(
      (_) {
        if (turn == _turn) {
          _next();
        }
      },
      onError: (Object _) {
        if (turn == _turn) {
          _fail();
        }
      },
    );
  }

  void _next() {
    final waiting = _waiting;
    if (waiting != null && waiting.isNotEmpty) {
      final next = waiting.removeFirst();
      // It goes on: each message has that long, not all of them together. The
      // last one has no limit before another waits for it, or the end does.
      _patience?.cancel();
      _patience = waiting.isEmpty && !_over
          ? null
          : Timer(_server.subscriptionLimit, _fail);
      _handle(next);
      if (waiting.isEmpty) {
        _waitingSize = 0;
        _resume();
      }
      return;
    }
    _handling = false;
    if (_over) {
      _end();
    }
  }

  void _resume() {
    if (_reading.isPaused) {
      _reading.resume();
    }
  }

  /// Closes the connection when it is [userId] of [app] on a presence channel,
  /// or about to be: the subscription on its way was authorized before.
  void terminate(String app, String userId) {
    if (!_over &&
        _app.id == app &&
        (_selves.containsValue(userId) || _subscribing?.userId == userId)) {
      _closing = _socket.close();
      _peerLeft();
    }
  }

  /// The client is gone. What it sent before is still handled (a whisper
  /// as its page closes), except that it subscribes to nothing any more: a
  /// subscription on its way is left to end by itself.
  void _peerLeft() {
    if (_over) {
      return;
    }
    _over = true;
    if (_subscribing case final subscribing?) {
      subscribing.limit.cancel();
      _turn++;
      _next();
    } else if (!_handling) {
      _end();
    }
    if (!_ended.isCompleted) {
      _patience?.cancel();
      _patience = Timer(_server.subscriptionLimit, _end);
    }
  }

  /// The coordinator or the scaling store failed, or does not answer: the
  /// client reconnects, rather than staying with a connection that hears
  /// nothing. 4100, after a backoff: at once (4200), every client would
  /// come back to a store that is down.
  void _fail() {
    if (_ended.isCompleted) {
      return;
    }
    if (!_over) {
      _over = true;
      _error(4100, 'Over capacity');
      _closing = _socket.close(4100, 'Over capacity');
    }
    _end();
  }

  /// [_fail], for a subscription on its way for too long, or with too much
  /// waiting for it.
  void _giveUp() {
    final subscribing = _subscribing;
    if (_over || subscribing == null) {
      return;
    }
    subscribing.limit.cancel();
    _server.onError?.call(
      'Connection $id gave up on ${subscribing.channel}',
      TimeoutException('The channel state did not answer'),
    );
    _fail();
  }

  void _end() {
    if (_ended.isCompleted) {
      return;
    }
    _turn++;
    _waiting = null;
    // Read on: the client's answer to a close is behind what waits.
    _resume();
    _patience?.cancel();
    _patience = null;
    _early.clear();
    _ended.complete();
  }

  Future<void> receive(Object? message) async {
    // Counted as it arrives; shown to observers (the `--debug` log decodes
    // it) only once it is within the rate limit and the size limit.
    _server.observer.received(_app.id);
    if (!_withinRateLimit()) {
      _server._rejected('rate_limit', _app);
      _error(4301, 'Rate limit exceeded');
      if (_app.rateLimiting?.terminate ?? false) {
        await _socket.close(4301, 'Rate limit exceeded');
      }
      return;
    }
    final max = _app.maxMessageSize;
    if (message is! String ||
        // A character is at most 3 bytes: measure only when it could matter.
        (message.length * 3 > max && utf8.encode(message).length > max)) {
      return _error(4200, 'Invalid message format');
    }
    _server.observer.frame(_app.id, id, 'in', message);
    final Map<String, Object?> payload;
    try {
      final decoded = decodeUntrustedJsonText(message);
      if (decoded is! Map<String, Object?> || decoded['event'] is! String) {
        return _error(4200, 'Invalid message format');
      }
      payload = decoded;
    } on FormatException {
      return _error(4200, 'Invalid message format');
    }
    final event = payload['event']! as String;
    // pusher-js sends `data` as an object; some clients as a JSON string.
    final data = switch (payload['data']) {
      final Map<String, Object?> map => map,
      final String text when text.isNotEmpty => _decodeMap(text),
      _ => const <String, Object?>{},
    };
    switch (event) {
      case 'pusher:ping':
        send(jsonEncode({'event': 'pusher:pong'}));
      case 'pusher:pong':
        break;
      case 'pusher:subscribe':
        if (_over) {
          return;
        }
        final channel = data['channel'];
        if (channel is! String || channel.isEmpty) {
          return _error(4200, 'Invalid message format');
        }
        final config = _server.config;
        if (PusherServer._scopedName(channel) ||
            (config.validateChannelNames &&
                !PusherServer.isValidChannelName(channel))) {
          return _refuse(
            channel,
            'SubscriptionError',
            4300,
            'Invalid channel name',
          );
        }
        final most = config.maxChannelsPerConnection;
        if (most > 0 &&
            _subscriptions.length >= most &&
            !_subscriptions.containsKey(channel)) {
          _server._rejected('channel_limit', _app);
          return _refuse(
            channel,
            'LimitReached',
            4300,
            'Too many channels on this connection (at most $most)',
          );
        }
        // Strings or nothing: a number here was a TypeError that closed
        // the connection (4200, reconnect) instead of refusing the frame.
        final auth = data['auth'];
        final channelData = data['channel_data'];
        if ((auth != null && auth is! String) ||
            (channelData != null && channelData is! String)) {
          return _refuse(
            channel,
            'SubscriptionError',
            4200,
            'Invalid message format',
          );
        }
        final subscribing = _subscribing = _Subscribing(
          channel,
          Timer(_server.subscriptionLimit, _giveUp),
        );
        try {
          await _subscribe(
            subscribing,
            auth as String?,
            channelData as String?,
          );
        } finally {
          subscribing.limit.cancel();
          _subscribing = null;
          if (_over) {
            // Ended meanwhile, and [close] left this channel to it: it
            // may have joined after all.
            try {
              await _leave(channel);
            } on Object {
              await _leaveAgain(channel);
            }
          }
          subscribing.done.complete();
        }
      case 'pusher:unsubscribe':
        final channel = data['channel'];
        if (channel is String) {
          await _unsubscribe(channel);
        }
      case _ when event.startsWith('pusher:'):
        _error(4200, 'Invalid message format');
      case _ when event.startsWith('client-'):
        if (!_allowClientEvent()) {
          // Dropped, the connection kept, as Pusher does.
          _server._rejected('client_event_rate', _app);
          return _error(4301, 'Rate limit exceeded');
        }
        await _whisper(event, payload);
    }
  }

  /// Messages counted in the current rate limiting window, and when it
  /// ends ([BroadcastApp.rateLimiting]).
  int _messages = 0;
  DateTime? _windowEnds;

  /// Reverb's `ensureWithinRateLimit` (Laravel's `RateLimiter`): a window
  /// of the app's [BroadcastRateLimit.decay] opens with the first message,
  /// and past [BroadcastRateLimit.maxAttempts] messages in it the next are
  /// refused, without counting, until it ends.
  bool _withinRateLimit() {
    final limit = _app.rateLimiting;
    if (limit == null) {
      return true;
    }
    final now = Clock.now();
    final ends = _windowEnds;
    if (ends != null && !now.isBefore(ends)) {
      _messages = 0;
      _windowEnds = null;
    }
    if (_messages >= limit.maxAttempts) {
      return false;
    }
    _messages++;
    _windowEnds ??= now.add(limit.decay);
    return true;
  }

  /// Client events counted in the current second, and when it started.
  int _clientEvents = 0;
  DateTime? _clientEventsSince;

  /// Whether one more client event fits in this second
  /// ([BroadcastConfig.clientEventsPerSecond]).
  bool _allowClientEvent() {
    final limit = _server.config.clientEventsPerSecond;
    if (limit <= 0) {
      return true;
    }
    final now = Clock.now();
    final since = _clientEventsSince;
    if (since == null || now.difference(since) >= const Duration(seconds: 1)) {
      _clientEventsSince = now;
      _clientEvents = 0;
    }
    return ++_clientEvents <= limit;
  }

  Future<void> _subscribe(
    _Subscribing subscribing,
    String? auth,
    String? channelData,
  ) async {
    final channel = subscribing.channel;
    final presence = channel.startsWith('presence-');
    final guarded = presence || channel.startsWith('private-');
    if (guarded &&
        !PusherSignature.verifyChannel(
          secret: _app.secret,
          socketId: id,
          channel: channel,
          auth: auth,
          channelData: channelData,
        )) {
      return _refuse(channel, 'AuthError', 4009, 'Connection is unauthorized');
    }
    String? userId;
    Object? userInfo;
    if (presence) {
      final member = channelData == null ? null : _decodeMap(channelData);
      userId = switch (member?['user_id']) {
        null => null,
        final Object id => '$id',
      };
      userInfo = member?['user_info'];
      final config = _server.config;
      final idLength = config.maxPresenceUserIdLength;
      if (idLength > 0 && userId != null && userId.length > idLength) {
        _server._rejected('presence_user', _app);
        return _refuse(
          channel,
          'LimitReached',
          4300,
          'Presence user_id is too long (at most $idLength characters)',
        );
      }
      final infoBytes = config.maxPresenceUserInfoBytes;
      if (infoBytes > 0 &&
          userInfo != null &&
          utf8.encode(jsonEncode(userInfo)).length > infoBytes) {
        _server._rejected('presence_user', _app);
        return _refuse(
          channel,
          'LimitReached',
          4300,
          'Presence user_info is too large (at most $infoBytes bytes)',
        );
      }
    }
    if (userId != null) {
      subscribing.userId = userId;
      await _server._listen();
    }
    if (presence) {
      await _server._relayBack();
      if (_over) {
        return;
      }
    }
    final topic = _topic(channel);
    BroadcastSubscription? created;
    // What arrives before subscription_succeeded waits for it: also on a
    // channel it is on, whose list of members may be read before that.
    _early[channel] = [];
    _earlyBytes = 0;
    if (!_subscriptions.containsKey(channel)) {
      // Listening first, so nothing published from here on is missed.
      final subscription = created = await _server._broadcaster.subscribe(
        topic,
      );
      if (_over) {
        return subscription.cancel();
      }
      subscription.messages.listen(
        (envelope) {
          final frame = _server._read(envelope);
          // Not to the connection that sent it.
          if (frame != null && frame.except != id) {
            _deliver(channel, frame);
          }
        },
        onError: (Object error) => _server.onError?.call(
          'Connection $id lost a message on $channel',
          error,
        ),
      );
      _subscriptions[channel] = subscription;
    }
    final Map<Object?, Object?> joined;
    final watch = Stopwatch()..start();
    try {
      joined =
          (await _server._call(
                JoinChannel(
                  channel: topic,
                  socket: id,
                  userId: userId,
                  userInfo: userInfo,
                  worker: Isolate.current.debugName,
                  maxMembers: presence
                      ? _server.config.maxPresenceMembers
                      : null,
                  // Not with a relay: the other servers are told by it.
                  announce: userId != null && _server.relay == null
                      ? '$id\n${jsonEncode(_memberAdded(channel, userId, userInfo))}'
                      : null,
                ),
              ))!
              as Map;
    } on Object {
      if (created == null) {
        _handOver(channel); // it is on the channel still
      }
      _early.remove(channel); // nothing to wait for any more
      if (created != null && !_over) {
        // Not subscribed: the channel is not this connection's to leave
        // on close, nor counted. The join may still have reached the
        // shared state (a reply that timed out), so leave it there.
        _subscriptions.remove(channel);
        _unwatch(channel);
        // As close(): a leave that fails is tried once more, then
        // reported, so a join that landed late leaves no member behind.
        try {
          await created.cancel();
          await _leave(channel);
        } on Object {
          await _leaveAgain(channel);
        }
      }
      rethrow;
    }
    if (joined['full'] == true) {
      // A new user of a full presence channel: not joined, so nothing to
      // leave; the connection stays open, as for the channel limit.
      if (created == null) {
        _handOver(channel); // it is on the channel as before
      } else {
        _early.remove(channel);
        _subscriptions.remove(channel);
        _unwatch(channel);
        await created.cancel();
      }
      _server._rejected('presence_limit', _app);
      return _refuse(
        channel,
        'LimitReached',
        4300,
        'Presence channel is full (at most '
            '${_server.config.maxPresenceMembers} members)',
      );
    }
    if (_over) {
      // Told to the others all the same: the leave that follows is, and
      // another connection of this user has joined as the second one.
      if (joined['announced'] == true) {
        _server.observer.published(_app.id, watch.elapsed);
      } else if (joined['added'] == true) {
        await _sendJoined(channel, userId, userInfo, joined);
      }
      return;
    }
    if (created != null) {
      _joined.add(channel);
      _server.observer.subscribed(_app.id, channel);
    }
    final members = joined['members'] as Map?;
    send(
      jsonEncode({
        'event': 'pusher_internal:subscription_succeeded',
        'data': jsonEncode(
          presence
              ? {
                  'presence': {
                    'count': members?.length ?? 0,
                    'ids': members?.keys.toList() ?? const [],
                    // As Reverb: `{}` for a member without user_info, whose
                    // fields Echo's here() would read from null.
                    'hash': {
                      for (final MapEntry(:key, :value)
                          in (members ?? const {}).entries)
                        '$key': value ?? const <String, Object?>{},
                    },
                  },
                }
              : <String, Object?>{},
        ),
        'channel': channel,
      }),
    );
    if (presence) {
      _members[channel] = {for (final key in members?.keys ?? const []) '$key'};
      if (userId != null) {
        _selves[channel] = userId;
      } else {
        _selves.remove(channel);
      }
      _server._comparisons?.watch(topic, this);
    }
    if (PusherServer.isCacheChannel(channel)) {
      // An event is kept before it is published: those that wait by now are
      // older than the last one, unless it is one of them.
      final older = _early[channel]?.length ?? 0;
      final cached = await _server._call(CachedFrame(topic));
      if (cached != null) {
        await _server._relayCaughtUp();
      }
      // What was published by then may still be on its way through the
      // isolate's port, which a coordinator of this isolate overtakes.
      await Future<void>.delayed(Duration.zero);
      final early = _early.remove(channel) ?? const <_Frame>[];
      final last = cached is String
          ? cached
          : jsonEncode({'event': 'pusher:cache_miss', 'channel': channel});
      // One that waits is sent once, in its place.
      final waits = early.any((frame) => frame.text == last);
      for (final (i, frame) in early.indexed) {
        if (i == older && !waits) {
          send(last);
        }
        _deliver(channel, frame);
      }
      if (early.length <= older && !waits) {
        send(last);
      }
    } else {
      // Now the frames that arrived meanwhile, after the snapshot they
      // follow.
      _handOver(channel);
    }
    if (joined['announced'] == true) {
      _server.observer.published(_app.id, watch.elapsed);
    } else if (joined['added'] == true) {
      await _sendJoined(channel, userId, userInfo, joined);
    }
  }

  /// Tells the others on [channel] that [userId] joined. When the state has
  /// told every server ([joined]: `relayed`), this one all the same, so its
  /// clients know the user before they hear anything of them: what comes
  /// through the relay as well is not told twice.
  Future<void> _sendJoined(
    String channel,
    String? userId,
    Object? userInfo,
    Map<Object?, Object?> joined,
  ) => _server._send(
    _topic(channel),
    _memberAdded(channel, userId, userInfo),
    id,
    internal: true,
    relayed: joined['relayed'] == true,
  );

  static Map<String, Object?> _memberAdded(
    String channel,
    String? userId,
    Object? userInfo,
  ) => {
    'event': 'pusher_internal:member_added',
    'data': jsonEncode({'user_id': userId, 'user_info': ?userInfo}),
    'channel': channel,
  };

  static Map<String, Object?> _memberRemoved(String channel, Object? userId) =>
      {
        'event': 'pusher_internal:member_removed',
        'data': jsonEncode({'user_id': userId}),
        'channel': channel,
      };

  Future<void> _unsubscribe(String channel) async {
    final subscription = _subscriptions.remove(channel);
    _early.remove(channel);
    _unwatch(channel);
    if (subscription == null) {
      return;
    }
    await subscription.cancel();
    if (_joined.remove(channel)) {
      _server.observer.unsubscribed(_app.id, channel);
    }
    // Until it is done: a leave that fails ends the connection, and [close]
    // tries it again.
    _leaving.add(channel);
    await _leave(channel);
    _leaving.remove(channel);
  }

  /// Leaves [channel] in the shared state, then tells the others when the
  /// user's last connection left.
  Future<void> _leave(String channel) async {
    final topic = _topic(channel);
    final watch = Stopwatch()..start();
    final left =
        (await _server._call(
              LeaveChannel(
                channel: topic,
                socket: id,
                announce: _server.relay == null,
              ),
            ))!
            as Map;
    if (left['announced'] == true) {
      _server.observer.published(_app.id, watch.elapsed);
      return;
    }
    final removed = left['removed'];
    if (removed == null) {
      return;
    }
    final relayed = left['relayed'] == true;
    if (relayed && !_server._relayAway) {
      // The state has told every server, and this one hears it through the
      // relay: in the order of the changes, not in front of one that is on
      // its way.
      _server.observer.published(_app.id, watch.elapsed);
      return;
    }
    await _server._send(
      topic,
      _memberRemoved(channel, removed),
      id,
      internal: true,
      relayed: relayed,
    );
  }

  /// Tries once more to leave [channel], after a [_leave] that failed. A
  /// second failure is reported, and ends the wait of [PusherServer.close],
  /// as does a retry that hangs.
  Future<void> _leaveAgain(String channel) async {
    final hangs = Timer(PusherServer._retryWithin, _server._endWait);
    try {
      await _leave(channel);
    } on Object catch (error) {
      _server.onError?.call('Connection $id could not leave $channel', error);
      _server._endWait();
    } finally {
      hangs.cancel();
    }
  }

  /// A client event (`client-*`, Echo's `whisper`): to the channel's other
  /// connections. As Pusher Channels requires, only on private and
  /// presence channels this connection has joined, and on a presence channel
  /// with the `user_id` it joined with, as Reverb sends it too. A channel it
  /// has not joined is an error 4009, also Reverb's.
  Future<void> _whisper(String event, Map<String, Object?> payload) async {
    final channel = payload['channel'];
    // Not on encrypted channels: the server cannot read them, so Pusher
    // does not relay their client events either.
    if (channel is! String) {
      return;
    }
    // Also one on its way still, when its client went away meanwhile: it may
    // be refused.
    if (!_joined.contains(channel)) {
      return _error(
        4009,
        'The client is not a member of the specified channel.',
      );
    }
    if (channel.startsWith('private-encrypted-') ||
        !(channel.startsWith('private-') || channel.startsWith('presence-'))) {
      return;
    }
    // Refused, the connection kept: JSON could not write it back, which
    // closed the connection.
    if (!_writable(payload['data'])) {
      return _error(4200, 'Invalid message format');
    }
    await _server._send(_topic(channel), {
      'event': event,
      'channel': channel,
      'data': payload['data'],
      'user_id': ?_selves[channel],
    }, id);
  }

  /// How deep the `data` of a client event may nest.
  static const int _maxDataDepth = 32;

  /// Whether [value], decoded from a client's frame, can be written as
  /// JSON again: no number JSON cannot write (`1e999` decodes to
  /// infinity), and at most [_maxDataDepth] levels deep (jsonEncode
  /// recurses).
  static bool _writable(Object? value, [int depth = 0]) => switch (value) {
    final double number => number.isFinite,
    final Map<String, Object?> map =>
      depth < _maxDataDepth && map.values.every((v) => _writable(v, depth + 1)),
    final List<Object?> list =>
      depth < _maxDataDepth && list.every((v) => _writable(v, depth + 1)),
    _ => true,
  };

  /// Leaves every channel, each on its own: a `leave` that fails (the
  /// coordinator timed out) is tried once more and then reported, and
  /// never keeps the other channels subscribed. One that does not answer is
  /// waited for as long as a subscription is, and goes on without the
  /// connection; with a subscription on its way, whose answer nobody waits
  /// for either, it does so at once.
  Future<void> close() async {
    final subscribing = _subscribing;
    if (subscribing != null) {
      // Its join may land later: it leaves the channel itself then.
      _server._outlives(subscribing.done.future);
      final channel = subscribing.channel;
      _unwatch(channel);
      final subscription = _subscriptions.remove(channel);
      if (_joined.remove(channel)) {
        _server.observer.unsubscribed(_app.id, channel);
      }
      await subscription?.cancel();
    }
    if (_leaving.isNotEmpty || _subscriptions.isNotEmpty) {
      final leaving = _leaveAll();
      if (subscribing != null) {
        _server._outlives(leaving);
      } else {
        await leaving.timeout(
          _server.subscriptionLimit,
          onTimeout: () => _server._outlives(leaving),
        );
      }
    }
    await _closing;
  }

  Future<void> _leaveAll() async {
    var hangs = false;
    for (final channel in {..._leaving, ..._subscriptions.keys}) {
      final left = _leaveThat(channel);
      if (hangs) {
        _server._outlives(left);
        continue;
      }
      // One after the other, until one does not answer: the others do not
      // wait for that one, nor for each other.
      await left.timeout(
        _server.subscriptionLimit,
        onTimeout: () {
          hangs = true;
          _server._outlives(left);
        },
      );
    }
  }

  Future<void> _leaveThat(String channel) async {
    try {
      if (_subscriptions.containsKey(channel)) {
        await _unsubscribe(channel);
      } else {
        await _leave(channel);
      }
    } on Object {
      await _leaveAgain(channel);
    }
  }
}

/// A subscription on its way.
final class _Subscribing {
  _Subscribing(this.channel, this.limit);

  final String channel;

  /// The user it is for, on a presence channel, once that is verified.
  String? userId;

  /// Gives it up ([PusherServer.subscriptionLimit]).
  final Timer limit;

  /// Completes when it ended, however long after its connection.
  final Completer<void> done = Completer<void>();
}
