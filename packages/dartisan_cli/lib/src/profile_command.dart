import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart' show redactUrl;
import 'package:meta/meta.dart' show visibleForTesting;
import 'package:path/path.dart' as p;
import 'package:vm_service/vm_service.dart' as vm;

import '../dartisan_cli.dart';
import 'console/runner_console.dart' show consoleOf;
import 'profile_child.dart';
import 'profile_report.dart';
import 'stress.dart' show requestHeaders;

/// `dartisan profile GET /api/chirps`: where the time of one route goes
/// (#448). It starts the application in a process of its own, asks it many
/// times and reads what the CPU did over the Dart VM service.
final class ProfileCommand extends DaravelCommand {
  /// The `dartisan profile` command.
  ProfileCommand(super.createApp) {
    argParser
      ..addOption(
        'times',
        help:
            'How often the route is asked, one request after the other '
            '(default: 200; 1 for a route that writes when it cannot be '
            'rolled back).',
      )
      ..addMultiOption(
        'header',
        splitCommas: false,
        valueHelp: 'Name: value',
        help: 'A header of the request (repeatable). Its value is never shown.',
      )
      ..addOption(
        'json-body',
        valueHelp: 'json',
        help: 'The body of the request, sent as application/json.',
      )
      ..addOption(
        'as',
        valueHelp: 'user id',
        help: 'Ask as this user, logged in on the guard of the route.',
      )
      ..addFlag('json', negatable: false, help: 'Output JSON.')
      ..addFlag(
        'force',
        negatable: false,
        help: 'Ask a route that writes outside APP_ENV=local and testing too.',
      );
  }

  /// How often a route is asked unless `--times` says otherwise.
  static const int defaultTimes = 200;

  /// The program of the profiled process, compiled before (tests, which
  /// start it many times); null compiles [profileEntry] each time.
  @visibleForTesting
  static String? program;

  /// How long an answer may take, or a question about what was measured;
  /// after that the application is stopped.
  @visibleForTesting
  static Duration limit = const Duration(minutes: 1);

  static const Set<String> _methods = {
    'GET',
    'HEAD',
    'OPTIONS',
    'POST',
    'PUT',
    'PATCH',
    'DELETE',
  };

  /// The methods that only read.
  static const Set<String> _reads = {'GET', 'HEAD', 'OPTIONS'};

  @override
  String get name => 'profile';

  @override
  String get description =>
      'Show where the time of one route goes: queries, CPU and waiting.';

  @override
  String get invocation => 'dartisan profile <METHOD> <path> [options]';

  @override
  Future<int> run() async {
    final results = argResults!;
    final (method, path) = _target(results.rest);
    final timesGiven = results['times'] as String?;
    final givenTimes = timesGiven == null ? null : int.tryParse(timesGiven);
    if (timesGiven != null && (givenTimes == null || givenTimes < 1)) {
      usageException('--times must be a positive integer.');
    }
    final body = results['json-body'] as String?;
    if (body != null) {
      try {
        jsonDecode(body);
      } on FormatException {
        usageException('--json-body is not JSON.');
      }
    }
    final headers = {
      if (body != null) ...{
        'accept': 'application/json',
        'content-type': 'application/json',
      },
      ...requestHeaders(results['header'] as List<String>, usageException),
    };

    final json = results['json'] as bool;
    final console = consoleOf(this);
    final spinner = json || !console.terminal
        ? null
        : console.spinner('Profiling $method ${_shownPath(path)}');
    final onlyLocal = !_reads.contains(method) && !(results['force'] as bool);
    void fail(String message) {
      spinner?.stop(success: false, message: message);
      if (spinner == null) {
        console.err.writeln(message);
      }
    }

    _Server? server;
    try {
      server = await _Server.start(
        ProjectPaths.locate().root,
        onlyLocal: onlyLocal,
      );
      final report = await _measure(
        server,
        _Request(method, path, headers, body),
        givenTimes,
      );
      spinner?.stop(message: 'Measured on the Dart VM, as `serve` runs');
      console.out.write(
        json
            ? '${const JsonEncoder.withIndent('  ').convert(report.toJson())}\n'
            : report.render(width: console.width),
      );
      return report.data.others.isEmpty ? 0 : 1;
    } on _NotLocal catch (refused) {
      fail(
        '$method ${_shownPath(path)} writes, and this is '
        'APP_ENV=${refused.environment}: pass --force to send it all the '
        'same.',
      );
      return 1;
    } on _Refused catch (refused) {
      fail(refused.message);
      return 1;
    } on TimeoutException {
      final stopped = await server?.stop() ?? true;
      fail(
        '$method ${_shownPath(path)} did not answer within '
        '${limit.inSeconds} seconds, and the application '
        '${stopped ? 'was stopped' : 'could not be stopped: it is process ${server?._pid}'}.',
      );
      server = null;
      return 1;
    } on vm.RPCError catch (error) {
      fail(
        'The application ended, or stopped answering, while it was '
        'measured (${error.callingMethod}: ${error.message}). See what '
        '`dartisan serve` says to the same request.',
      );
      return 1;
    } finally {
      await server?.stop();
    }
  }

  (String, String) _target(List<String> rest) {
    if (rest.isEmpty || rest.length > 2) {
      usageException('Give a method and a path: profile GET /api/chirps.');
    }
    final method = rest.length == 1 ? 'GET' : rest.first.toUpperCase();
    if (!_methods.contains(method)) {
      usageException('The method must be one of ${_methods.join(', ')}.');
    }
    final given = rest.last;
    if (RegExp('^[A-Za-z]:').hasMatch(given)) {
      usageException(
        'The path must be one of the application, like /api/chirps. Git '
        'Bash makes a path of Windows of it: leave the first / out ("" for '
        'the page at /).',
      );
    }
    final path = given.startsWith('/') ? given : '/$given';
    if (path.startsWith('//') || RegExp(r'[\x00-\x20\x7f\\]').hasMatch(path)) {
      usageException(
        'The path must be one of the application, like /api/chirps, '
        'without a space or a backslash.',
      );
    }
    return (method, path);
  }

  static String _shownPath(String path) => redactUrl(path);

  Future<ProfileReport> _measure(
    _Server server,
    _Request request,
    int? givenTimes,
  ) async {
    final shown = '${request.method} ${_shownPath(request.path)}';
    final writes = !_reads.contains(request.method);
    final random = Random.secure();
    final secret = base64Url.encode([
      for (var i = 0; i < 24; i++) random.nextInt(256),
    ]);
    Future<Map<String, Object?>> tell(
      String extension,
      Map<String, String> parameters,
    ) async {
      final told = await server.call(extension, parameters);
      if (told['error'] case final Object error) {
        throw _Refused('$shown cannot be profiled: $error.');
      }
      return told;
    }

    final about = await tell(profilePrepare, {
      'method': request.method,
      'path': request.uri(server.port).path,
      'as': ?argResults!['as'] as String?,
      'secret': secret,
    });
    final rollsBack = about['rolls_back'] == true;
    final once = writes && !rollsBack;
    final times = givenTimes ?? (once ? 1 : defaultTimes);
    // Until the VM has compiled what is hot. What writes may do more than
    // the transaction takes back, so it is asked less often.
    final warmUp = once
        ? 0
        : writes
        ? (times < 100 ? times : 100)
        : 500;
    if (writes) {
      // The first request is looked at apart from the rest.
      final total = once ? times : times + warmUp + 1;
      consoleOf(this).err.writeln(
        rollsBack
            ? '$shown runs up to $total times now, each time in a transaction '
                  'of the connection [${about['connection']}] that is rolled '
                  'back. What it does elsewhere stays done each time: mail, '
                  'jobs outside that database, files, calls to other services.'
            : '$shown runs $total time${total == 1 ? '' : 's'} now, and what it '
                  'writes stays: no database was found, so nothing is rolled '
                  'back.',
      );
    }

    final client = HttpClient()
      // By default it would go through the proxy of the environment.
      ..findProxy = ((_) => 'DIRECT')
      ..connectionTimeout = const Duration(seconds: 10);
    try {
      var asked = 0;
      Future<_Answer> ask() async {
        final answer = await request.send(
          client,
          server.port,
          '$secret ${asked++}',
        );
        return switch (answer.ends) {
          profileUserGone => throw _Refused(
            '$shown cannot be profiled: the user of --as is not found any '
            'more.',
          ),
          profileStreamed => throw _Refused(
            '$shown answers with a stream, which is not measured: most of it '
            'is made after the route has answered.',
          ),
          profileSaved => throw _Refused(
            '$shown cannot be profiled: it ends the transaction around it '
            'itself, with a COMMIT or, on MySQL and MariaDB, a CREATE, ALTER, '
            'DROP or TRUNCATE. So what it wrote stays, of '
            '${asked == 1 ? 'one request' : '$asked requests'}.',
          ),
          _ => answer,
        };
      }

      Future<Map<String, Object?>> take({bool discard = false}) =>
          tell(profileTake, {'discard': '$discard'});

      // By its number, each answer that is measured.
      final kept = <int, _Answer>{};
      final others = <int, int>{};
      if (once) {
        await server.startSampling();
      }
      final first = await ask();
      _refuse(first.status, shown);
      void look(_Answer answer, {required bool keep}) {
        if (answer.status ~/ 100 != first.status ~/ 100) {
          others[answer.status] = (others[answer.status] ?? 0) + 1;
        } else if (keep) {
          kept[asked - 1] = answer;
        }
      }

      Map<String, Object?>? traced;
      if (once) {
        look(first, keep: true);
      } else {
        // One request for where the queries come from, then those until the
        // VM has compiled what is hot.
        traced = await take();
        final watch = Stopwatch()..start();
        for (
          var i = 0;
          i < warmUp && watch.elapsed < const Duration(seconds: 2);
          i++
        ) {
          look(await ask(), keep: false);
        }
        await take(discard: true);
        await server.startSampling();
      }
      for (var i = once ? 1 : 0; i < times; i++) {
        look(await ask(), keep: true);
      }
      final end = await take();
      if (kept.isEmpty) {
        throw _Refused(
          '$shown answered ${first.status} once, and then only '
          '${others.keys.map((status) => status == 0 ? 'nothing' : status).join(', ')}'
          ': there is nothing to profile. `dartisan serve` shows the error.',
        );
      }
      final samples = await server.samples();
      return ProfileReport(
        ProfileData(
          method: request.method,
          path: _shownPath(request.path),
          answers: _answers(kept, end, traced ?? end, samples, server.root),
          statuses: {
            for (final status in {for (final a in kept.values) a.status})
              status: kept.values.where((a) => a.status == status).length,
          },
          first: first.status,
          others: others,
          asked: asked,
          bodyBytes: kept.values.last.bytes,
          rolledBack: writes ? rollsBack : null,
          tickUs: samples.tickUs([
            for (final answer
                in (end['answers']! as List<Object?>)
                    .cast<Map<String, Object?>>())
              if (kept.containsKey(answer['number']))
                (from: answer['from']! as int, to: answer['to']! as int),
          ]),
        ),
      );
    } finally {
      client.close(force: true);
    }
  }

  /// Refuses an answer that is an error: its profile would be one of the
  /// error page.
  static void _refuse(int status, String shown) {
    if (status >= 200 && status < 400) {
      return;
    }
    final hint = switch (status) {
      0 => ' The request ended without an answer.',
      401 || 403 =>
        ' Say who asks: --as=<user id> or --header="Authorization: '
            'Bearer …".',
      404 => ' See `dartisan route:list` and `route:explain`.',
      419 =>
        ' The route checks the CSRF token: send the cookies of a session '
            'and X-XSRF-TOKEN with --header.',
      422 => ' Send what it validates with --json-body.',
      >= 500 => ' `dartisan serve` shows the error.',
      _ => '',
    };
    throw _Refused(
      status == 0
          ? '$shown cannot be profiled.$hint'
          : '$shown answers $status, so there is nothing to profile.$hint',
    );
  }

  /// What was [measured] of each of the [kept] answers, where their queries
  /// come from out of the [traced] one, and the samples of their time.
  static List<ProfiledAnswer> _answers(
    Map<int, _Answer> kept,
    Map<String, Object?> measured,
    Map<String, Object?> traced,
    ProfileSamples samples,
    String root,
  ) {
    List<Map<String, Object?>> of(Map<String, Object?> taken, String key) =>
        (taken[key]! as List<Object?>).cast<Map<String, Object?>>();
    final origins = {
      for (final statement in of(traced, 'statements'))
        statement['sql']! as String: _placeOf(of(statement, 'places')),
    };
    final statements = [
      for (final statement in of(measured, 'statements'))
        statement['sql']! as String,
    ];
    final relations = {
      for (final sql in statements)
        sql: _relation(origins[sql]?.frames ?? const [], root),
    };
    return [
      for (final answer in of(measured, 'answers'))
        if (kept[answer['number']] case final got?)
          ProfiledAnswer(
            latencyUs: max(0, got.micros - (answer['apart_us']! as int)),
            apartUs: answer['apart_us']! as int,
            waitUs: answer['wait_us']! as int,
            databaseUs: answer['database_us']! as int,
            cpuUs: answer['cpu_us']! as int,
            stacks: samples.between(
              answer['from']! as int,
              answer['to']! as int,
            ),
            queries: [
              for (final [statement, count, time, wait]
                  in (answer['queries']! as List<Object?>)
                      .cast<List<Object?>>()
                      .map((query) => query.cast<int>()))
                ProfiledQuery(
                  statements[statement],
                  count: count.toDouble(),
                  timeMs: time / 1000,
                  poolWaitMs: wait / 1000,
                  origin: origins[statements[statement]]?.frames ?? const [],
                  otherPlaces: origins[statements[statement]]?.others ?? 0,
                  relation: relations[statements[statement]],
                ),
            ],
          ),
    ];
  }

  /// Of the [places] that ask a statement the one that does it most, and how
  /// many others there are.
  static ({List<ProfileFrame> frames, int others}) _placeOf(
    List<Map<String, Object?>> places,
  ) {
    final counts = <String, ({List<ProfileFrame> frames, int count})>{};
    for (final place in places) {
      final frames = [
        for (final frame
            in (place['frames']! as List<Object?>).cast<Map<String, Object?>>())
          ProfileFrame(
            frame['name']! as String,
            file: frame['file']! as String,
            line: frame['line']! as int,
            application: true,
          ),
      ];
      final at = ProfiledQuery.askedOf(frames)?.location ?? '';
      final before = counts[at];
      counts[at] = (
        frames: before?.frames ?? frames,
        count: (before?.count ?? 0) + (place['count']! as int),
      );
    }
    if (counts.isEmpty) {
      return (frames: const [], others: 0);
    }
    final most = counts.values.reduce((a, b) => b.count > a.count ? b : a);
    return (frames: most.frames, others: counts.length - 1);
  }

  static String? _relation(List<ProfileFrame> origin, String root) {
    for (final frame in origin) {
      try {
        final lines = File(p.join(root, frame.file)).readAsLinesSync();
        if (relationIn(lines[frame.line! - 1]) case final relation?) {
          return relation;
        }
      } on Object {
        continue; // Not readable, or changed meanwhile.
      }
    }
    return null;
  }
}

/// Why there is no profile.
final class _Refused implements Exception {
  _Refused(this.message);

  final String message;
}

/// The application is not in `APP_ENV=local` or `testing`.
final class _NotLocal implements Exception {
  _NotLocal(this.environment);

  final String environment;
}

/// [ends] says why the measurement cannot go on: [profileUserGone],
/// [profileStreamed] or [profileSaved].
typedef _Answer = ({int status, int micros, int bytes, String? ends});

final class _Request {
  _Request(this.method, this.path, this.headers, String? body)
    : body = body == null ? null : utf8.encode(body);

  final String method;
  final String path;
  final Map<String, String> headers;
  final List<int>? body;

  Uri uri(int port) => Uri.parse('http://127.0.0.1:$port$path');

  /// Sends it with the [secret] of this run and reads the answer to its end;
  /// status 0 for none.
  Future<_Answer> send(HttpClient client, int port, String secret) async {
    final watch = Stopwatch()..start();
    void Function()? abort;
    Future<_Answer> answer() async {
      final sent = await client.openUrl(method, uri(port));
      abort = sent.abort;
      sent.followRedirects = false;
      headers.forEach(sent.headers.set);
      sent.headers.set(profileHeader, secret);
      if (body case final body?) {
        sent.contentLength = body.length;
        sent.add(body);
      }
      final response = await sent.close();
      final ends = response.headers.value(profileHeader);
      var bytes = 0;
      if (ends == null) {
        await response.forEach((chunk) => bytes += chunk.length);
      } else {
        sent.abort(); // A stream may never end.
      }
      return (
        status: response.statusCode,
        micros: watch.elapsedMicroseconds,
        bytes: bytes,
        ends: ends,
      );
    }

    try {
      return await answer().timeout(ProfileCommand.limit);
    } on TimeoutException {
      abort?.call();
      rethrow;
    } on Object {
      abort?.call();
      return (
        status: 0,
        micros: watch.elapsedMicroseconds,
        bytes: 0,
        ends: null,
      );
    }
  }
}

/// What [reach] gives. Where it fails because the application ends just then,
/// that tells why, in [gone], and not the connection that was lost with it: its
/// end is only heard of a moment later.
@visibleForTesting
Future<T> orWhyItIsGone<T>(
  Future<T> Function() reach,
  Future<Never> gone, {
  Duration within = const Duration(seconds: 5),
}) async {
  try {
    return await reach();
  } on Object catch (error, stackTrace) {
    return gone.timeout(
      within,
      onTimeout: () => Error.throwWithStackTrace(error, stackTrace),
    );
  }
}

/// The process of the application, and its VM service.
final class _Server {
  _Server._(
    this.root,
    this._process,
    this._pid,
    this._service,
    this._isolate,
    this.port,
  );

  final String root;
  final Process _process;

  /// The application's own: `dart run` may have started it as another.
  final int _pid;
  final vm.VmService _service;
  final String _isolate;

  /// Where the application listens.
  final int port;

  /// How long the application has to compile and boot.
  static const Duration _startLimit = Duration(minutes: 3);

  static Future<_Server> start(String root, {required bool onlyLocal}) async {
    // Not `bin/dartisan.dart`: without the commands, and what those need, the
    // application compiles in a fraction of the time.
    final entry = File(p.join(root, profileEntryPath))
      ..createSync(recursive: true)
      ..writeAsStringSync(profileEntry);
    final process = await Process.start(dartExecutable(), [
      'run',
      // Any port of the loopback address; its URL holds a secret, which
      // is not shown.
      '--enable-vm-service=0/127.0.0.1',
      '--no-dds',
      ProfileCommand.program ?? entry.path,
      if (onlyLocal) profileOnlyLocal,
    ], workingDirectory: root);
    final uri = Completer<Uri>();
    final port = Completer<int>();
    final last = <String>[];
    var own = process.pid;
    String? refused;
    void read(Stream<List<int>> stream, {required bool errors}) => stream
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .listen((line) {
          if (line.startsWith(profileProcess)) {
            own = int.parse(line.substring(profileProcess.length));
          } else if (line.startsWith(profileRefused)) {
            refused = line.substring(profileRefused.length);
          } else if (line.startsWith(profileReady) && !port.isCompleted) {
            port.complete(int.parse(line.substring(profileReady.length)));
          } else if (_serviceLine.firstMatch(line) case final match?) {
            if (!uri.isCompleted) {
              uri.complete(Uri.parse(match[1]!));
            }
          } else if (errors && !port.isCompleted && last.length < 20) {
            last.add(line); // Why it does not start, as `serve` says it.
          }
        });
    read(process.stdout, errors: false);
    read(process.stderr, errors: true);
    final gone = process.exitCode.then<Never>((_) async {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      if (refused case final environment?) {
        throw _NotLocal(environment);
      }
      throw _Refused(['The application did not start.', ...last].join('\n'));
    });
    gone.ignore();
    try {
      final (service, isolate, bound) = await Future.any([
        gone,
        orWhyItIsGone(() async {
          final service = await _connect(await uri.future);
          final bound = await port.future;
          final isolates = (await service.getVM()).isolates!;
          return (service, isolates.first.id!, bound);
        }, gone),
      ]).timeout(_startLimit);
      return _Server._(root, process, own, service, isolate, bound);
    } on Object catch (error) {
      await _end(process, own);
      if (error is TimeoutException) {
        throw _Refused(
          'The application did not start within ${_startLimit.inMinutes} '
          'minutes.',
        );
      }
      rethrow;
    }
  }

  /// `vmServiceConnectUri`, but never through a proxy, and without a ping:
  /// that is for connections through others. This one ends with the process,
  /// which may be too busy to answer one in time.
  static Future<vm.VmService> _connect(Uri http) async {
    final client = HttpClient()..findProxy = (_) => 'DIRECT';
    final socket = await WebSocket.connect(
      '${http.replace(scheme: 'ws', path: '${http.path}ws')}',
      customClient: client,
    );
    final closed = Completer<void>();
    final messages = StreamController<Object?>();
    socket.listen(
      messages.add,
      onDone: () {
        client.close();
        unawaited(messages.close());
        closed.complete();
      },
    );
    return vm.VmService(
      messages.stream,
      socket.add,
      disposeHandler: socket.close,
      streamClosed: closed.future,
    );
  }

  /// Every question has an end: an application that never lets go of the CPU
  /// answers none.
  static Future<T> _bounded<T>(Future<T> answer) =>
      answer.timeout(ProfileCommand.limit);

  static final RegExp _serviceLine = RegExp(
    r'Dart VM service is listening on (http://\S+)',
  );

  Future<Map<String, Object?>> call(
    String extension,
    Map<String, String> parameters,
  ) async {
    final response = await _bounded(
      _service.callServiceExtension(
        extension,
        isolateId: _isolate,
        args: parameters,
      ),
    );
    return response.json!;
  }

  /// Forgets the samples so far, and takes them from now on.
  Future<void> startSampling() async {
    await _bounded(_service.setFlag('profiler', 'true'));
    await _bounded(_service.clearCpuSamples(_isolate));
    await _others(_service.clearCpuSamples);
  }

  /// Runs [body] for each isolate beside the one that answers: passwords are
  /// hashed there. One may end at any time, and has nothing to say then.
  Future<void> _others(Future<void> Function(String isolate) body) async {
    for (final isolate in (await _bounded(_service.getVM())).isolates!) {
      if (isolate.id != _isolate) {
        try {
          await _bounded(body(isolate.id!));
        } on vm.SentinelException {
          continue;
        } on vm.RPCError {
          continue;
        }
      }
    }
  }

  /// The stacks seen since [startSampling].
  Future<ProfileSamples> samples() async {
    final samples = ProfileSamples();
    await _samplesOf(_isolate, samples);
    await _others((id) => _samplesOf(id, samples));
    return samples;
  }

  Future<void> _samplesOf(String isolate, ProfileSamples into) async {
    final taken = await _bounded(_service.getCpuSamples(isolate, 0, 1 << 52));
    final functions = [
      for (final function in taken.functions ?? const <vm.ProfileFunction>[])
        _frameOf(function),
    ];
    into.add([
      for (final sample in taken.samples ?? const <vm.CpuSample>[])
        (
          at: sample.timestamp ?? 0,
          stack: ProfileStack(
            [
              for (final index in sample.stack ?? const <int>[])
                functions[index],
            ],
            1,
            elsewhere: isolate != _isolate,
          ),
        ),
    ]);
  }

  ProfileFrame _frameOf(vm.ProfileFunction function) {
    final ref = function.function;
    if (ref is! vm.FuncRef) {
      return ProfileFrame('${ref is vm.NativeFunction ? ref.name : ref}');
    }
    // A closure goes by the function it is written in.
    var named = ref;
    while (named.owner is vm.FuncRef) {
      named = named.owner as vm.FuncRef;
    }
    final owner = named.owner;
    final file = projectFile(function.resolvedUrl ?? '', root);
    return ProfileFrame(
      // A constructor has the name of its class.
      owner is vm.ClassRef &&
              (owner.name ?? '').isNotEmpty &&
              owner.name != named.name
          ? '${owner.name}.${named.name}'
          : '${named.name}',
      library: named.location?.script?.uri ?? '',
      file: file ?? '',
      line: named.location?.line,
      application: file != null,
    );
  }

  /// Ends the application; false when it could not be seen to end.
  Future<bool> stop() async {
    await _service.dispose().timeout(
      const Duration(seconds: 5),
      onTimeout: () {},
    );
    return _end(_process, _pid);
  }

  /// Ends [process] and the application, [own], that it runs or started:
  /// with its standard input, or by force when that is not enough. A signal
  /// is no end yet, so this waits until neither is there any more.
  static Future<bool> _end(Process process, int own) async {
    try {
      await process.stdin.close().timeout(const Duration(seconds: 1));
    } on Object {
      // It ended before.
    }
    Future<bool> ended(Duration limit) => process.exitCode
        .then((_) => true)
        .timeout(limit, onTimeout: () => false);
    if (await ended(const Duration(seconds: 8))) {
      return true;
    }
    // The application first: who started it ends with it.
    Process.killPid(own, ProcessSignal.sigkill);
    if (!await ended(const Duration(seconds: 3))) {
      process.kill(ProcessSignal.sigkill);
      if (!await ended(const Duration(seconds: 3))) {
        return false;
      }
    }
    final watch = Stopwatch()..start();
    while (Process.killPid(own, ProcessSignal.sigkill)) {
      if (watch.elapsed > const Duration(seconds: 5)) {
        return false;
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    return true;
  }
}
