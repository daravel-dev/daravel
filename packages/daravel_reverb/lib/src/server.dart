import 'dart:async';
import 'dart:math';

import 'package:daravel/daravel.dart';

/// The key of `reverb:restart`, in the queue's signal store
/// (`QUEUE_SIGNAL_STORE`), as `queue:restart`'s: epoch milliseconds.
const String reverbRestartKey = 'daravel:reverb:restart';

/// The application factory `reverb:start` serves: [createApp]'s
/// application with only its Pusher server under [path] (and
/// `/broadcasting/auth` when [auth]), the health probes and `/metrics`
/// ([Application.serveBroadcastingOnly]).
///
/// The closure captures [createApp] (a top-level function) and plain
/// values, so the supervisor can send it to its worker isolates.
ApplicationFactory reverbServer(
  ApplicationFactory createApp, {
  String path = '',
  bool auth = false,
  bool debug = false,
}) =>
    () => createApp()
      // Every client is a WebSocket, which only dart:io serves: with
      // another DARAVEL_ENGINE, set for the application's own server,
      // each would be refused (#762).
      ..overrideEnv(const {'DARAVEL_ENGINE': ServeOptions.ioEngine})
      ..serveBroadcastingOnly(path: path, auth: auth, debug: debug);

/// Asks every `reverb:start` isolate, in every process sharing the signal
/// store, to restart: `reverb:restart`. Returns false when the queue has
/// no signal store.
Future<bool> requestReverbRestart(Application app) async {
  final signals = app.container.make<QueueManager>().signalStore;
  if (signals == null) {
    return false;
  }
  await signals.store.put(
    reverbRestartKey,
    DateTime.now().toUtc().millisecondsSinceEpoch,
  );
  return true;
}

/// Watches [reverbRestartKey] for an isolate of `reverb:start`: it reads
/// the key when it starts, and each [poll] (wall clock) again; once the
/// key holds another value than at the start (and not none), it waits a
/// random moment within [spread], so the isolates do not all go at once,
/// and calls [Application.restart] (the connections closed over
/// `REVERB_DRAIN_SPREAD`, the worker spawned again).
///
/// The values are compared, not their times, as Laravel Reverb does: the
/// time comes from the clock of the machine that ran `reverb:restart`,
/// which a server sharing the signal store need not agree with.
final class ReverbRestartWatcher {
  /// A watcher of [app]'s signals.
  ReverbRestartWatcher(
    this.app,
    this.signals, {
    this.poll = const Duration(seconds: 1),
    this.spread = const Duration(seconds: 2),
    this.onRestart,
    Random? random,
  }) : _random = random ?? Random();

  /// What a request does instead of [Application.restart] (which ends this
  /// isolate's server): with several isolates, the supervisor's rolling
  /// restart, after which it keeps watching, the new value as its start.
  final Future<void> Function()? onRestart;

  /// The application to restart.
  final Application app;

  /// The queue's signal store.
  final CacheStore signals;

  /// How often the key is read.
  final Duration poll;

  /// The most an isolate waits before it restarts.
  final Duration spread;

  final Random _random;
  Timer? _timer;

  /// The key's value when watching started, once read: until then no value
  /// is a request (a store down at the start must not make the value
  /// already there look new).
  Future<({Object? value})?>? _atStart;
  bool _reading = false;

  /// [stop] was called: a check under way does nothing more after its next
  /// `await` (no restart, no poll armed again).
  bool _stopped = false;

  /// Whether it watches.
  bool get watching => _timer != null;

  /// Starts watching; the restart requested before (the key's value now)
  /// is ignored.
  void start() {
    _stopped = false;
    _atStart ??= _read();
    _arm();
  }

  void _arm() {
    if (!_stopped) {
      _timer ??= Timer.periodic(poll, (_) => unawaited(_check()));
    }
  }

  /// The most reads that are given up and have not ended: each may keep a
  /// connection of the store.
  static const int _mostHanging = 3;
  int _hanging = 0;

  /// Whether the log has it that no more reads are made; until one succeeds.
  bool _told = false;

  /// The key's value. A read that takes longer than ten polls has failed: a
  /// store on a line that is dead without a word may never answer it, and
  /// no poll reads while one does. With [_mostHanging] of them, none does
  /// until one of those ends.
  Future<Object?> _get() async {
    final read = signals.get(reverbRestartKey);
    final value = await read.timeout(
      poll * 10,
      onTimeout: () {
        _hanging++;
        read.whenComplete(() => _hanging--).ignore();
        if (_hanging == _mostHanging && !_told) {
          _told = true;
          app.logger.warning(
            'reverb:restart signal not readable: $_mostHanging reads have no '
            'answer. The next one waits until one of them ends; until then '
            'reverb:restart does nothing here.',
          );
        }
        throw TimeoutException('No answer', poll * 10);
      },
    );
    _told = false;
    return value;
  }

  /// The key's value (null when never set), or null when it cannot be
  /// read.
  Future<({Object? value})?> _read() async {
    try {
      return (value: await _get());
    } on Object catch (error) {
      app.logger.debug('reverb:restart signal not readable: $error');
      return null;
    }
  }

  /// Stops watching (shutdown), also a restart waiting out its spread.
  void stop() {
    _stopped = true;
    _pause();
  }

  void _pause() {
    _timer?.cancel();
    _timer = null;
  }

  Future<void> _check() async {
    if (_reading || _hanging >= _mostHanging) {
      return;
    }
    _reading = true;
    try {
      final start = await _atStart;
      if (_stopped) {
        return;
      }
      if (start == null) {
        // The value at the start is still unknown: read it again now, and
        // take nothing as a request until it is known. It may have been
        // the last read that was free to hang.
        if (_hanging < _mostHanging) {
          _atStart = _read();
        }
        return;
      }
      final before = start.value;
      final Object? requested;
      try {
        requested = await _get();
      } on Object catch (error) {
        // The store is down: try again at the next poll.
        app.logger.debug('reverb:restart signal not readable: $error');
        return;
      }
      if (_stopped || requested == null || requested == before || !watching) {
        return;
      }
      // No polls while this request is handled; [stop] in the meantime
      // ends it (it used to restart anyway and arm the poll again).
      _pause();
      final wait = spread.inMilliseconds <= 0
          ? Duration.zero
          : Duration(milliseconds: _random.nextInt(spread.inMilliseconds));
      app.logger.info(
        'reverb:restart requested; restarting in ${wait.inMilliseconds} ms.',
      );
      await Future<void>.delayed(wait);
      if (_stopped) {
        return;
      }
      final instead = onRestart;
      if (instead != null) {
        try {
          await instead();
        } on Object catch (error) {
          app.logger.error('reverb:restart failed: $error');
        }
        // Handled (or logged): this value is no request any more.
        _atStart = Future.value((value: requested));
        _arm();
        return;
      }
      try {
        await app.restart();
      } on Object catch (error) {
        // Not restarted: keep watching, and try again at the next poll
        // (the value still differs from the one at the start).
        app.logger.error('reverb:restart failed: $error');
        _arm();
      }
    } finally {
      _reading = false;
    }
  }
}
