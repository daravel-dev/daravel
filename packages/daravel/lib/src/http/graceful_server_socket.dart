import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:math' as math;

import 'package:meta/meta.dart';

import 'accept_queue.dart';
import 'open_files.dart';
import 'server_engine.dart';

/// A [ServerSocket] whose stream of connections ends only when [finish] is
/// called, while the socket under it can stop accepting earlier
/// ([stopAccepting]): what a graceful drain needs from `dart:io`.
///
/// [HttpServer] closes its idle connections as soon as the stream of the
/// socket it listens on ends, and a connection accepted a moment before,
/// whose request has not been read yet, counts as idle: closing the
/// socket, or `HttpServer.close`, closed it without a response. Here the
/// server keeps those connections while the socket accepts no new one, for
/// as long as the drain waits ([ServeOptions.drainGrace]).
///
/// It implements the interface of `dart:io` ([address], [port], [close],
/// and the stream), which a later SDK could widen: if a new member breaks
/// the build, implement it here (forwarding to [_inner]); `noSuchMethod`
/// is not to be used for that.
///
/// No TLS: the engine serves plain HTTP, TLS being ended in front of it (a
/// load balancer, a reverse proxy).
final class GracefulServerSocket extends StreamView<Socket>
    implements ServerSocket {
  GracefulServerSocket._(
    this._inner,
    this._more,
    this._connections,
    this._wrap, {
    required this._heardAgain,
    required this._inLine,
    required this._backlog,
    required this._listensLess,
  }) : super(_connections.stream);

  /// How many times one isolate listens at most on a port it binds shared.
  ///
  /// `dart:io` reports at most [_ofOne] connections to a listener before the
  /// isolate has been through everything else that waits for it. Beside many
  /// requests on kept connections that is a long way round, and the
  /// connections arrive faster: they wait in the kernel's queue, for seconds,
  /// where nothing can refuse them, or are dropped.
  /// Each listener adds as many. More of them than this accept connections
  /// faster than the isolate can read their requests.
  ///
  /// Who has not much to do listens once (on Linux): there the event handler of
  /// `dart:io` reports a connection until it is accepted, to one listener after
  /// the other. So each of them asked the kernel four times for the one
  /// connection, and that was a quarter to a third of what a new connection
  /// costs. The others come when connections wait, and go when none do
  /// ([_look]).
  ///
  /// Each time they are bound anew. `dart:io` listens to a [ServerSocket] once
  /// only, closes it when that is cancelled, and goes on to accept connections
  /// for one that is paused, which nobody gets to see.
  static const int listeners = 4;

  /// How many connections `dart:io` reports to one listener before that has
  /// accepted one (the tokens of a listening socket in the SDK's
  /// `eventhandler.h`).
  static const int _ofOne = 4;

  /// A turn of the event loop that is so long is a long way round.
  ///
  /// A [_pace] takes up to 2 ms by itself: with that all would listen nearly
  /// all the time. With 4 ms the last hundredth of the new connections waited
  /// half as long again beside 32 busy ones.
  static const Duration _longTurn = Duration(milliseconds: 3);

  /// How long nobody has to have waited until one listener is enough.
  static const Duration _calm = Duration(milliseconds: 250);

  /// How many connections are handed on in one [_pace], unless [isHurried].
  ///
  /// Their requests are read, and served, before the next come. Handed on
  /// all at once, a burst at a quiet worker puts its event loop behind by
  /// all the work it brings, and [ServeOptions.maxQueueDelay] refuses the
  /// end of it.
  ///
  /// The next come as soon as all of these were [heard], and each one that
  /// was makes room for one more: the processor sets the pace.
  static const int portion = 16;

  /// The time between two [portion]s where not all of the last one have sent
  /// something, or nobody says so ([heard]). And while requests come on kept
  /// connections too: those wait for each new connection that is served, and
  /// new ones without end would leave them little of the processor.
  ///
  /// A timer runs after what waits for the event loop already, so it is as
  /// long as the requests of the last one take, if that is longer.
  static const Duration _pace = Duration(milliseconds: 1);

  /// How many connections wait at most to be handed on: with more, it is no
  /// burst, and all are, for the server to refuse what it cannot do. Unless it
  /// [knowsWaits].
  static const int mostWaiting = 512;

  /// How many connections the last call of [stopAccepting] takes in at most.
  ///
  /// What bounds it first is the files the process may still open
  /// ([OpenFiles.room]). This is the bound for the memory: a connection that
  /// waits holds about 3 KB, and as much again in the kernel. The time is no
  /// bound: to refuse as many takes a fraction of a second.
  static const int mostTakenIn = 8192;

  /// How many connections are handed on at once when they are refused
  /// ([isLate]).
  ///
  /// On a machine under load each turn of the event loop takes some hundred
  /// milliseconds, whatever there is to do in it: with a small portion for
  /// each the time was over before the last of them. All of [mostTakenIn] at
  /// once is a turn of seconds there, and nothing would end the stop. Only
  /// when less than three turns are left all that wait are handed on: later
  /// they would not be answered.
  static const int refusedAtOnce = 1024;

  /// Binds [address]:[port] ([ServerSocket.bind], [shared] as there, and
  /// then up to [listeners] times); each connection accepted is handed on
  /// through [wrap], if given.
  /// [heardAgain] tells how many requests came on kept connections so far
  /// ([portion]), and [inLine] how many have been read and wait for their turn
  /// ([stopAccepting]).
  /// Up to [backlog] connections wait in the kernel to be accepted (it caps
  /// the number: `net.core.somaxconn` on Linux).
  static Future<GracefulServerSocket> bind(
    Object address,
    int port, {
    bool shared = false,
    int backlog = ServeOptions.listenBacklog,
    Socket Function(Socket connection)? wrap,
    int Function()? heardAgain,
    int Function()? inLine,
    @visibleForTesting bool? isLinux,
  }) async {
    // Bound first: nothing to leak if it fails.
    final inner = await ServerSocket.bind(
      address,
      port,
      shared: shared,
      backlog: backlog,
    );
    final listensLess = shared && (isLinux ?? Platform.isLinux);
    final more = <ServerSocket>[];
    if (shared && !listensLess) {
      try {
        while (more.length + 1 < listeners) {
          more.add(
            await ServerSocket.bind(
              address,
              inner.port,
              shared: true,
              backlog: backlog,
            ),
          );
        }
      } on Object {
        for (final socket in [inner, ...more]) {
          await socket.close();
        }
        rethrow;
      }
    }
    // Closed by finish() (or close(), which HttpServer.close calls).
    // ignore: close_sinks
    final connections = StreamController<Socket>();
    final socket = GracefulServerSocket._(
      inner,
      more,
      connections,
      wrap,
      heardAgain: heardAgain ?? () => 0,
      inLine: inLine ?? () => 0,
      backlog: backlog,
      listensLess: listensLess,
    );
    [inner, ...more].forEach(socket._listenTo);
    return socket;
  }

  void _listenTo(ServerSocket listener) {
    final wrap = _wrap;
    _subscriptions[listener] = listener.listen(
      (connection) {
        _accepted++;
        _arrived(wrap == null ? connection : wrap(connection));
      },
      onError: _connections.addError,
      onDone: () => _accepting = false,
    );
  }

  /// Has all [listeners] listen, unless they do. What could not be bound is
  /// tried again the next time.
  void _listenMore() {
    _sinceWaiting
      ..reset()
      ..start();
    if (_listensLess && _binding == null && _closing == null) {
      // In the zone of [bind], as the first: not in that of a request.
      _binding = _zone.run(_bindMore).whenComplete(() => _binding = null);
    }
  }

  /// No turn of the event loop goes by in it: to bind a port again that this
  /// process has bound is to count one more for it, in `dart:io`.
  Future<void> _bindMore() async {
    try {
      while (_more.length + 1 < listeners && _closing == null) {
        final socket = await ServerSocket.bind(
          address,
          port,
          shared: true,
          backlog: _backlog,
        );
        if (_closing != null) {
          await socket.close();
          return;
        }
        _more.add(socket);
        _listenTo(socket);
      }
    } on Object {
      // It has fewer, then: those that listen go on.
    }
  }

  /// Has one listener listen, and closes the others.
  ///
  /// Who has connected stays in the kernel's queue, which is one for all.
  void _listenLess() {
    for (final socket in _more) {
      // Kept until it is closed: who closes them all waits for it as well.
      _subscriptions[socket]!
          .cancel()
          .whenComplete(() => _subscriptions.remove(socket))
          .ignore();
    }
    _more.clear();
  }

  /// Looks at what came in the last turn of the event loop, or in [_pace] if
  /// that was longer. As many as one listener is told of in a turn, and a long
  /// one: others wait in the kernel.
  void _look() {
    _cameMany = _accepted - _acceptedBefore >= _ofOne;
    if (_cameMany && _turnTime.elapsed >= _longTurn) {
      _listenMore();
    } else if (_listensLess &&
        !_isHurried &&
        _more.isNotEmpty &&
        _sinceWaiting.elapsed >= _calm) {
      _listenLess();
    }
  }

  /// Begins what [_look] looks at, with [came] connections already.
  void _startPortion({int came = 0}) {
    _acceptedBefore = _accepted - came;
    _heardAgainBefore = _heardAgainLast;
    _heardAgainLast = _heardAgain();
    _turnTime
      ..reset()
      ..start();
    _portion = Timer(_pace, _nextPortion);
  }

  /// Whether a connection that is being accepted may have waited for that, or
  /// is to wait here: as many came in this [portion] or in the last one as a
  /// listener is told of in one turn, or nobody has looked, for it
  /// [isHurried].
  bool get othersWait =>
      _cameMany ||
      _isHurried ||
      _waiting.isNotEmpty ||
      _portion != null && _accepted - _acceptedBefore >= _ofOne;
  bool _cameMany = false;

  /// Whether the system says for how long a request has waited
  /// ([RequestFramingSocket.waitedUs]): it is refused for that when its turn
  /// comes, and need not be handed on before.
  bool knowsWaits = false;
  static final String? _zzWay = Platform.environment["ZZ_PORSI"];

  int _acceptedBefore = 0;
  final Stopwatch _turnTime = Stopwatch();
  final Stopwatch _sinceWaiting = Stopwatch();

  final ServerSocket _inner;

  /// The others that listen on the port of [_inner], up to [listeners] with it.
  final List<ServerSocket> _more;

  /// Whether one listener is enough at times: on a port that is shared, on
  /// Linux. Elsewhere all listen all the time: Windows accepts in another way,
  /// and on macOS nobody has measured it.
  final bool _listensLess;

  /// While [_bindMore] binds.
  Future<void>? _binding;
  final Zone _zone = Zone.current;
  final int _backlog;
  final int Function() _heardAgain;
  final int Function() _inLine;
  final Socket Function(Socket connection)? _wrap;
  final StreamController<Socket> _connections;

  /// All listeners that are not closed yet, also those that [_listenLess] is
  /// closing.
  final Map<ServerSocket, StreamSubscription<Socket>> _subscriptions = {};
  bool _accepting = true;
  int _accepted = 0;

  /// Accepted and not handed on yet, in the order they came.
  final Queue<Socket> _waiting = ListQueue<Socket>();

  /// Runs while a [portion] is being handed on, and [_handed] are those of it
  /// that were and are not [heard] yet.
  Timer? _portion;
  final Set<Socket> _handed = Set.identity();

  /// Runs once all of a [portion] were [heard] and others wait: after what
  /// waits for the event loop already, and with no idle time before it.
  Timer? _next;

  /// How often a request came on a kept connection, as it was when this
  /// [_pace] began and the one before.
  int _heardAgainBefore = 0;
  int _heardAgainLast = 0;

  /// Something came, or the end, on a [connection] that was handed on: its
  /// request, if it was whole, is being read. Called by who wraps them (`wrap`
  /// of [bind]). One of an earlier [portion] makes no room in this one.
  void heard(Socket connection) {
    if (_heardAgain() != _heardAgainBefore || !_handed.remove(connection)) {
      return;
    }
    if (_handed.isEmpty && _waiting.isNotEmpty && _stopping == null) {
      _next ??= Timer(Duration.zero, _handOnNext);
    }
  }

  void _handOnNext() {
    _next = null;
    while (_handed.length < portion && _waiting.isNotEmpty) {
      final connection = _waiting.removeFirst();
      _handed.add(connection);
      _connections.add(connection);
    }
  }

  /// Whether connections are handed on as they come and not in [portion]s:
  /// for a server that is refusing requests, so that whoever is refused
  /// hears it soon.
  bool get isHurried => _isHurried;
  bool _isHurried = false;
  set isHurried(bool value) {
    _isHurried = value;
    if (value) {
      _listenMore();
    }
    // Not at a stop: in its last call to refuse them takes the time in which
    // others connect, and it would not see its end; and after it
    // [refuseRest] is for that.
    if (value && _stopping == null) {
      _handOnAll();
    }
  }

  void _arrived(Socket connection) {
    if (_finishing != null) {
      connection.destroy();
      return;
    }
    if (_isLastCall) {
      _waiting.add(connection);
      if (_waiting.length >= _roomUntil && !_isFull.isCompleted) {
        _lookForRoom();
        if (_waiting.length >= _roomUntil) {
          _isFull.complete();
          // Now, before the next one is accepted.
          unawaited(_closeListeners());
        }
      }
      return;
    }
    if (_isHurried || _zzWay == "none") {
      _connections.add(connection);
      return;
    }
    if (_portion == null) {
      _startPortion(came: 1);
    }
    if (_handed.length < portion && _waiting.isEmpty) {
      _handed.add(connection);
      _connections.add(connection);
      return;
    }
    _waiting.add(connection);
    if (_waiting.length > mostWaiting && !knowsWaits && _zzWay != "keep") {
      _handOnAll();
    }
  }

  void _nextPortion() {
    _portion = null;
    _handed.clear();
    _look();
    if (_waiting.isEmpty) {
      return;
    }
    _startPortion();
    _next?.cancel();
    _handOnNext();
  }

  void _handOnAll() {
    while (_waiting.isNotEmpty) {
      _connections.add(_waiting.removeFirst());
    }
  }

  /// How many connections it accepted.
  int get accepted => _accepted;

  /// Whether new connections are accepted.
  bool get accepting => _accepting;

  /// How long [stopAccepting] takes in connections at most.
  static const Duration lastCall = Duration(seconds: 2);

  /// Accepts who has connected already, for [lastCall] or half of [within]
  /// and [mostTakenIn] of them at most, or as many as there are files for
  /// ([room], asked again and again: the other workers take from the same),
  /// and then no more; those accepted stay with the server listening on this
  /// stream. Idempotent: every caller gets
  /// the same future, which completes once the listening sockets are closed
  /// and all are handed on: the oldest to be served, the others to be refused
  /// once it [isLate].
  ///
  /// The kernel completes a connection by itself: its client has sent a
  /// request, and closing the listening socket resets it.
  /// They are handed on once the listening sockets are closed: a request
  /// served in between lets others connect behind it.
  Future<void> stopAccepting({
    Duration within = const Duration(seconds: 4),
    int? Function()? room,
    @visibleForTesting int? Function()? queue,
    @visibleForTesting bool? isWindows,
    @visibleForTesting Stopwatch? watch,
  }) {
    if (_stopping case final stopping?) {
      return stopping;
    }
    _isWindows = isWindows ?? Platform.isWindows;
    if (queue != null) {
      _queue = queue;
    }
    if (watch != null) {
      _sinceStop = watch;
    }
    return _stopping = _stopAccepting(within, room ?? OpenFiles().room);
  }

  /// Whether [_takeIn] goes by what `dart:io` does on Windows.
  bool _isWindows = Platform.isWindows;

  /// How many wait to be accepted ([AcceptQueue]).
  late int? Function() _queue = _isWindows
      ? () => null
      : AcceptQueue(address, port).length;

  /// Whether those of the last call are refused from now on, all of them and
  /// for good, with those that waited in line then ([_inLine]): once the server
  /// falls behind ([refuseRest]), or half of the time there was when it ended
  /// has gone by, or no more is left than the refusals take ([_refusals], or
  /// three turns of the event loop as long as the last). Before that the oldest
  /// are served, as long as it goes well.
  ///
  /// It is asked for each request that has been read, and looks at the clock
  /// itself: on a machine that is late a timer waits behind the requests it is
  /// to keep out.
  bool get isLate {
    final lateAt = _lateAt;
    return _isLate || lateAt != null && _sinceStop.elapsed >= lateAt;
  }

  bool _isLate = false;

  /// When the refusals begin, on the clock [_sinceStop]; `null` when nobody
  /// waited.
  Duration? _lateAt;

  /// Whether that says until when who waits is served: how long they have
  /// waited does not.
  bool get hasDeadline => _lateAt != null;

  /// How many the last call took in in turns that were full, and how long
  /// those took: what a connection costs on this machine at this moment.
  int _takenIn = 0;
  Duration _takingIn = Duration.zero;

  /// How long it takes at most to refuse all that wait. To read a request and
  /// to answer it with a `503` takes three to four times as long as to accept
  /// its connection, on a machine at rest and on one that is late.
  Duration get _refusals => _takenIn == 0
      ? Duration.zero
      : _takingIn * (5 * (_waiting.length + _inLine()) / _takenIn);

  Stopwatch _sinceStop = Stopwatch();

  /// From now on it [isLate]: the server has fallen behind, and refused a
  /// request for that.
  ///
  /// Nothing happens where nobody waited when the last call ended: the
  /// requests of the connections there are, are judged as at any other time.
  void refuseRest() => _isLate = _lateAt != null;

  Future<void>? _stopping;
  bool _isLastCall = false;

  /// Completes when no more can be taken in on the last call.
  final Completer<void> _isFull = Completer<void>();

  /// Completes with [finish]: nothing of [stopAccepting] is waited for then.
  final Completer<void> _isFinishing = Completer<void>();

  late int? Function() _room;

  /// How many may wait until the files are looked at again.
  int _roomUntil = 0;

  /// A sixteenth of the room at a time, for the other workers take from it as
  /// well, and at the same moment: up to 16 of them never take more than there
  /// is. What is left once that is less than one is not taken.
  void _lookForRoom() {
    final room = _room() ?? mostWaiting - _waiting.length;
    _roomUntil = math.min(
      mostTakenIn,
      _waiting.length + math.min(room ~/ 16, 512),
    );
  }

  Future<void> _stopAccepting(Duration within, int? Function() room) async {
    final watch = _sinceStop..start();
    _accepting = false;
    // Who is left of a burst stays first in line: one number and one
    // deadline for all.
    _portion?.cancel();
    _portion = null;
    _next?.cancel();
    _room = room;
    _lookForRoom();
    _isLastCall = true;
    if (_waiting.length < _roomUntil) {
      _listenMore();
      final half = within ~/ 2;
      await _takeIn(half < lastCall ? half : lastCall);
    }
    final left = within - watch.elapsed;
    await Future.any([_closeListeners(), _isFinishing.future])
        .timeout(left.isNegative ? Duration.zero : left, onTimeout: () {});
    _isLastCall = false;
    if (_waiting.isEmpty && _inLine() == 0) {
      return;
    }
    final ended = watch.elapsed;
    final half = ended + (within - ended) ~/ 2;
    var last = ended;
    // Those that are served a few at a time, and the next when their requests
    // have been read, and nobody is in line, where whoever is has waited for
    // longer: more at once put a server on a busy machine behind by
    // themselves, and it would refuse all others for that. On Windows, where
    // [_pace] takes a tick of the clock, they are read before any timer.
    final pace = _isWindows ? Duration.zero : _pace;
    while (_waiting.isNotEmpty || _inLine() > 0) {
      final now = watch.elapsed;
      if (now >= within) {
        _letGo();
        break;
      }
      final threeTurns = (now - last) * 3;
      last = now;
      // The moment moves on as the line gets shorter: whoever was late by the
      // last look stays it.
      _isLate = isLate;
      final refusals = _refusals;
      final latest = within - (refusals > threeTurns ? refusals : threeTurns);
      _lateAt = latest < half ? latest : half;
      _isLate = isLate;
      final most = !_isLate
          ? _inLine() > 0
                ? 0
                : portion ~/ 2
          : within - now < threeTurns
          ? _waiting.length
          : refusedAtOnce;
      for (var n = 0; n < most && _waiting.isNotEmpty; n++) {
        _connections.add(_waiting.removeFirst());
      }
      await Future<void>.delayed(isLate ? Duration.zero : pace);
    }
  }

  /// Closes the connections that wait to be handed on.
  void _letGo() {
    for (final connection in _waiting) {
      connection.destroy();
    }
    _waiting.clear();
  }

  /// Accepts until nobody waits, or [atMost] has passed, or there is no room
  /// for more, or somebody else closes the listeners.
  ///
  /// Linux tells how many wait ([_queue]), and is asked every [_turns] turns.
  /// To ask can take milliseconds, in which others connect: when somebody came
  /// lately, one more turn is for those.
  ///
  /// Where nothing tells, it ends after [_turns] in a row in which nobody
  /// came. `dart:io` reports a waiting connection each time that it looks for
  /// what there is, and it looks between the start of a timer and its end: so
  /// where none came in a [_turn] none waited. This holds on a machine that is
  /// late as well, for the order counts and not the clock. (Unless another
  /// isolate on the same port was told and has not accepted it: there Linux is
  /// asked.)
  ///
  /// On Windows a turn takes a tick of the system's clock, 16 ms or 32, in
  /// which somebody comes to every busy server. But a timer fires there only
  /// when no connection is left to report. And `dart:io` has [_acceptedAhead]
  /// connections accepted by the system before the isolate asks: while
  /// somebody waits, as many come in a turn.
  Future<void> _takeIn(Duration atMost) async {
    final watch = _sinceStop;
    final end = watch.elapsed + atMost;
    final nobody = _isWindows ? _acceptedAhead : 1;
    // Turns in a row in which nobody came, and in which few did.
    var quiet = 0;
    var calm = 0;
    var tells = false;
    var isLast = false;
    for (var turns = 1; watch.elapsed < end; turns++) {
      final before = _accepted;
      final began = watch.elapsed;
      await Future.any([Future<void>.delayed(_turn), _isFull.future]);
      if (isLast || _closing != null || _isFull.isCompleted) {
        return;
      }
      final came = _accepted - before;
      if (came >= _reported) {
        _takenIn += came;
        _takingIn += watch.elapsed - began;
      }
      quiet = came < nobody ? quiet + 1 : 0;
      calm = came < _reported ? calm + 1 : 0;
      if (quiet < _turns && turns % _turns != 0) {
        continue;
      }
      final waiting = _queue();
      if (waiting == null) {
        if (quiet >= _turns) {
          return;
        }
      } else if (waiting > 0) {
        tells = true;
        quiet = 0;
      } else if (quiet >= _turns) {
        return;
      } else {
        // Some systems that call themselves Linux (gVisor) say 0 whatever
        // waits: one that has told of nobody yet is believed when few come.
        isLast = tells || calm >= _turns;
      }
    }
  }

  static const Duration _turn = Duration(milliseconds: 1);
  static const int _turns = 4;

  /// How many connections `dart:io` reports to all of the [listeners] of an
  /// isolate before it has accepted one.
  static const int _reported = listeners * _ofOne;

  /// `kMinIssuedAccepts` in the SDK's `eventhandler_win.h`.
  static const int _acceptedAhead = 5;

  Future<void> _closeListeners() {
    Future<void> close() =>
        Future.wait([for (final socket in _subscriptions.keys) socket.close()]);
    // To bind the port while it is being closed could open it anew. `dart:io`
    // is done with that in this turn of the event loop. No end waits for
    // longer: [_bindMore] closes what comes later.
    final binding = _binding?.timeout(Duration.zero, onTimeout: () {});
    return _closing ??=
        (binding == null ? close() : binding.then((_) => close())).then<void>(
          (_) {},
          // Closing a listening socket that is gone already changes nothing:
          // shared by every caller, this future never fails.
          onError: (Object _) {},
        );
  }

  Future<void>? _closing;

  /// Closes the listening sockets, without the last call of
  /// [stopAccepting] unless that has been, and ends the stream of
  /// connections: the server then closes its idle connections. Idempotent: every caller, also one
  /// that calls while another's [finish] is under way, gets the same
  /// future, which completes once it is all done.
  Future<void> finish() => _finishing ??= _finish().then<void>(
    (_) {},
    // Shared by every caller, possibly from different error zones (a
    // stored future that fails gives its error only in the zone it was
    // made in): it never fails. What could (cancelling the listening
    // subscription, closing the stream of connections) changes nothing
    // once the listening socket is closed.
    onError: (Object _) {},
  );

  Future<void>? _finishing;

  Future<void> _finish() async {
    _accepting = false;
    _isFinishing.complete();
    _portion?.cancel();
    _next?.cancel();
    _letGo(); // The server closes them unread anyway.
    await _closeListeners();
    // A copy: those of [_listenLess] take themselves out meanwhile.
    for (final subscription in [..._subscriptions.values]) {
      await subscription.cancel();
    }
    _subscriptions.clear();
    if (!_connections.isClosed) {
      final listening = _connections.hasListener;
      final closed = _connections.close();
      if (listening) {
        await closed;
      } else {
        unawaited(closed);
      }
    }
  }

  @override
  InternetAddress get address => _inner.address;

  @override
  int get port => _inner.port;

  /// [finish]. `ServerEngine.stop` calls that itself on every path, as
  /// [HttpServer.close] need not close a socket given to
  /// [HttpServer.listenOn].
  @override
  Future<ServerSocket> close() async {
    await finish();
    return this;
  }
}
