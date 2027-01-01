import 'dart:async';
import 'dart:collection';
import 'dart:math';

import 'package:meta/meta.dart';

import '../logging/logger.dart';
import 'request_framing.dart';
import 'server_transport.dart';

/// What became of every connection of a server when it stopped
/// ([ServerEngine.stopCensus]), as its log line says it.
///
/// Each connection that was [open] when the stop began, or was [accepted]
/// after that, has one end, that of its last request:
///
/// ```text
/// open + accepted = answered + refused + idleClosed + neverUsed + gone
///                 + upgraded + droppedWaiting + droppedUnread
///                 + droppedHandling + writeFailed + unresolved
/// ```
///
/// A number is `null` where the engine cannot tell it, `unknown` in the log
/// line: `dart:io` tells them all, a [ServerTransport] what it knows.
final class StopCensus {
  /// The census of one server, or the sum of several.
  const StopCensus({
    required this.engine,
    required this.elapsed,
    required this.isTimedOut,
    this.open,
    this.accepted,
    this.answered,
    this.refused,
    this.idleClosed,
    this.neverUsed,
    this.gone,
    this.upgraded,
    this.droppedWaiting,
    this.droppedUnread,
    this.droppedHandling,
    this.writeFailed,
    this.unresolved,
  });

  /// That of all [parts] together: a number that one of them does not know is
  /// not known, but what the others know as [lost] stays so. They stopped at
  /// the same time, so the longest took as long as all.
  factory StopCensus.sum(Iterable<StopCensus> parts) {
    int? sum(int? Function(StopCensus part) of) {
      var all = 0;
      for (final part in parts) {
        final n = of(part);
        if (n == null) {
          return null;
        }
        all += n;
      }
      return all;
    }

    return _Sum(
      lost: parts.fold(0, (all, part) => all + part.lost),
      wasForced: parts.any((part) => part.wasForced),
      engine: {for (final part in parts) part.engine}.join(', '),
      elapsed: parts.fold(
        Duration.zero,
        (most, part) => part.elapsed > most ? part.elapsed : most,
      ),
      isTimedOut: parts.any((part) => part.isTimedOut),
      open: sum((part) => part.open),
      accepted: sum((part) => part.accepted),
      answered: sum((part) => part.answered),
      refused: sum((part) => part.refused),
      idleClosed: sum((part) => part.idleClosed),
      neverUsed: sum((part) => part.neverUsed),
      gone: sum((part) => part.gone),
      upgraded: sum((part) => part.upgraded),
      droppedWaiting: sum((part) => part.droppedWaiting),
      droppedUnread: sum((part) => part.droppedUnread),
      droppedHandling: sum((part) => part.droppedHandling),
      writeFailed: sum((part) => part.writeFailed),
      unresolved: sum((part) => part.unresolved),
    );
  }

  /// The engine that served: `io`, or the name of its [ServerTransport].
  final String engine;

  /// From the beginning of the stop to its end.
  final Duration elapsed;

  /// Whether [ServeOptions.shutdownTimeout] ended it.
  final bool isTimedOut;

  /// Connections that were open when the stop began.
  final int? open;

  /// Connections accepted after that.
  final int? accepted;

  /// The last request has its answer, whatever the status, written whole.
  final int? answered;

  /// The last request got the `503` of the server itself, written whole.
  final int? refused;

  /// Used before, and closed while they waited for the next request.
  final int? idleClosed;

  /// Closed with nothing ever sent on them, after the server had looked:
  /// browsers and proxies open connections ahead. No loss.
  final int? neverUsed;

  /// Ended by the client, or by what it sent, which was no HTTP.
  final int? gone;

  /// Left HTTP for a WebSocket.
  final int? upgraded;

  /// Closed before the server began to read them.
  final int? droppedWaiting;

  /// Closed before the server took a request up: a part of one had come, or
  /// one behind an answer that did not say it was the last, or nothing had and
  /// the server did not look whether something waits. It does not when the
  /// time was over, the stop was forced or [ServeOptions.drainGrace] is zero.
  final int? droppedUnread;

  /// Closed while the request was handled, or waited for a handler.
  final int? droppedHandling;

  /// Closed in the middle of the answer: the time was over, the client left
  /// or the body failed.
  final int? writeFailed;

  /// Still open when the server ended, with an end nobody knows.
  final int? unresolved;

  /// The names of the ends in [toJson], but for `unresolved`.
  @visibleForTesting
  static const List<String> ends = [
    'answered',
    'refused',
    'idle_closed',
    'never_used',
    'gone',
    'upgraded',
    'dropped_waiting',
    'dropped_unread',
    'dropped_handling',
    'write_failed',
  ];

  /// How many connections were dropped, failed in the write or are
  /// [unresolved], as far as the engine knows.
  int get lost =>
      (droppedWaiting ?? 0) +
      (droppedUnread ?? 0) +
      (droppedHandling ?? 0) +
      (writeFailed ?? 0) +
      (unresolved ?? 0);

  /// Whether somebody may have got no answer: some are [lost], or requests
  /// may have been cut off and the engine cannot say how many.
  bool get hasLosses => lost > 0 || droppedHandling == null;

  /// Whether requests were cut off because the time was over.
  @internal
  bool get wasForced => isTimedOut && hasLosses;

  /// The sentence of the log line.
  String get summary {
    String many(int? n) => n == null ? 'unknown' : '$n';
    final known =
        droppedWaiting != null &&
        droppedUnread != null &&
        droppedHandling != null &&
        writeFailed != null &&
        unresolved != null;
    return 'open ${many(open)}, accepted ${many(accepted)}: '
        'answered ${many(answered)}, refused ${many(refused)}, '
        '${known
            ? 'lost $lost'
            : lost > 0
            ? 'known as lost $lost'
            : 'lost unknown'}';
  }

  /// Writes it to [logger] as one line that begins with [what], with [more]
  /// among its fields: a warning when it [hasLosses], or is not that of all
  /// workers because the [missing] ones said nothing.
  @internal
  void logTo(
    Logger logger,
    String what, {
    Map<String, Object?> more = const {},
    List<int> missing = const [],
  }) {
    final message = '$what: $summary';
    final context = {...toJson(), ...more};
    if (missing.isNotEmpty) {
      logger.warning(
        '$message; nothing is known of the connections of '
        '${missing.length == 1 ? 'worker' : 'workers'} ${missing.join(', ')}',
        context,
      );
    } else if (hasLosses) {
      logger.warning(message, context);
    } else {
      logger.info(message, context);
    }
  }

  /// The fields of the log line.
  Map<String, Object?> toJson() {
    Object known(int? n) => n ?? 'unknown';
    return {
      'engine': engine,
      'elapsed_ms': elapsed.inMilliseconds,
      'timed_out': isTimedOut,
      'open': known(open),
      'accepted': known(accepted),
      'answered': known(answered),
      'refused': known(refused),
      'idle_closed': known(idleClosed),
      'never_used': known(neverUsed),
      'gone': known(gone),
      'upgraded': known(upgraded),
      'dropped_waiting': known(droppedWaiting),
      'dropped_unread': known(droppedUnread),
      'dropped_handling': known(droppedHandling),
      'write_failed': known(writeFailed),
      'unresolved': known(unresolved),
    };
  }
}

/// [StopCensus.sum]. Its numbers do not tell what is [lost]: that of a worker
/// which knows is in none of them when another one does not.
final class _Sum extends StopCensus {
  const _Sum({
    required this.lost,
    required this.wasForced,
    required super.engine,
    required super.elapsed,
    required super.isTimedOut,
    super.open,
    super.accepted,
    super.answered,
    super.refused,
    super.idleClosed,
    super.neverUsed,
    super.gone,
    super.upgraded,
    super.droppedWaiting,
    super.droppedUnread,
    super.droppedHandling,
    super.writeFailed,
    super.unresolved,
  });

  @override
  final int lost;

  /// Of a worker whose own time was over, and not when it was over in one and
  /// another lost something.
  @override
  final bool wasForced;
}

/// How a connection ended: see the fields of [StopCensus].
@internal
enum ConnectionEnd {
  answered,
  refused,
  idleClosed,
  neverUsed,
  gone,
  upgraded,
  droppedWaiting,
  droppedUnread,
  droppedHandling,
  writeFailed,
}

/// The connections of a `dart:io` server that are open, and from the
/// beginning of a stop how those ended that are not any more.
///
/// A connection enters as it is accepted and leaves with its `destroy()`,
/// which every way ends in that `dart:io` has. Outside of a stop nothing else
/// is done with it.
@internal
final class OpenConnections {
  final LinkedList<RequestFramingSocket> _open =
      LinkedList<RequestFramingSocket>();

  /// How many are open.
  int get length => _open.length + lingering;

  /// How many of them `dart:io` has let go of with their answer out, and only
  /// read on for a client that is still sending. For a stop they are answered.
  int lingering = 0;

  /// Whether a stop has begun, and has not ended.
  bool get isCounting => _isCounting;
  bool _isCounting = false;

  /// Whether those that are closed now are in use: a request is handled on
  /// each, or its answer is written.
  bool isCuttingOff = false;

  /// Whether those that are closed now may have sent something that nobody
  /// has read. Not by the idle timeout, which has waited for long, nor once
  /// the server has looked.
  bool mayBeUnread = false;

  int _openAtStop = 0;
  int _accepted = 0;
  final List<int> _ended = List<int>.filled(ConnectionEnd.values.length, 0);

  /// [connection] was accepted.
  void add(RequestFramingSocket connection) {
    _open.add(connection);
    if (_isCounting) {
      _accepted++;
    }
  }

  /// The answers being written that no request in flight waits for, or that
  /// `dart:io` has let go of, each with its connection.
  final Map<Future<void>, RequestFramingSocket> _early = Map.identity();
  Completer<void>? _earlyWritten;

  /// [answer] is on its way to [connection]: see [earlyWritten].
  void writes(RequestFramingSocket connection, Future<void> answer) {
    _early[answer] = connection;
    void end() {
      _early.remove(answer);
      if (_early.isEmpty) {
        _earlyWritten?.complete();
        _earlyWritten = null;
      }
    }

    answer.then((_) => end(), onError: (Object _) => end());
  }

  /// Waits until the answers that [writes] was told of are written, or have
  /// failed, but no longer than [within], and not once [unless] completes.
  /// Whether none is left.
  Future<bool> earlyWritten({
    required Duration within,
    required Future<void> unless,
  }) async {
    if (_early.isNotEmpty) {
      final written = _earlyWritten = Completer<void>();
      await Future.any([written.future, unless])
          .timeout(within, onTimeout: () {});
    }
    return _early.isEmpty;
  }

  /// Closes the connections whose answers [writes] was told of and that are
  /// not written.
  void cutEarly() {
    for (final connection in _early.values.toList()) {
      connection.destroy();
    }
  }

  /// The stop begins.
  void begin() {
    _isCounting = true;
    _openAtStop = length;
    _ended[ConnectionEnd.answered.index] += lingering;
  }

  /// One ended as [end], and not as [before], as was thought.
  void count(ConnectionEnd? end, {ConnectionEnd? before}) {
    if (before != null) {
      _ended[before.index]--;
    }
    if (end != null) {
      _ended[end.index]++;
    }
  }

  /// The stop has ended, after [elapsed]. What is open yet ended as its last
  /// request did, if that is known.
  StopCensus end({required Duration elapsed, required bool isTimedOut}) {
    for (final connection in _open) {
      count(connection.lastEnd);
    }
    _isCounting = false;
    int ended(ConnectionEnd end) => _ended[end.index];
    return StopCensus(
      engine: 'io',
      elapsed: elapsed,
      isTimedOut: isTimedOut,
      open: _openAtStop,
      accepted: _accepted,
      answered: ended(.answered),
      refused: ended(.refused),
      idleClosed: ended(.idleClosed),
      neverUsed: ended(.neverUsed),
      gone: ended(.gone),
      upgraded: ended(.upgraded),
      droppedWaiting: ended(.droppedWaiting),
      droppedUnread: ended(.droppedUnread),
      droppedHandling: ended(.droppedHandling),
      writeFailed: ended(.writeFailed),
      unresolved: _openAtStop + _accepted - _ended.fold(0, (sum, n) => sum + n),
    );
  }
}

/// What is known here of the connections of a [ServerTransport] while the
/// server stops: they are its own, and what it does not tell stays unknown.
///
/// An answer counts as it is given to the transport whole, if it is the last
/// on its connection.
///
/// The transport is asked in the middle of a stop and of an answer, and only
/// for a line in the log. So one that throws is asked no more, neither the stop
/// nor the answer hears of it, and nothing is known of its connections.
@internal
final class TransportEnds {
  ServerTransportCounted? _counted;
  bool _hasThrown = false;
  bool _isCounting = false;
  int? _open;
  int _answered = 0;
  int _refused = 0;
  int _upgraded = 0;
  int _webSockets = 0;

  /// Those that have left the transport to become WebSockets, and are none of
  /// the server's yet. A stop may begin in between.
  final Set<ServerTransportExchange> _leaving = {};

  /// How many of them, counted as upgraded when the stop began, became none.
  int _notUpgraded = 0;
  int? _droppedHandling;
  int? _unresolved;

  /// The stop of [listener] begins, with so many [webSockets] open.
  void begin(ServerTransportListener listener, {required int webSockets}) {
    _isCounting = true;
    _upgraded = _webSockets = webSockets + _leaving.length;
    if (listener is ServerTransportCounted) {
      _counted = listener;
      _ask((counted) => counted.stopBegins());
      _open = _ask((counted) => counted.connections + _webSockets);
    }
  }

  /// The connection of [exchange] leaves HTTP.
  void leavesHttp(ServerTransportExchange exchange) {
    if (!_isCounting) {
      _leaving.add(exchange);
    }
  }

  /// It is a WebSocket of the server now, or closed.
  void hasLeftHttp(ServerTransportExchange exchange) =>
      _leaving.remove(exchange);

  /// What [of] says, or `null` when there is nobody to ask, or it throws.
  T? _ask<T>(T Function(ServerTransportCounted counted) of) {
    final counted = _counted;
    if (counted == null) {
      return null;
    }
    try {
      return of(counted);
    } on Object {
      _hasThrown = true;
      _counted = null;
      return null;
    }
  }

  /// The server's own `503` is about to answer [exchange].
  void refuses(ServerTransportExchange exchange) {
    if (_isCounting) {
      _ask((counted) => counted.refuses(exchange));
    }
  }

  /// The last request of a connection, [exchange], ended as [end].
  void count(ServerTransportExchange exchange, ConnectionEnd end) {
    if (_isCounting && end != .upgraded && _leaving.contains(exchange)) {
      _upgraded--;
      _notUpgraded++;
      return;
    }
    if (!_isCounting ||
        (_ask((counted) => counted.hasLeft(exchange)) ?? false)) {
      return;
    }
    switch (end) {
      case .answered:
        _answered++;
      case .refused:
        _refused++;
      case .upgraded when !_leaving.contains(exchange):
        _upgraded++;
      default:
        break;
    }
  }

  /// All that is open yet is about to be closed, with [inFlight] requests
  /// that have not ended. It [isEarly] when the stop was forced or its time
  /// was over: a transport that tells nothing may then hold requests that
  /// nobody here has heard of.
  void cutOff({required int inFlight, required bool isEarly}) {
    _isCounting = false;
    if (_counted != null) {
      final unanswered = _droppedHandling = _ask((of) => of.unanswered);
      final connections = _ask((of) => of.connections);
      if (unanswered != null && connections != null) {
        _unresolved = max(0, connections - unanswered);
      }
    } else if (inFlight == 0 && !isEarly) {
      _droppedHandling = 0;
    }
  }

  /// The stop of [engine] has ended, after [elapsed].
  StopCensus end({
    required String engine,
    required Duration elapsed,
    required bool isTimedOut,
  }) {
    final counted = _ask(
      (counted) => counted.stopCensus(
        engine: engine,
        elapsed: elapsed,
        isTimedOut: isTimedOut,
      ),
    );
    if (_hasThrown) {
      return StopCensus(
        engine: engine,
        elapsed: elapsed,
        isTimedOut: isTimedOut,
      );
    }
    if (counted != null) {
      // The WebSockets of before had left the transport.
      return StopCensus.sum([
        counted,
        StopCensus(
          engine: engine,
          elapsed: elapsed,
          isTimedOut: isTimedOut,
          open: _webSockets,
          accepted: 0,
          answered: 0,
          refused: 0,
          idleClosed: 0,
          neverUsed: 0,
          gone: 0,
          upgraded: _webSockets - _notUpgraded,
          droppedWaiting: 0,
          droppedUnread: 0,
          droppedHandling: 0,
          writeFailed: _notUpgraded,
          unresolved: 0,
        ),
      ]);
    }
    return StopCensus(
      engine: engine,
      elapsed: elapsed,
      isTimedOut: isTimedOut,
      open: _open,
      answered: _answered,
      refused: _refused,
      upgraded: _upgraded,
      droppedHandling: _droppedHandling,
      // Known, though the transport tells nothing of its own.
      writeFailed: _notUpgraded == 0 ? null : _notUpgraded,
      unresolved: _unresolved,
    );
  }
}
