/// The workload of the performance gate (`tool/perf_gate.dart`): what a
/// request costs in instructions, in bytes allocated and in bytes held.
///
/// Boots a Chirper-like application (10 authors, 200 chirps with
/// timestamps), sends every route [_warmUp] requests and checks their
/// responses, then sends each route its measured requests. `--part` says
/// what the application runs on:
///
/// - `sqlite`: SQLite in memory, through `Application.handle`, without a
///   socket.
/// - `pgsql`, `mysql`: the same through the framework's clients of the two
///   servers, against one that answers from a recording
///   (`bench/perf_gate/recorded_server.dart`) in a process of its own.
/// - `io`, `native`: SQLite, served by `dart:io` and by the native engine on a
///   socket, one request after another from a client in a process of its own: on
///   one connection, and for one route on a new one each time, so that taking
///   and closing it count too. With `io` only the routes that say something about
///   the server and not the application: one with a body and one without.
/// - `native-pgsql`, `native-mysql`: both, for the routes that write. The
///   clients go through the native engine's sockets there.
///
/// The routes that write are not measured on SQLite: the rows would pile up in
/// the memory of this process. A recorded server keeps none. A rate limited
/// route, and one with a token, a rate limit and a cached value, are measured
/// in `sqlite` and `native` only: they say something about the framework.
///
/// Under Callgrind with `--instr-atstart=no`, the shared library named by
/// `PERF_GATE_CLIENT_REQUESTS` (`bench/perf_gate/client_requests.c`)
/// switches the instrumentation on around each route's measured requests
/// and dumps their counts as `route-<index>`; only those requests are
/// counted, not the boot, the seeding or the warm-up, and nothing of the
/// other processes.
///
/// With `--memory` it runs natively and reads the heap's own counters
/// instead ([_Heap]): what the requests of a route allocated, and what is
/// still held after [_heldRequests] more of them.
///
/// With `--classes`, under `dart run --enable-vm-service=0`, it asks the VM
/// service instead which classes the objects that are held belong to. That
/// is the program as the JIT compiles it, so it names a leak and does not
/// measure one.
///
/// Prints one line of JSON: each route's name, measured requests, response
/// length and what was measured. Without the library and without `--memory`
/// that is the native time per request: a quick look, not the gate's metric.
///
/// ```bash
/// dart run bin/perf_gate.dart --scale=0.1
/// dart run bin/perf_gate.dart --part=pgsql
/// ```
library;

import 'dart:async';
import 'dart:convert';
import 'dart:developer' show Service;
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;
import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:daravel_native/daravel_native.dart';

import '../perf_gate/recorded_server.dart';

/// Requests per route before measuring: the code paths of a route run
/// before they are counted (first-use initialisation, caches that fill),
/// so a count is the steady state of a request.
const int _warmUp = 20;

/// The same before memory is measured. A cache that has not filled looks
/// like a leak, so there are more of them.
const int _memoryWarmUp = 1000;

/// The requests of a route after which `--memory` looks at what is held.
const int _heldRequests = 10000;

/// How long the processes that are not measured wait before each request and
/// each answer (`PERF_GATE_PAUSE_US`, which the gate sets under Callgrind).
/// The event loop then always sleeps when the next thing comes. Without it,
/// how often it finds something before it sleeps depends on how fast the
/// machine is, and a count with it by up to a tenth.
final Duration _pause = Duration(
  microseconds: int.parse(Platform.environment['PERF_GATE_PAUSE_US'] ?? '0'),
);

const String _usage =
    'usage: perf_gate [--part=sqlite|pgsql|mysql|io|native|native-pgsql|'
    'native-mysql] [--scale=1] '
    '[--memory|--classes] [--plant=none|map|listener|allocation] '
    '[--recording=<file>] [--record=<url>]';

Future<void> main(List<String> args) async {
  var scale = 1.0;
  var part = 'sqlite';
  var memory = false;
  var classes = false;
  String? plant;
  String? recording;
  Uri? record;
  for (final arg in args) {
    final [name, ...rest] = arg.split('=');
    final value = rest.join('=');
    switch (name) {
      case '--serve':
        return _serveRecording(value, args.last);
      case '--client':
        return _client(int.parse(value));
      case '--scale' when (double.tryParse(value) ?? 0) > 0:
        scale = double.parse(value);
      case '--part'
          when const {
            'sqlite',
            'pgsql',
            'mysql',
            'io',
            'native',
            'native-pgsql',
            'native-mysql',
          }.contains(value):
        part = value;
      case '--memory' when rest.isEmpty:
        memory = true;
      case '--classes' when rest.isEmpty:
        classes = true;
      case '--plant'
          when const {'none', 'map', 'listener', 'allocation'}.contains(value):
        plant = value;
      case '--recording' when value.isNotEmpty:
        recording = value;
      case '--record' when value.isNotEmpty:
        record = Uri.parse(value);
      case _:
        stderr.writeln(_usage);
        exit(64);
    }
  }
  final isNative = part.startsWith('native');
  final isServed = isNative || part == 'io';
  // The database server, by the name of its connection; SQLite has none.
  final server = switch (part.split('-').last) {
    final name && ('pgsql' || 'mysql') => name,
    _ => null,
  };
  if (record != null && (server == null || isNative)) {
    stderr.writeln('--record needs --part=pgsql or --part=mysql');
    exit(64);
  }
  final file = File(recording ?? 'perf_gate/recordings/$server.json');
  final base = Directory.systemTemp.createTempSync('daravel-perf-gate-');
  final children = <Process>[];
  Application? app;
  try {
    Recorder? recorder;
    String? url;
    if (record != null) {
      recorder = await Recorder.start(server!, record.host, record.port);
      await _seedServer(base.path, server, record);
      url = '${record.replace(host: '127.0.0.1', port: recorder.port)}';
    } else if (server != null) {
      final child = await _child(['--serve=$server', file.path]);
      children.add(child.process);
      final port = int.parse(await child.lines.first);
      url = '$server://root:unused@127.0.0.1:$port/perf_gate';
    }
    final planted = plant == null ? null : _Plant(plant);
    app = _createApp(
      base.path,
      server ?? 'sqlite',
      url: url,
      isNative: isNative,
      planted: planted,
    );
    await app.boot();
    if (server == null) {
      await app.run(_seed);
    }
    final routes = [
      for (final (index, route) in _routes.indexed)
        if (route.isIn(part)) (index, route),
    ];
    final _Target target;
    if (isServed) {
      final engine = isNative ? 'native' : ServeOptions.ioEngine;
      final serving = Completer<int>();
      unawaited(
        app
            .serve(
              options: ServeOptions(
                port: 0,
                engine: engine,
                accessLog: false,
                handleSignals: false,
              ),
              onStarted: (server) {
                server.engineName == engine
                    ? serving.complete(server.port!)
                    : serving.completeError(
                        _Failure('served by ${server.engineName}, not $engine'),
                      );
              },
            )
            .catchError((Object error) {
              if (!serving.isCompleted) {
                serving.completeError(error);
              }
            }),
      );
      final client = await _child(['--client=${await serving.future}']);
      children.add(client.process);
      target = _Socket(
        client.process.stdin,
        StreamIterator(client.lines),
        routes,
      );
    } else {
      target = _InProcess(app, routes);
    }
    if (recorder != null) {
      for (final (_, route) in routes) {
        // Often enough for what a client sends only once it keeps a statement.
        for (var i = 0; i < 10; i++) {
          await target.send(route, 1);
          // Or `updated_at` is the same in the next update, which leaves it out.
          Clock.travel(const Duration(seconds: 1));
        }
      }
      Clock.restore();
      // The connections end before the recording does.
      await app.shutdown();
      app = null;
      final made = await recorder.stop();
      // What is known already stays, so that the base of a pull request that
      // changes a statement still finds its own.
      if (file.existsSync()) {
        for (final MapEntry(:key, :value) in Recording.read(
          file,
        ).answers.entries) {
          made.answers.putIfAbsent(key, () => value);
        }
      }
      made.write(file..parent.createSync(recursive: true));
      stdout.writeln('${made.answers.length} answers in ${file.path}');
      return;
    }
    // A time that stands still: `04:09` takes a string more to write than
    // `04:10`, which is 32 bytes in every `updated_at` of a run. Later than the
    // rows of a recording, so that an update has a new one to write.
    Clock.fake(DateTime.utc(2040, 10, 10, 10, 10, 10, 101, 101));
    final results = classes
        ? await _nameClasses(target, scale)
        : memory
        ? await _measureMemory(target, scale, planted)
        : await _measureTime(target, scale);
    stdout.writeln(jsonEncode({'part': part, 'routes': results}));
  } on _Failure catch (error) {
    stderr.writeln(error);
    exitCode = 1;
  } finally {
    // A server goes on until the process ends.
    if (!isServed) {
      await app?.shutdown();
    }
    for (final child in children) {
      child.kill();
      await child.exitCode;
    }
    base.deleteSync(recursive: true);
  }
  await stdout.flush();
  exit(exitCode);
}

/// This program once more, as a process that is not measured.
Future<({Process process, Stream<String> lines})> _child(
  List<String> args,
) async {
  final script = Platform.script.toFilePath();
  final process = await Process.start(Platform.resolvedExecutable, [
    // Under `dart run` the executable is the Dart VM.
    if (script.endsWith('.dart') || script.endsWith('.dill')) script,
    ...args,
  ]);
  process.stderr.listen(stderr.add);
  return (
    process: process,
    lines: process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter()),
  );
}

/// The process of the recorded server: says its port, and goes when the
/// program that started it has gone.
Future<void> _serveRecording(String protocol, String file) async {
  final server = await RecordedServer.start(
    protocol,
    Recording.read(File(file)),
    pause: _pause,
  );
  stdout.writeln(server.port);
  await stdin.drain<void>();
  exit(0);
}

/// The process of the client: `<route> <requests>` on stdin sends them one
/// after another on one connection, or each on its own ([_Route.connects]), and
/// `<length of the last body>` or what went wrong is the answer.
Future<void> _client(int port) async {
  Future<(Socket, StreamIterator<Uint8List>)> connect() async {
    // ignore: close_sinks, destroyed below or there as long as the program
    final socket = await Socket.connect('127.0.0.1', port);
    socket.setOption(SocketOption.tcpNoDelay, true);
    return (socket, StreamIterator(socket));
  }

  final (kept, keptChunks) = await connect();
  await for (final line
      in stdin.transform(utf8.decoder).transform(const LineSplitter())) {
    final [index, count] = line.split(' ').map(int.parse).toList();
    final route = _routes[index];
    final body = route.json == null
        ? const <int>[]
        : utf8.encode(jsonEncode(route.json));
    final request = Uint8List.fromList([
      ...latin1.encode(
        '${route.method} ${route.path} HTTP/1.1\r\nhost: localhost\r\n'
        'accept: application/json\r\nx-request-id: perf-gate\r\n'
        '${route.token == null ? '' : 'authorization: Bearer ${route.token}\r\n'}'
        '${route.connects ? 'connection: close\r\n' : ''}'
        '${route.json == null ? '' : 'content-type: application/json\r\n'
                  'content-length: ${body.length}\r\n'}\r\n',
      ),
      ...body,
    ]);
    var said = '';
    for (var i = 0; i < count && !said.startsWith('!'); i++) {
      if (_pause > Duration.zero) {
        sleep(_pause);
      }
      final (socket, chunks) = route.connects
          ? await connect()
          : (kept, keptChunks);
      if (route.connects && _pause > Duration.zero) {
        // Or whether the request is there when the server looks at the new
        // connection depends on which was faster.
        sleep(_pause);
      }
      socket.add(request);
      final response = BytesBuilder(copy: false);
      var whole = -1;
      var start = 0;
      while (whole < 0 || response.length < whole) {
        if (!await chunks.moveNext()) {
          stdout.writeln('! ${route.name}: the connection was closed');
          return;
        }
        response.add(chunks.current);
        if (whole < 0) {
          final head = latin1.decode(response.toBytes());
          start = head.indexOf('\r\n\r\n') + 4;
          if (start > 3) {
            final length = RegExp(
              r'\r\ncontent-length: (\d+)',
              caseSensitive: false,
            ).firstMatch(head);
            if (!head.startsWith('HTTP/1.1 ${route.status}') ||
                length == null) {
              said = '! ${route.name}: ${jsonEncode(head)}';
              break;
            }
            whole = start + int.parse(length[1]!);
          }
        }
      }
      if (i == 0 && whole > 0) {
        final text = utf8.decode(
          response.toBytes().sublist(start),
          allowMalformed: true,
        );
        said = text.contains(route.expect)
            ? '${whole - start}'
            : '! ${route.name}: no ${route.expect} in ${jsonEncode(text)}';
      }
      if (route.connects) {
        // The server closes it, and that is counted too.
        if (await chunks.moveNext()) {
          said = '! ${route.name}: the connection was not closed';
        }
        socket.destroy();
      }
    }
    stdout.writeln(said);
  }
  exit(0);
}

/// What the requests are sent to.
sealed class _Target {
  const _Target(this.routes);

  /// Those of [_routes] that are measured, with their numbers.
  final List<(int, _Route)> routes;

  /// Sends [route] [count] times, one after another, and gives the length of
  /// a response that was checked.
  Future<int> send(_Route route, int count);
}

final class _InProcess extends _Target {
  const _InProcess(this._app, super.routes);

  final Application _app;

  @override
  Future<int> send(_Route route, int count) async {
    final length = await route.check(_app);
    for (var i = 1; i < count; i++) {
      await route.send(_app);
    }
    return length;
  }
}

/// The client in its process: the server is in this one.
final class _Socket extends _Target {
  const _Socket(this._orders, this._answers, super.routes);

  final IOSink _orders;
  final StreamIterator<String> _answers;

  @override
  Future<int> send(_Route route, int count) async {
    _orders.writeln('${_routes.indexOf(route)} $count');
    if (!await _answers.moveNext()) {
      throw _Failure('the client ended');
    }
    final said = _answers.current;
    return said.startsWith('!') ? throw _Failure(said) : int.parse(said);
  }
}

/// The routes in turn, under Callgrind or by the clock.
Future<List<Map<String, Object?>>> _measureTime(
  _Target target,
  double scale,
) async {
  final counter = _Counter.fromEnvironment();
  final results = <Map<String, Object?>>[];
  for (final (index, route) in target.routes) {
    final bytes = await target.send(route, _warmUp);
    final requests = (route.requests * scale).ceil();
    final watch = Stopwatch();
    counter.start();
    watch.start();
    await target.send(route, requests);
    watch.stop();
    counter.stop(index);
    results.add({
      'index': index,
      'route': route.name,
      'requests': requests,
      'response_bytes': bytes,
      'native_us_per_request': watch.elapsedMicroseconds / requests,
    });
  }
  return results;
}

/// The routes in turn, by the counters of the heap.
Future<List<Map<String, Object?>>> _measureMemory(
  _Target target,
  double scale,
  _Plant? planted,
) async {
  final heap = _Heap();
  final results = <Map<String, Object?>>[];
  final total = (_heldRequests * scale).ceil();
  for (final (index, route) in target.routes) {
    final bytes = await target.send(route, _memoryWarmUp);
    // What a few allocate says how many fit before the collector runs.
    heap.start();
    await target.send(route, 50);
    final each = heap.allocated() / 50;
    planted?.allocation = each * 0.05;
    final portion = (_Heap.portion / each).floor().clamp(1, total);

    final held = await heap.held();
    final native = heap.native;
    var allocated = 0;
    for (var sent = 0; sent < total;) {
      final count = portion < total - sent ? portion : total - sent;
      heap.start();
      await target.send(route, count);
      allocated += heap.allocated();
      sent += count;
    }
    planted?.forget();
    final after = await heap.held();
    results.add({
      'index': index,
      'route': route.name,
      'requests': total,
      'response_bytes': bytes,
      'allocated': allocated,
      'held': after - held,
      'held_native': heap.native - native,
    });
  }
  return results;
}

/// What of each class is held after more requests of each route, by the VM
/// service: the classes that grew, the most bytes first.
Future<List<Map<String, Object?>>> _nameClasses(
  _Target target,
  double scale,
) async {
  final uri = (await Service.getInfo()).serverWebSocketUri;
  if (uri == null) {
    throw _Failure('--classes needs `dart run --enable-vm-service=0`');
  }
  final service = await WebSocket.connect('$uri');
  final answers = StreamIterator(service);
  Future<Map<String, (int, int)>> profile() async {
    service.add(
      jsonEncode({
        'jsonrpc': '2.0',
        'id': '1',
        'method': 'getAllocationProfile',
        'params': {
          'isolateId': Service.getIsolateId(Isolate.current),
          'gc': true,
        },
      }),
    );
    await answers.moveNext();
    final answer =
        jsonDecode(answers.current as String) as Map<String, Object?>;
    if (answer['result'] case {'members': final List<Object?> members}) {
      return {
        for (final member in members)
          if (member
              case {
                'class': {
                  'name': final String name,
                  'library': final Map<String, Object?> library,
                },
                'instancesCurrent': final int instances,
                'bytesCurrent': final int bytes,
              }
              // What has no library is the VM's: compiled code and the like.
              when library['uri'] != null && library['uri'] != '')
            '$name (${library['uri']})': (instances, bytes),
      };
    }
    throw _Failure('the VM service: ${answer['error']}');
  }

  final total = (_heldRequests * scale).ceil();
  final results = <Map<String, Object?>>[];
  for (final (index, route) in target.routes) {
    await target.send(route, _memoryWarmUp);
    final before = await profile();
    await target.send(route, total);
    final after = await profile();
    final grown = [
      for (final MapEntry(key: name, value: (instances, bytes))
          in after.entries)
        (
          name: name,
          instances: instances - (before[name]?.$1 ?? 0),
          bytes: bytes - (before[name]?.$2 ?? 0),
        ),
    ]..sort((a, b) => b.bytes.compareTo(a.bytes));
    results.add({
      'index': index,
      'route': route.name,
      'requests': total,
      'classes': [
        for (final one in grown.take(8))
          if (one.bytes >= total)
            {'class': one.name, 'instances': one.instances, 'bytes': one.bytes},
      ],
    });
  }
  await service.close();
  return results;
}

/// The heap of this program by the counters the VM exports for whoever
/// embeds it, which a compiled program has too (the VM service is not in
/// one). The gate runs it with a young generation of a fixed size, so what
/// is used grows by what is allocated until [_clear] or [collect].
final class _Heap {
  _Heap() {
    final group = _vm
        .lookupFunction<Pointer<Void> Function(), Pointer<Void> Function()>(
          'Dart_CurrentIsolateGroup',
        )();
    int Function() counter(String name) {
      final read = _vm
          .lookupFunction<
            Int64 Function(Pointer<Void>),
            int Function(Pointer<Void>)
          >('Dart_IsolateGroupHeap${name}Metric');
      return () => read(group);
    }

    _young = counter('NewUsed');
    _youngExternal = counter('NewExternal');
    _old = counter('OldUsed');
    _oldExternal = counter('OldExternal');
    final command = 'gc-now'.codeUnits;
    _command = _vm
        .lookupFunction<
          Pointer<Uint8> Function(Size, Size),
          Pointer<Uint8> Function(int, int)
        >('calloc')(command.length + 1, 1);
    for (final (i, unit) in command.indexed) {
      _command[i] = unit;
    }
  }

  /// How much is allocated at most between two collections: half the young
  /// generation the gate gives the program (`memoryVmOptions` there).
  static const int portion = 32 << 20;

  final DynamicLibrary _vm = DynamicLibrary.process();
  late final int Function() _young, _youngExternal, _old, _oldExternal;
  late final Pointer<Uint8> _command;
  late final _execute = _vm
      .lookupFunction<
        Pointer<Void> Function(Pointer<Uint8>, Pointer<Void>),
        Pointer<Void> Function(Pointer<Uint8>, Pointer<Void>)
      >('Dart_ExecuteInternalCommand');
  late final _MallInfo Function() _mallinfo = _vm
      .lookupFunction<_MallInfo Function(), _MallInfo Function()>('mallinfo2');
  // ignore: unused_field, what is allocated has to go somewhere
  Uint8List _filler = Uint8List(0);

  int _start = 0;

  /// The size of a [Uint8List] of [_step] bytes with its own fields.
  static const int _step = 1008, _stepSize = 1024;

  /// Fills the page of the young generation that is in use, for the counter
  /// knows whole pages (half a megabyte) only; gives the bytes it took.
  int _fillPage() {
    final before = _young();
    var filled = 0;
    do {
      _filler = Uint8List(_step);
      filled += _stepSize;
    } while (_young() == before);
    return filled;
  }

  /// Allocates until the collector of the young generation has run.
  void _clear() {
    var last = _young();
    while (true) {
      _filler = Uint8List(_step);
      final now = _young();
      if (now < last) {
        return;
      }
      last = now;
    }
  }

  int get _used => _young() + _youngExternal() + _old() + _oldExternal();

  /// From here on [allocated] counts.
  void start() {
    _clear();
    _execute(_command, nullptr);
    _fillPage();
    _start = _used;
  }

  /// The bytes allocated since [start].
  int allocated() {
    final filled = _fillPage();
    return _used - _start - filled;
  }

  /// What is taken from malloc: the VM's own, and what a native engine holds.
  int get native {
    final info = _mallinfo();
    return info.used + info.mapped;
  }

  /// The bytes that are still held after everything else was collected. More
  /// than once: what a finalizer or a weak reference held is free only after
  /// its turn.
  Future<int> held() async {
    for (var i = 0; i < 3; i++) {
      // The second time moves to the old generation what the first one kept.
      _clear();
      _clear();
      _execute(_command, nullptr);
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    return _old() + _oldExternal();
  }
}

/// `struct mallinfo2` of glibc.
final class _MallInfo extends Struct {
  @Size()
  external int arena;
  @Size()
  external int freeChunks;
  @Size()
  external int fastChunks;
  @Size()
  external int mappings;
  @Size()
  external int mapped;
  @Size()
  external int unusedUsmblks;
  @Size()
  external int fastFree;
  @Size()
  external int used;
  @Size()
  external int free;
  @Size()
  external int top;
}

/// A fault planted in the application (`--plant`), to see that the gate finds
/// it: each request leaves an entry in a `map`, leaves a `listener` on a
/// stream, or allocates 5 % more than the route does (`allocation`). `none` is
/// the middleware without a fault, for the base it is compared with.
final class _Plant implements Middleware {
  _Plant(this._name);

  final String _name;
  final Map<int, int> _seen = {};
  // ignore: close_sinks, it is there as long as the program
  final StreamController<int> _events = StreamController.broadcast();

  /// Bytes for each request, once the route's own are known.
  double allocation = 0;
  Object? _last;

  void forget() {
    allocation = 0;
    _last = null;
  }

  @override
  Future<Response> handle(Request request, Next next) {
    switch (_name) {
      case 'map':
        _seen[_seen.length] = 1;
      case 'listener':
        _events.stream.listen((_) {});
      case 'allocation' when allocation > 0:
        _last = Uint8List(allocation.round());
    }
    return next(request);
  }

  @override
  String toString() => '$_name $_last';
}

/// Fills the server that is recorded.
Future<void> _seedServer(String basePath, String server, Uri url) async {
  final app = _createApp(basePath, server, url: '$url');
  await app.boot();
  await app.run(() async {
    await App.make<Migrator>().reset();
    await _seed();
  });
  await app.shutdown();
}

/// One measured route: the request it sends and what its response must
/// be, so that a route that starts failing is not measured as a cheap one.
final class _Route {
  const _Route(
    this.name,
    this.method,
    this.path, {
    this.json,
    required this.expect,
    required this.requests,
    this.status = 200,
    this.queries = true,
    this.writes = false,
    this.connects = false,
    this.token,
    this.isOfFramework = false,
  });

  final String name;
  final String method;
  final String path;
  final Object? json;

  /// Text the response body must hold, and its status.
  final String expect;
  final int status;

  /// Whether it asks the database. The parts of the database clients leave a
  /// route out that does not.
  final bool queries;

  /// Whether it changes a row, which needs a recorded server.
  final bool writes;

  /// Whether each request comes on a connection of its own, which the server
  /// closes after it, as from a proxy that keeps none. Only for a server on a
  /// socket.
  final bool connects;

  /// The bearer token it is sent with.
  final String? token;

  /// Whether it is only in the parts `sqlite` and `native`: what it measures is
  /// the same work whatever the database, and with `dart:io`.
  final bool isOfFramework;

  bool isIn(String part) => switch (part) {
    'sqlite' => !writes && !connects,
    'native' => !writes,
    _ when isOfFramework => false,
    'io' => connects || !queries || path == '/api/chirps/validate',
    'pgsql' || 'mysql' => queries,
    _ => writes,
  };

  /// Measured requests at `--scale=1`. Each route's are about 170 to 200
  /// million instructions: work the framework does once a second of wall
  /// time (the maintenance-mode check, some 60 000 instructions), which
  /// runs once more or less depending on how fast the machine is, is then
  /// a few hundredths of a percent of a count (0.03% measured).
  final int requests;

  /// Sends the request and returns the response body, read as a server
  /// would write it.
  Future<List<int>> send(Application app) async {
    final response = await app.handle(
      Request.fake(
        method: method,
        path: path,
        json: json,
        // A constant without a token, so that such a request costs here what
        // it did before there were routes with one.
        headers: switch (token) {
          null => const {'accept': 'application/json'},
          final token => {
            'accept': 'application/json',
            'authorization': 'Bearer $token',
          },
        },
        // A fixed id: the default is made from the clock, and its varying
        // digits change what is allocated, and so when the garbage
        // collector runs.
        id: 'perf-gate',
      ),
    );
    final body = await response.bodyBytes();
    if (response.status != status) {
      throw _Failure('$name: unexpected status ${response.status}');
    }
    return body;
  }

  /// Sends the request, checks the response and returns its length.
  Future<int> check(Application app) async {
    final bytes = await send(app);
    final body = utf8.decode(bytes, allowMalformed: true);
    if (!body.contains(expect)) {
      throw _Failure(
        '$name: no $expect in '
        '${body.length > 500 ? '${body.substring(0, 500)}...' : body}',
      );
    }
    return bytes.length;
  }
}

final class _Failure implements Exception {
  _Failure(this.message);

  final String message;

  @override
  String toString() => 'perf_gate: $message';
}

const List<_Route> _routes = [
  _Route(
    'GET /api/chirps?page=2 (50 chirps, eager author)',
    'GET',
    '/api/chirps?page=2',
    expect: '"id":150,"text":"Chirp 150"',
    requests: 30,
  ),
  _Route(
    'GET /api/chirps/7 (route model binding, author)',
    'GET',
    '/api/chirps/7',
    expect: '"username":"author7"',
    requests: 400,
  ),
  _Route(
    'GET /api/hello (plain JSON)',
    'GET',
    '/api/hello',
    expect: 'Hello, world!',
    requests: 2000,
    queries: false,
  ),
  _Route(
    'POST /api/chirps/validate (validation, exists query)',
    'POST',
    '/api/chirps/validate',
    json: {'text': 'A new chirp', 'author_id': 3},
    expect: '"author_id":3',
    requests: 600,
  ),
  _Route(
    'POST /api/chirps (validation, one row created)',
    'POST',
    '/api/chirps',
    json: {'text': 'A new chirp', 'author_id': 3},
    expect: '"text":"A new chirp"',
    status: 201,
    requests: 600,
    writes: true,
  ),
  _Route(
    'PUT /api/chirps/7 (route model binding, one row updated by key)',
    'PUT',
    '/api/chirps/7',
    json: {'text': 'A changed chirp'},
    expect: '"text":"A changed chirp ',
    requests: 400,
    writes: true,
  ),
  _Route(
    'GET /api/hello (plain JSON), a new connection each',
    'GET',
    '/api/hello',
    expect: 'Hello, world!',
    requests: 500,
    queries: false,
    connects: true,
  ),
  _Route(
    'GET /api/throttled (rate limit)',
    'GET',
    '/api/throttled',
    expect: 'ok',
    requests: 1500,
    isOfFramework: true,
  ),
  _Route(
    'GET /api/session (token, rate limit, cached value)',
    'GET',
    '/api/session',
    expect: '"name":"User 1"',
    requests: 500,
    token: '1|$_tokenSecret',
    isOfFramework: true,
  ),
];

/// The secret of the one token there is, in the format of Sanctum.
const String _tokenSecret = 'perf-gate-token-0123456789abcdefghijklmn';

/// How long the token stays used and the value cached. The clock stands still
/// while requests are counted; also without that, no run is as long as this.
const Duration _longerThanARun = Duration(days: 365);

/// The application: Chirper's two models and middleware, in production
/// mode, with fixed values for everything a request reads.
///
/// [connection] and [url] say which database; [planted] is a fault to be found.
Application _createApp(
  String basePath,
  String connection, {
  String? url,
  bool isNative = false,
  _Plant? planted,
}) => Application.configure(basePath: basePath)
    .withEnv({
      'APP_NAME': 'perf-gate',
      'APP_ENV': 'production',
      'APP_DEBUG': 'false',
      'APP_URL': 'http://localhost',
      // A fixed key: nothing is encrypted on these routes, but
      // production refuses to boot without one.
      'APP_KEY': 'base64:AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8=',
      if (url == null) ...const {
        'DB_CONNECTION': 'sqlite',
        'DB_DATABASE': ':memory:',
        'DB_URL': '',
      } else ...{
        'DB_CONNECTION': connection,
        'DB_URL': url,
        'DB_SSLMODE': 'disable',
        'DB_POOL_SIZE': '1',
      },
      if (isNative) ...const {
        'DARAVEL_ENGINE': 'native',
        'HTTP_NATIVE_BACKEND': 'core',
      },
      'LOG_CHANNEL': 'null',
      'SESSION_DRIVER': 'array',
      'CACHE_STORE': 'array',
    })
    .withNativeEngine()
    .withDatabaseDriver('mysql', MySqlDriver.fromConfig)
    .withMigrations(const [
      _CreateChirperTables(),
      CreatePersonalAccessTokensTable(),
    ])
    .withAuth(
      (auth) => auth.register(
        'token',
        TokenGuard<User>(
          name: 'token',
          provider: ModelUserProvider<User>(User.definition),
          lastUsedDebounce: _longerThanARun,
        ),
      ),
    )
    .withRateLimits(
      (limiter) => limiter.define(
        'gate',
        (request) => Limit.perMinute(1 << 30).by(request.ip),
      ),
    )
    .withRouting(
      apiPrefix: '/api',
      api: (router) {
        router.bindModel('chirp', Chirp.definition);
        router.get('/hello', (_) => const {'message': 'Hello, world!'});
        router.get(
          '/chirps',
          (_) => Chirp.definition
              .query()
              .with_(const ['author'])
              .orderByDesc('id')
              .paginate(perPage: 50),
        );
        router.get('/chirps/{chirp}', (request) async {
          final chirp = request.binding<Chirp>('chirp');
          await chirp.load(const ['author']);
          return chirp;
        });
        router.post('/chirps/validate', (request) async {
          final data = await request.validate({
            'text': 'required|string|max:255',
            'author_id': 'required|integer|exists:authors,id',
          });
          return data.toMap();
        });
        router.post('/chirps', (request) async {
          final data = await request.validate({
            'text': 'required|string|max:255',
            'author_id': 'required|integer',
          });
          return Response.created(
            await Chirp.definition.query().create(data.toMap()),
          );
        });
        var changes = 0;
        router.put('/chirps/{chirp}', (request) async {
          final data = await request.validate({
            'text': 'required|string|max:255',
          });
          final chirp = request.binding<Chirp>('chirp');
          // Another text each time, or the server that is recorded has nothing
          // to change from the second request on, and no statement comes.
          await chirp.update({
            'text': '${data.string('text')} ${changes++ % 10}',
          });
          if (!chirp.wasChanged('text')) {
            throw StateError('The chirp has this text already');
          }
          return chirp;
        });
        router.get('/throttled', (_) => Response.text('ok')).middleware(const [
          'throttle:gate',
        ]);
        // As scenario 14 of `bench/bin/bench.dart`.
        router
            .get('/session', (_) async {
              final user = (await Auth.user<User>())!;
              final id = user['id'];
              return Response.json(
                await Cache.store('process').remember(
                  'session:$id',
                  _longerThanARun,
                  () => {'id': id, 'name': user['name']},
                ),
              );
            })
            .middleware(const ['auth', 'throttle:gate']);
      },
    )
    .withMiddleware((middleware) {
      middleware.use(<Middleware>[
        ?planted,
        const RequestIdMiddleware(),
        const SecurityHeadersMiddleware(),
        const BodyLimitsMiddleware(),
      ]);
    })
    .create();

/// 10 authors and 200 chirps, chirp N by author ((N - 1) % 10) + 1, as
/// Laravel's Chirper seeds them, with fixed timestamps. The database gives them
/// their ids, so that the next row that is created gets one that is free.
Future<void> _seed() async {
  await App.make<Migrator>().run();
  await DB.transaction(() async {
    const timestamp = '2026-01-01 00:00:00';
    for (var id = 1; id <= 10; id++) {
      await DB.table('authors').insert({
        'username': 'author$id',
        'created_at': timestamp,
        'updated_at': timestamp,
      });
    }
    for (var id = 1; id <= 200; id++) {
      await DB.table('chirps').insert({
        'text': 'Chirp $id',
        'author_id': ((id - 1) % 10) + 1,
        'created_at': timestamp,
        'updated_at': timestamp,
      });
    }
    await DB.table('users').insert({
      'name': 'User 1',
      'email': 'user1@bench.test',
      'password': 'x',
      'created_at': timestamp,
      'updated_at': timestamp,
    });
    await DB.table('personal_access_tokens').insert({
      'id': 1,
      'tokenable_type': r'App\Models\User',
      'tokenable_id': 1,
      'name': 'gate',
      'token': sha256.convert(utf8.encode(_tokenSecret)).toString(),
      'abilities': '["*"]',
      'created_at': timestamp,
      'updated_at': timestamp,
    });
  });
}

final class _CreateChirperTables extends Migration {
  const _CreateChirperTables();

  @override
  String get name => '2026_12_14_000000_create_perf_gate_tables';

  @override
  Future<void> up(SchemaBuilder schema) async {
    await schema.create('authors', (table) {
      table.id();
      table.string('username');
      table.timestamps();
    });
    await schema.create('chirps', (table) {
      table.id();
      table.string('text');
      table.foreignId('author_id').constrained();
      table.timestamps();
    });
    await schema.create('users', (table) {
      table.id();
      table.string('name');
      table.string('email');
      table.string('password');
      table.timestamps();
    });
  }

  @override
  Future<void> down(SchemaBuilder schema) async {
    await schema.dropIfExists('users');
    await schema.dropIfExists('chirps');
    await schema.dropIfExists('authors');
  }
}

final class Author extends Model {
  static final ModelDefinition<Author> definition = ModelDefinition<Author>(
    table: 'authors',
    factory: Author.new,
    casts: {'created_at': Cast.dateTime, 'updated_at': Cast.dateTime},
  );

  @override
  ModelDefinition<Author> get modelDefinition => definition;
}

final class User extends Model with AuthenticatableModel {
  static final ModelDefinition<User> definition = ModelDefinition<User>(
    table: 'users',
    factory: User.new,
    fillable: ['name', 'email', 'password'],
    hidden: ['password'],
  );

  @override
  ModelDefinition<User> get modelDefinition => definition;
}

final class Chirp extends Model {
  static final ModelDefinition<Chirp> definition = ModelDefinition<Chirp>(
    table: 'chirps',
    factory: Chirp.new,
    fillable: ['text', 'author_id'],
    casts: {'created_at': Cast.dateTime, 'updated_at': Cast.dateTime},
    relations: {'author': () => BelongsTo<Author>(() => Author.definition)},
  );

  @override
  ModelDefinition<Chirp> get modelDefinition => definition;
}

/// Callgrind's client requests, through the shared library of
/// `bench/perf_gate/client_requests.c`; nothing without it.
final class _Counter {
  _Counter._(this._start, this._stop);

  factory _Counter.fromEnvironment() {
    final path = Platform.environment['PERF_GATE_CLIENT_REQUESTS'];
    if (path == null || path.isEmpty) {
      return _Counter._(null, null);
    }
    final library = DynamicLibrary.open(path);
    return _Counter._(
      library.lookupFunction<Void Function(), void Function()>(
        'perf_gate_start',
      ),
      library.lookupFunction<Void Function(Int32), void Function(int)>(
        'perf_gate_stop',
      ),
    );
  }

  final void Function()? _start;
  final void Function(int)? _stop;

  void start() => _start?.call();

  void stop(int route) => _stop?.call(route);
}
