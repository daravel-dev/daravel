import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart' hide HttpException;
import 'package:test/test.dart';

/// [ServerEngine.stopCensus] on a [ServerTransport]: what it knows, and
/// `unknown` for the rest.
void main() {
  late ServerEngine engine;
  late MemoryHandler log;
  late List<Completer<void>> held;
  late _Transport transport;

  setUp(() => held = []);

  Future<void> serve({
    bool isCounted = true,
    Duration shutdownTimeout = const Duration(seconds: 5),
    Duration drainDelay = Duration.zero,
    int? maxInFlight,
  }) async {
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.critical)
        .withHttpEngine('counted', (_) => transport = _Transport(isCounted))
        .withRouting(
          apiPrefix: '',
          api: (router) => router
            ..get('/ping', (_) => 'pong')
            ..get('/hold', (_) async {
              final hold = Completer<void>();
              held.add(hold);
              await hold.future;
              return 'held';
            })
            ..ws('/ws', (_, _) {}),
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    engine = ServerEngine(
      app,
      ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        engine: 'counted',
        shutdownTimeout: shutdownTimeout,
        drainDelay: drainDelay,
        drainGrace: Duration.zero,
        maxInFlight: maxInFlight,
      ),
      kernel: app.kernel,
      logger: Logger(handlers: [log = MemoryHandler()]),
    );
    await engine.start();
    addTearDown(() => engine.stop(force: true));
  }

  /// Until the requests that have their answers have ended.
  Future<void> idle() async {
    while (engine.inFlight > 0) {
      await Future<void>.delayed(Duration.zero);
    }
  }

  /// What the line of the stop says, but for the time it took.
  Map<String, Object?> said(LogLevel level) {
    final line = log.records.singleWhere(
      (record) => record.context.containsKey('open'),
    );
    expect(line.context, engine.stopCensus!.toJson());
    expect(line.level, level);
    return {...line.context}..remove('elapsed_ms');
  }

  const unknown = {
    'accepted': 'unknown',
    'idle_closed': 'unknown',
    'never_used': 'unknown',
    'gone': 'unknown',
    'dropped_waiting': 'unknown',
    'dropped_unread': 'unknown',
    'write_failed': 'unknown',
  };

  test('one that counts its connections: what was open, answered and '
      'refused', () async {
    await serve(drainDelay: const Duration(milliseconds: 300), maxInFlight: 1);
    transport.connections = 4;
    // Before the stop, and it keeps its connection: none of its ends.
    await transport.ask('/ping');
    await idle();
    final slow = transport.ask('/hold');
    final stopping = engine.stop();
    expect((await transport.ask('/ping')).status, 503);
    held.single.complete();
    expect((await slow).status, 200);
    await idle();
    expect((await transport.ask('/ping')).status, 200);
    transport.connections = 0;
    await stopping;
    expect(said(.info), {
      ...unknown,
      'engine': 'counted',
      'timed_out': false,
      'open': 4,
      'answered': 2,
      'refused': 1,
      'upgraded': 0,
      'dropped_handling': 0,
      'unresolved': 0,
    });
  });

  test('one that follows each connection to its end is believed, and hears '
      'who is refused', () async {
    await serve(drainDelay: const Duration(milliseconds: 300), maxInFlight: 1);
    transport
      ..connections = 4
      ..census = (engine, elapsed, {required isTimedOut}) => StopCensus(
        engine: engine,
        elapsed: elapsed,
        isTimedOut: isTimedOut,
        open: 4,
        accepted: 1,
        answered: 2,
        refused: 1,
        idleClosed: 1,
        neverUsed: 1,
        gone: 0,
        upgraded: 0,
        droppedWaiting: 0,
        droppedUnread: 0,
        droppedHandling: 0,
        writeFailed: 0,
        unresolved: 0,
      );
    final slow = transport.ask('/hold');
    // Before the stop nobody asks for it.
    expect((await transport.ask('/before')).status, 503);
    expect(transport.stops, 0);
    expect(transport.refused, isEmpty);
    final stopping = engine.stop();
    expect((await transport.ask('/ping')).status, 503);
    held.single.complete();
    expect((await slow).status, 200);
    await stopping;
    expect(transport.stops, 1);
    expect(transport.refused, ['/ping']);
    expect(said(.info), {
      'engine': 'counted',
      'timed_out': false,
      'open': 4,
      'accepted': 1,
      'answered': 2,
      'refused': 1,
      'idle_closed': 1,
      'never_used': 1,
      'gone': 0,
      'upgraded': 0,
      'dropped_waiting': 0,
      'dropped_unread': 0,
      'dropped_handling': 0,
      'write_failed': 0,
      'unresolved': 0,
    });
  });

  test('a client that left before its answer has none', () async {
    await serve();
    transport.connections = 1;
    final slow = transport.ask('/hold', hasLeft: true);
    final stopping = engine.stop();
    held.single.complete();
    await slow;
    transport.connections = 0;
    await stopping;
    expect(engine.stopCensus!.answered, 0);
  });

  test('an answer that could not be written is none', () async {
    await serve();
    transport.connections = 1;
    final slow = transport.ask('/hold', fails: true);
    final stopping = engine.stop();
    held.single.complete();
    await slow;
    transport.connections = 0;
    await stopping;
    expect(engine.stopCensus!.answered, 0);
  });

  for (final isForced in [true, false]) {
    test('the requests that ${isForced ? 'a forced stop' : 'its time'} cut '
        'off were dropped, and the other connections are unresolved', () async {
      await serve(shutdownTimeout: const Duration(milliseconds: 200));
      transport
        ..connections = 3
        ..closes = false;
      final cut = [transport.ask('/hold'), transport.ask('/hold')];
      await engine.stop(force: isForced);
      expect(said(.warning), {
        ...unknown,
        'engine': 'counted',
        'timed_out': !isForced,
        'open': 3,
        'answered': 0,
        'refused': 0,
        'upgraded': 0,
        'dropped_handling': 2,
        'unresolved': 1,
      });
      // They go on, and answer nobody: the census stays.
      final before = engine.stopCensus!.toJson();
      for (final hold in held) {
        hold.complete();
      }
      await Future.wait(cut);
      expect(engine.stopCensus!.toJson(), before);
    });
  }

  for (final isForced in [true, false]) {
    test(
      'a request that comes after ${isForced ? 'a forced stop' : 'its time'} '
      'gets its 503, and the log says why',
      () async {
        await serve(shutdownTimeout: const Duration(milliseconds: 200));
        transport
          ..connections = 1
          ..closes = false;
        final cut = transport.ask('/hold');
        await engine.stop(force: isForced);
        expect((await transport.ask('/ping')).status, 503);
        expect(
          log.records.map((record) => record.message),
          contains(
            startsWith(
              'Load shedding: ${isForced ? 'the stop is forced' : 'the time of '
                        'the stop is over (SHUTDOWN_TIMEOUT)'}; '
              'refused GET /ping with 503',
            ),
          ),
        );
        held.single.complete();
        await cut;
      },
    );
  }

  /// The numbers are for a line in the log. Who asks for them must not take an
  /// answer from a client, nor the end from a stop.
  for (final (:member, :isCut) in [
    (member: 'stopBegins', isCut: false),
    (member: 'connections', isCut: false),
    (member: 'refuses', isCut: false),
    (member: 'hasLeft', isCut: false),
    (member: 'unanswered', isCut: true),
    (member: 'stopCensus', isCut: false),
  ]) {
    test('one whose $member throws serves and stops as ever, and nothing is '
        'known of its connections', () async {
      await serve(
        drainDelay: const Duration(milliseconds: 300),
        maxInFlight: 1,
      );
      transport.throwsIn = member;
      final slow = transport.ask('/hold');
      final stopping = engine.stop();
      expect((await transport.ask('/ping')).status, 503);
      if (isCut) {
        await engine.stop(force: true);
      }
      held.single.complete();
      expect((await slow).status, 200);
      await stopping.timeout(const Duration(seconds: 10));
      expect(transport.isForcedClosed, isTrue);
      expect(said(.warning), {
        ...unknown,
        'engine': 'counted',
        'timed_out': false,
        'open': 'unknown',
        'answered': 'unknown',
        'refused': 'unknown',
        'upgraded': 'unknown',
        'dropped_handling': 'unknown',
        'unresolved': 'unknown',
      });
      // No request heard of it.
      expect(
        log.records.where(
          (record) => record.level.index > LogLevel.warning.index,
        ),
        isEmpty,
      );
    });
  }

  test('one that does not count: unknown', () async {
    await serve(isCounted: false);
    final slow = transport.ask('/hold');
    final stopping = engine.stop();
    held.single.complete();
    await slow;
    await stopping;
    expect(said(.info), {
      ...unknown,
      'engine': 'counted',
      'timed_out': false,
      'open': 'unknown',
      'answered': 1,
      'refused': 0,
      'upgraded': 0,
      // Nothing was in flight at the end.
      'dropped_handling': 0,
      'unresolved': 'unknown',
    });
  });

  for (final isForced in [true, false]) {
    test(
      'one that does not count, ${isForced ? 'forced to its end' : 'whose '
                'time is over'} with no request in flight: a warning, for it may '
      'hold what nobody has heard of',
      () async {
        await serve(
          isCounted: false,
          shutdownTimeout: const Duration(milliseconds: 200),
        );
        transport.closes = false;
        await transport.ask('/ping');
        await idle();
        await engine.stop(force: isForced);
        expect(
          said(.warning),
          allOf(
            containsPair('timed_out', !isForced),
            containsPair('dropped_handling', 'unknown'),
          ),
        );
      },
    );
  }

  test('what the sentence says of the losses', () {
    String summary({int? handling, int? rest}) => StopCensus(
      engine: 'x',
      elapsed: Duration.zero,
      isTimedOut: false,
      droppedWaiting: rest,
      droppedUnread: rest,
      droppedHandling: handling,
      writeFailed: rest,
      unresolved: rest,
    ).summary.split(', ').last;
    expect(summary(handling: 0, rest: 0), 'lost 0');
    expect(summary(handling: 2, rest: 0), 'lost 2');
    expect(summary(handling: 2), 'known as lost 2');
    // Not that there are none.
    expect(summary(handling: 0), 'lost unknown');
    expect(summary(), 'lost unknown');
  });

  test('the time that was over in one worker cut nothing off in another', () {
    StopCensus worker({required bool isTimedOut, required int writeFailed}) =>
        StopCensus(
          engine: 'io',
          elapsed: Duration.zero,
          isTimedOut: isTimedOut,
          droppedHandling: 0,
          writeFailed: writeFailed,
        );
    final late = worker(isTimedOut: true, writeFailed: 0);
    final lossy = worker(isTimedOut: false, writeFailed: 1);
    final sum = StopCensus.sum([late, lossy]);
    expect(sum.isTimedOut, isTrue);
    expect(sum.lost, 1);
    expect(sum.wasForced, isFalse);
    expect(StopCensus.sum([sum, lossy]).wasForced, isFalse);
    final cut = worker(isTimedOut: true, writeFailed: 1);
    expect(StopCensus.sum([sum, cut]).wasForced, isTrue);
  });

  test('what one worker knows as lost stays so beside one that knows '
      'nothing', () {
    // One serves through a transport that does not count, and the other with
    // `dart:io`, as when the transport cannot bind there.
    const silent = StopCensus(
      engine: 'x',
      elapsed: Duration.zero,
      isTimedOut: false,
      droppedHandling: 0,
    );
    const io = StopCensus(
      engine: 'io',
      elapsed: Duration.zero,
      isTimedOut: false,
      droppedWaiting: 0,
      droppedUnread: 3,
      droppedHandling: 0,
      writeFailed: 0,
      unresolved: 0,
    );
    for (final parts in [
      [silent, io],
      [io, silent],
    ]) {
      final sum = StopCensus.sum(parts);
      expect(sum.droppedUnread, isNull);
      expect(sum.lost, 3);
      expect(sum.hasLosses, isTrue);
      expect(sum.summary, endsWith(', known as lost 3'));
      // Also in the sum of sums.
      expect(StopCensus.sum([sum, silent]).lost, 3);
    }
    expect(StopCensus.sum([io, io]).lost, 6);
  });

  for (final knows in ['nothing', 'its connections', 'every end']) {
    test('an upgrade that fails after the stop came into it is none, on a '
        'transport that knows $knows', () async {
      addTearDown(() => ServerEngine.webSocketUpgradeOverride = null);
      final taken = Completer<void>();
      final fails = Completer<void>();
      ServerEngine.webSocketUpgradeOverride =
          (
            request, {
            compression = CompressionOptions.compressionDefault,
            maxPayloadLength,
          }) async {
            await request.response.detachSocket();
            taken.complete();
            await fails.future;
            throw const SocketException('no');
          };
      await serve(isCounted: knows != 'nothing');
      if (knows == 'every end') {
        transport.census = (engine, elapsed, {required isTimedOut}) =>
            StopCensus(
              engine: engine,
              elapsed: elapsed,
              isTimedOut: isTimedOut,
              open: 0,
              accepted: 0,
              answered: 0,
              refused: 0,
              idleClosed: 0,
              neverUsed: 0,
              gone: 0,
              upgraded: 0,
              droppedWaiting: 0,
              droppedUnread: 0,
              droppedHandling: 0,
              writeFailed: 0,
              unresolved: 0,
            );
      }
      await transport.upgrade('/ws');
      await taken.future;
      final stopping = engine.stop();
      fails.complete();
      await stopping;
      final census = engine.stopCensus!;
      expect(census.upgraded, 0);
      expect(census.open, knows == 'nothing' ? null : 1);
      // Whatever the transport knows: this one got no answer.
      expect(census.lost, 1);
      expect(census.hasLosses, isTrue);
      if (knows == 'every end') {
        expect(census.writeFailed, 1);
        expect(census.unresolved, 0);
      }
    });
  }

  test('one that does not count, with a request cut off: a warning, for '
      'nobody knows', () async {
    await serve(isCounted: false);
    final cut = transport.ask('/hold');
    await engine.stop(force: true);
    expect(
      said(.warning),
      allOf(
        containsPair('dropped_handling', 'unknown'),
        containsPair('unresolved', 'unknown'),
      ),
    );
    held.single.complete();
    await cut;
  });
}

final class _Transport implements ServerTransport {
  _Transport(this.isCounted);

  final bool isCounted;
  int connections = 0;

  /// Whether its close ends once every request has its answer.
  bool closes = true;
  final Set<_Exchange> open = {};

  /// How often it heard that the server stops, which requests were sent away,
  /// and what it tells of its connections.
  int stops = 0;
  final List<String> refused = [];
  StopCensus Function(String, Duration, {required bool isTimedOut})? census;

  /// The member of its listener that fails, and whether that was closed.
  String? throwsIn;
  bool isForcedClosed = false;

  void _fails(String member) {
    if (member == throwsIn) {
      throw StateError('$member failed');
    }
  }

  late void Function(ServerTransportExchange exchange) _onExchange;

  Future<ServerTransportResponse> ask(
    String target, {
    bool hasLeft = false,
    bool fails = false,
  }) {
    final exchange = _Exchange(
      this,
      Uri.parse(target),
      hasLeft: hasLeft,
      fails: fails,
    );
    open.add(exchange);
    _onExchange(exchange);
    return exchange.answer.future;
  }

  /// Asks for a WebSocket on [target], on a connection of the system.
  Future<void> upgrade(String target) async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final client = await Socket.connect(server.address, server.port);
    addTearDown(client.destroy);
    client.done.ignore();
    // Closed by the server.
    // ignore: close_sinks
    final socket = await server.first;
    _onExchange(_Handshake(this, Uri.parse(target), socket));
  }

  @override
  ServerTransportInfo get info => const ServerTransportInfo(
    package: 'fake',
    version: '1.0.0',
    backend: 'none',
    backendVersion: '0',
    platform: 'test',
  );

  @override
  Future<String?> unavailableReason() async => null;

  @override
  Future<ServerTransportListener> bind(
    ServeOptions options,
    void Function(ServerTransportExchange exchange) onExchange,
  ) async {
    _onExchange = onExchange;
    return isCounted ? _CountedListener(this) : _Listener(this);
  }
}

base class _Listener implements ServerTransportListener {
  _Listener(this.transport);

  final _Transport transport;

  @override
  InternetAddress get address => InternetAddress.loopbackIPv4;

  @override
  int get port => 4242;

  @override
  Future<void> close() => transport.closes
      ? Future.wait([for (final one in transport.open) one.answer.future])
      : Completer<void>().future;

  @override
  Future<void> forceClose() async => transport.isForcedClosed = true;
}

final class _CountedListener extends _Listener
    implements ServerTransportCounted {
  _CountedListener(super.transport);

  @override
  int get connections {
    transport._fails('connections');
    return transport.connections;
  }

  @override
  int get unanswered {
    transport._fails('unanswered');
    return transport.open.length;
  }

  @override
  bool hasLeft(ServerTransportExchange exchange) {
    transport._fails('hasLeft');
    return (exchange as _Exchange).hasLeft;
  }

  @override
  void stopBegins() {
    transport._fails('stopBegins');
    transport.stops++;
  }

  @override
  void refuses(ServerTransportExchange exchange) {
    transport._fails('refuses');
    transport.refused.add(exchange.target.path);
  }

  @override
  StopCensus? stopCensus({
    required String engine,
    required Duration elapsed,
    required bool isTimedOut,
  }) {
    transport._fails('stopCensus');
    return transport.census?.call(engine, elapsed, isTimedOut: isTimedOut);
  }
}

final class _Exchange implements ServerTransportExchange {
  _Exchange(
    this.transport,
    this.target, {
    required this.hasLeft,
    required this.fails,
  });

  final _Transport transport;
  final bool hasLeft;
  final bool fails;
  final Completer<ServerTransportResponse> answer = Completer();

  @override
  String get method => 'GET';

  @override
  final Uri target;

  @override
  Headers get headers => Headers(const {'host': 'localhost'});

  @override
  String get remoteAddress => '127.0.0.1';

  @override
  String get protocolVersion => '1.1';

  @override
  List<int>? get body => null;

  @override
  Stream<List<int>>? get bodyStream => null;

  @override
  Future<void> respond(ServerTransportResponse response) async {
    transport.open.remove(this);
    answer.complete(response);
    if (fails) {
      throw const SocketException('peer gone');
    }
  }

  @override
  void abort() {}
}

final class _Handshake extends _Exchange implements ServerTransportUpgradable {
  _Handshake(super.transport, super.target, this._socket)
    : super(hasLeft: false, fails: false);

  final Socket _socket;

  @override
  Headers get headers => Headers(const {
    'host': 'localhost',
    'connection': 'Upgrade',
    'upgrade': 'websocket',
    'sec-websocket-version': '13',
    'sec-websocket-key': 'dGhlIHNhbXBsZSBub25jZQ==',
  });

  @override
  Socket detach(List<int> head) => _socket..add(head);
}
