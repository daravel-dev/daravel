import 'dart:async';
import 'dart:convert';

import 'package:daravel/daravel.dart';

import 'client.dart';
import 'connection.dart';
import 'resp.dart';

/// One stream entry: its id and fields.
typedef _Entry = ({String id, Map<String, String> fields});

/// Server-sent events that survive a reconnect: each one is kept in a
/// Redis stream (`XADD ... MAXLEN ~ maxLength`), its stream id is the
/// event's `id:`, and a client coming back with `Last-Event-ID` first gets
/// what it missed (`XRANGE`), then the live events.
///
/// ```dart
/// router.get('/orders/events', (request) =>
///     Response.sse(Redis.events('orders').since(request)));
///
/// await Redis.events('orders').publish({'id': 7}, event: 'created');
/// ```
///
/// Every listener of a channel in an isolate shares one `XREAD BLOCK`
/// connection, started with the first and closed with the last.
final class RedisEventStream {
  /// Events in the Redis stream [key], trimmed to [maxLength].
  RedisEventStream(this.client, this.key, {this.maxLength = 1000});

  /// The Redis connection.
  final RedisClient client;

  /// The stream (`<REDIS_PREFIX>sse:<channel>` from [Redis.events]).
  final String key;

  /// Events kept for clients that come back (about this many; `~`).
  final int maxLength;

  static final Expando<Map<String, _Tail>> _tails = Expando();

  /// Adds an event; returns its id.
  Future<String> publish(Object? data, {String event = 'update'}) async =>
      (await client.command([
            'XADD',
            key,
            'MAXLEN',
            '~',
            maxLength,
            '*',
            'event',
            event,
            'data',
            jsonEncode(data),
          ]))!
          as String;

  /// The events after the request's `Last-Event-ID`, then live ones; live
  /// ones only without the header.
  Stream<SseEvent> since(Request request) =>
      listen(lastEventId: request.header('last-event-id'));

  /// The events after [lastEventId] (none before them when null), then the
  /// live ones, each once and in order.
  Stream<SseEvent> listen({String? lastEventId}) {
    final tails = _tails[client] ??= {};
    final tail = tails[key] ??= _Tail(client, key, (tail) {
      if (identical(tails[key], tail)) {
        tails.remove(key);
      }
    });
    late final StreamController<SseEvent> out;
    StreamSubscription<_Entry>? live;
    // A header that is no stream id (`abc`, a part over 64 bits) is no
    // header: live events only.
    final from = lastEventId != null && _isId(lastEventId) ? lastEventId : null;
    var last = from;
    var caughtUp = false;
    var ended = false;
    final waiting = <_Entry>[];

    void emit(_Entry entry) {
      try {
        if (last != null && !_after(entry.id, last!)) {
          return; // seen in the catch-up
        }
        last = entry.id;
        final data = entry.fields['data'];
        out.add(
          SseEvent(
            data == null ? null : _decode(data),
            event: entry.fields['event'] ?? 'update',
            id: entry.id,
          ),
        );
      } on Object catch (error, stack) {
        // Never out of the shared tail's listener: an error there was
        // uncaught in the zone of whoever started the tail.
        out.addError(error, stack);
      }
    }

    out = StreamController<SseEvent>(
      onListen: () async {
        live = tail.entries.listen(
          (entry) => caughtUp ? emit(entry) : waiting.add(entry),
          onError: out.addError,
          onDone: () {
            ended = true;
            if (caughtUp) {
              unawaited(out.close());
            }
          },
        );
        try {
          // Live events start after this point; the catch-up reaches it.
          await tail.started;
          if (from != null) {
            final missed =
                (await client.command(['XRANGE', key, '($from', '+']))! as List;
            missed.map(_entry).forEach(emit);
          }
        } on Object catch (error, stack) {
          out.addError(error, stack);
        }
        caughtUp = true;
        waiting
          ..forEach(emit)
          ..clear();
        if (ended) {
          unawaited(out.close());
        }
      },
      onCancel: () async {
        await live?.cancel();
        // Not awaited: its end is told once this is over.
        unawaited(out.close());
      },
    );
    return out.stream;
  }

  static Object? _decode(String data) {
    try {
      return jsonDecode(data);
    } on FormatException {
      return data;
    }
  }

  /// Whether [id] is a stream id Redis could give: `<ms>-<seq>`, each part
  /// decimal digits worth at most 2^64 - 1.
  static bool isStreamId(String id) => _isId(id);

  static bool _isId(String id) {
    final dash = id.indexOf('-');
    return dash > 0 &&
        _isUint64(id.substring(0, dash)) &&
        _isUint64(id.substring(dash + 1));
  }

  static const String _uint64Max = '18446744073709551615';

  static bool _isUint64(String digits) {
    if (digits.isEmpty) {
      return false;
    }
    for (var i = 0; i < digits.length; i++) {
      final c = digits.codeUnitAt(i);
      if (c < 0x30 || c > 0x39) {
        return false;
      }
    }
    final value = _stripZeros(digits);
    return value.length < _uint64Max.length ||
        (value.length == _uint64Max.length && value.compareTo(_uint64Max) <= 0);
  }

  static String _stripZeros(String digits) {
    var start = 0;
    while (start < digits.length - 1 && digits.codeUnitAt(start) == 0x30) {
      start++;
    }
    return digits.substring(start);
  }

  /// Compares two runs of decimal digits as unsigned numbers of any size.
  static int _compareDigits(String a, String b) {
    final x = _stripZeros(a);
    final y = _stripZeros(b);
    return x.length != y.length ? x.length.compareTo(y.length) : x.compareTo(y);
  }

  /// Whether stream id [a] comes after [b]: by milliseconds, then by
  /// sequence, compared as unsigned decimals (a full 64-bit id included,
  /// which `int` cannot hold). An id that is not one (see [isStreamId])
  /// comes after nothing; nothing is thrown.
  static bool streamIdAfter(String a, String b) => _after(a, b);

  static bool _after(String a, String b) {
    if (!_isId(a) || !_isId(b)) {
      return false;
    }
    final aDash = a.indexOf('-');
    final bDash = b.indexOf('-');
    final ms = _compareDigits(a.substring(0, aDash), b.substring(0, bDash));
    return ms > 0 ||
        (ms == 0 &&
            _compareDigits(a.substring(aDash + 1), b.substring(bDash + 1)) > 0);
  }

  static _Entry _entry(Object? raw) {
    final [id, fields] = raw! as List;
    final list = (fields as List?) ?? const [];
    return (
      id: id! as String,
      fields: {
        for (var i = 0; i + 1 < list.length; i += 2)
          '${list[i]}': '${list[i + 1]}',
      },
    );
  }
}

/// The live end of one stream in this isolate: one `XREAD BLOCK` loop for
/// all its listeners.
final class _Tail {
  _Tail(this.client, this.key, this._onIdle) {
    _controller = StreamController<_Entry>.broadcast(
      onListen: () => unawaited(_run()),
      onCancel: _stop,
    );
  }

  final RedisClient client;
  final String key;
  final void Function(_Tail tail) _onIdle;
  late final StreamController<_Entry> _controller;
  final Completer<void> _started = Completer<void>();
  RedisConnection? _connection;

  /// To the master that the slot is on its way to, while the owner says `ASK`.
  RedisConnection? _asked;
  bool _stopped = false;

  Stream<_Entry> get entries => _controller.stream;

  /// Completes once the loop knows where it starts.
  Future<void> get started => _started.future;

  Future<void> _run() async {
    try {
      final newest =
          (await client.command(['XREVRANGE', key, '+', '-', 'COUNT', 1]))!
              as List;
      var last = newest.isEmpty
          ? '0-0'
          : RedisEventStream._entry(newest.first).id;
      _started.complete();
      while (!_stopped) {
        try {
          final connection = _connection ??= await client.dedicated(key: key);
          Object? reply;
          try {
            reply = await _read(connection, last);
          } on RedisCommandException catch (error) {
            final cluster = client;
            if (error.code != 'ASK' || cluster is! RedisClusterClient) {
              rethrow;
            }
            // For this one question: the owner is the owner until it says
            // MOVED.
            final asked = _asked ??= await cluster.dedicatedAt(error, key: key);
            asked.send(['ASKING']).ignore();
            reply = await _read(asked, last);
          }
          if (reply case [[_, final List<Object?> entries], ...]) {
            for (final raw in entries) {
              final entry = RedisEventStream._entry(raw);
              last = entry.id;
              _controller.add(entry);
            }
          }
        } on Object catch (error) {
          if (error is! CacheUnreachableException && !_isElsewhere(error)) {
            rethrow;
          }
          // Gone, or it cannot serve now (it loads its data set after the
          // restart that ended the last connection), or another master of the
          // cluster has the stream.
          await _leave();
          if (!_stopped) {
            await Future<void>.delayed(const Duration(milliseconds: 200));
            await _findMaster();
          }
        }
      }
      // One that opened while it was stopped.
      await _leave();
    } on Object catch (error, stack) {
      if (!_started.isCompleted) {
        _started.completeError(error, stack);
      }
      if (!_stopped) {
        _controller.addError(error, stack);
        // Nothing comes after it: the next listener begins anew.
        unawaited(_controller.close());
        await _stop();
      }
    }
  }

  /// Asks [connection] for what comes after [last].
  Future<Object?> _read(RedisConnection connection, String last) =>
      connection.send([
        'XREAD',
        'BLOCK',
        5000,
        'COUNT',
        100,
        'STREAMS',
        key,
        last,
      ], timeout: const Duration(seconds: 10));

  /// Whether [error] says that the stream moves to another master, or has.
  static bool _isElsewhere(Object error) =>
      error is RedisCommandException &&
      const {'MOVED', 'ASK', 'TRYAGAIN'}.contains(error.code);

  /// Reads the slot map of a cluster again: nothing else may ask for this
  /// slot, and corrects it.
  Future<void> _findMaster() async {
    if (client case final RedisClusterClient cluster) {
      try {
        await cluster.refresh();
      } on CacheUnreachableException {
        // No node answers: the next round asks again.
      }
    }
  }

  Future<void> _stop() async {
    _stopped = true;
    _onIdle(this);
    await _leave();
  }

  Future<void> _leave() async {
    final open = [?_connection, ?_asked];
    _connection = _asked = null;
    for (final connection in open) {
      await connection.close();
    }
  }
}
