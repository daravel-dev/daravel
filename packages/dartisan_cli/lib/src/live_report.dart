import 'coordinator_report.dart';
import 'project_commands.dart' show CheckStatus, DoctorCheck;

/// What a running server answered `dartisan doctor --live` with (the JSON
/// of `/_daravel/doctor`, #448), as doctor checks with what to do.
final class LiveReport {
  /// The report of [body], one process's answer, read at [now] (to tell a
  /// stale worker report).
  LiveReport(this.body, {DateTime? now}) : now = now ?? DateTime.now().toUtc();

  /// The answer.
  final Map<String, Object?> body;

  /// When it was read.
  final DateTime now;

  /// An event loop held longer than this delays every request of its
  /// isolate noticeably.
  static const double slowLagMs = 100;

  /// A wait for a pooled connection longer than this means the pool is
  /// too small for the load, or transactions hold connections too long.
  static const double slowPoolWaitMs = 100;

  /// Jobs waiting on one queue above this are a backlog worth a look.
  static const int queueBacklog = 1000;

  /// A worker report older than this: the worker stopped publishing.
  static const Duration staleReport = Duration(seconds: 30);

  /// Memory use above this share of the limit is close to an OOM kill.
  static const double memoryShare = 0.85;

  /// The checks, in the order of the sections of the answer.
  List<DoctorCheck> checks() => [
    ..._process(),
    ..._readiness(),
    ..._database(),
    ..._queues(),
    ..._isolates(),
    ..._metrics(),
  ];

  Map<String, Object?> _map(Object? value) =>
      value is Map ? value.cast<String, Object?>() : const <String, Object?>{};

  num? _num(Object? value) => value is num ? value : null;

  static String _mb(num bytes) => '${(bytes / (1024 * 1024)).round()} MB';

  static String _ms(num ms) =>
      ms >= 10 ? '${ms.round()} ms' : '${ms.toStringAsFixed(1)} ms';

  Iterable<DoctorCheck> _process() sync* {
    final process = _map(body['process']);
    final rss = _num(process['rss_bytes']);
    final limit = _num(process['memory_limit_bytes']);
    final what =
        'pid ${process['pid']}, ${body['environment']}, answered by '
        '${body['answered_by']}';
    if (body['draining'] == true) {
      yield DoctorCheck(
        CheckStatus.warning,
        'The server is draining ($what)',
        'It is shutting down: new connections go elsewhere.',
      );
    }
    if (rss == null) {
      return;
    }
    if (limit != null && limit > 0 && rss >= limit * memoryShare) {
      yield DoctorCheck(
        CheckStatus.warning,
        'Memory: ${_mb(rss)} of a ${_mb(limit)} limit ($what)',
        'Close to being killed for memory: lower APP_ISOLATES or '
            'DB_POOL_SIZE, raise the limit, or look for what grows.',
      );
    } else {
      yield DoctorCheck(
        CheckStatus.ok,
        'Memory: ${_mb(rss)}${limit == null ? '' : ' of a ${_mb(limit)} limit'}'
        ' ($what)',
      );
    }
  }

  Iterable<DoctorCheck> _readiness() sync* {
    final readiness = _map(body['readiness']);
    if (readiness['error'] case final Object error) {
      yield DoctorCheck(
        CheckStatus.error,
        'Readiness checks did not finish',
        '$error',
      );
      return;
    }
    final checks = _map(readiness['checks']);
    final failing = [
      for (final MapEntry(:key, :value) in checks.entries)
        if (_map(value)['ok'] != true)
          (
            key,
            _map(value)['error'],
            _map(value)['critical'] == false
                ? CheckStatus.warning
                : CheckStatus.error,
          ),
    ];
    if (failing.isEmpty) {
      if (checks.isNotEmpty) {
        yield DoctorCheck(
          CheckStatus.ok,
          'Readiness: ${checks.keys.join(', ')} pass',
        );
      }
      return;
    }
    for (final (name, error, status) in failing) {
      yield DoctorCheck(
        status,
        'Readiness check [$name] fails',
        error == null ? null : '$error',
      );
    }
  }

  Iterable<DoctorCheck> _database() sync* {
    final database = _map(body['database']);
    if (database.isEmpty) {
      return;
    }
    final name = database['connection'] ?? 'default';
    if (database['error'] case final Object error) {
      yield DoctorCheck(
        CheckStatus.error,
        'Database [$name]: SELECT 1 failed',
        '$error',
      );
      return;
    }
    final wait = _num(database['pool_wait_ms']);
    final took = _num(database['select_ms']) ?? 0;
    final pool = database['pool_size'];
    final poolText = pool == null ? '' : ', pool of $pool per isolate';
    if (wait != null && wait >= slowPoolWaitMs) {
      yield DoctorCheck(
        CheckStatus.warning,
        'Database [$name]: a query waited ${_ms(wait)} for a pooled '
            'connection$poolText',
        'Every connection was busy: raise DB_POOL_SIZE (within the '
            "database's max_connections), or keep transactions short "
            '(DB.transaction(timeout:)).',
      );
    } else {
      yield DoctorCheck(
        CheckStatus.ok,
        'Database [$name]: SELECT 1 in ${_ms(took)}'
        '${wait == null ? '' : ', ${_ms(wait)} waiting for a connection'}'
        '$poolText',
      );
    }
  }

  Iterable<DoctorCheck> _queues() sync* {
    final queues = _map(body['queues']);
    if (queues['error'] case final Object error) {
      yield DoctorCheck(
        CheckStatus.warning,
        'Queues: their sizes could not be read',
        '$error',
      );
      return;
    }
    final sizes = _map(queues['sizes']);
    if (sizes.isEmpty) {
      return;
    }
    final connection = queues['connection'];
    for (final MapEntry(:key, :value) in sizes.entries) {
      if (value is Map) {
        yield DoctorCheck(
          CheckStatus.warning,
          'Queue [$key] on [$connection]: its size could not be read',
          '${value['error']}',
        );
      } else if (value is num && value >= queueBacklog) {
        yield DoctorCheck(
          CheckStatus.warning,
          'Queue [$key] on [$connection]: $value jobs waiting',
          'The workers fall behind: run more of them (queue:work, '
              'SERVER_EMBED_QUEUE), or look for a job that got slower.',
        );
      }
    }
    final listed = [
      for (final MapEntry(:key, :value) in sizes.entries)
        if (value is num) '$key $value',
    ];
    if (listed.isNotEmpty) {
      yield DoctorCheck(
        CheckStatus.ok,
        'Queues on [$connection]: ${listed.join(', ')} waiting',
      );
    }
  }

  /// Whether every isolate of the process is in the answer: the
  /// coordinator answered, and as many isolates reported as the process
  /// runs. An incomplete answer passes its checks for the isolates it has
  /// only.
  bool get complete {
    final isolates = _map(body['isolates']);
    final expected = _num(isolates['expected']);
    return isolates['collected'] != false &&
        (expected == null || _map(isolates['workers']).length >= expected);
  }

  Iterable<DoctorCheck> _isolates() sync* {
    final isolates = _map(body['isolates']);
    final workers = _map(isolates['workers']);
    final expected = _num(isolates['expected']);
    if (isolates['collected'] == false) {
      yield DoctorCheck(
        CheckStatus.warning,
        'Isolates: only ${body['answered_by']} is in this answer',
        'The coordinator did not answer, so the other isolates\' reports '
            'are missing: their event loops and errors are not checked. The '
            'coordinator may be overloaded or gone; look at the log, and '
            'ask again.',
      );
    } else if (expected != null && workers.length < expected) {
      yield DoctorCheck(
        CheckStatus.warning,
        'Isolates: ${workers.length} of $expected reporting',
        'An isolate that has not reported since it started is missing: it '
            'may still be starting, be stuck or have exited. Look at the log, '
            'and ask again.',
      );
    }
    if (workers.isEmpty) {
      return;
    }
    yield DoctorCheck(
      CheckStatus.ok,
      'Isolates: ${workers.length} reporting '
      '(APP_ISOLATES=${isolates['configured']})',
    );
    for (final MapEntry(key: name, value: raw) in workers.entries) {
      final worker = _map(raw);
      final at = DateTime.tryParse('${worker['reported_at']}');
      if (at != null && now.difference(at) > staleReport) {
        yield DoctorCheck(
          CheckStatus.warning,
          '$name has not reported for ${now.difference(at).inSeconds} s',
          'Its event loop may be stuck, or it stopped: look at the log for '
              'a worker that exited or was restarted.',
        );
      }
      final peak = _num(worker['lag_peak_ms']);
      if (peak != null && peak >= slowLagMs) {
        yield DoctorCheck(
          CheckStatus.warning,
          '$name: its event loop was held up to ${_ms(peak)} in the last '
              'minutes',
          'Every request of that isolate waited as long: code that '
              'computes on it (a large JSON, a hash, an image) belongs in '
              'Concurrency.run, and a synchronous call (SQLite, a sync file '
              'read) holds it too.',
        );
      }
      final total = _num(worker['errors_total']) ?? 0;
      if (total > 0) {
        final records = worker['errors'] is List
            ? (worker['errors']! as List).map(_map).toList()
            : const <Map<String, Object?>>[];
        final last = records.length > 3
            ? records.sublist(records.length - 3)
            : records;
        yield DoctorCheck(
          CheckStatus.warning,
          '$name: $total error(s) logged since it started',
          [
            for (final record in last)
              '${record['time']} ${record['message']}'
                  '${record['error'] == null ? '' : ' (${record['error']}: ${record['detail']})'}',
          ].join('\n         '),
        );
      }
    }
  }

  Iterable<DoctorCheck> _metrics() sync* {
    final text = body['metrics'];
    if (text is! String || text.isEmpty) {
      return;
    }
    if (body['metrics_scope'] == 'worker') {
      yield DoctorCheck(
        CheckStatus.warning,
        'Metrics: ${body['answered_by']}\'s numbers only',
        'With METRICS_ENABLED=false the other isolates do not publish '
            'theirs, so the counts below miss them. Set METRICS_ENABLED=true '
            'for the whole process.',
      );
    }
    for (final advice in CoordinatorReport.parse(text).advice()) {
      yield DoctorCheck(CheckStatus.warning, 'Coordinator', advice);
    }
    final series = _series(text);
    double sum(String name) => (series[name] ?? const <String, double>{}).values
        .fold(0, (total, value) => total + value);
    final shed = sum('http_requests_shed_total');
    if (shed > 0) {
      yield DoctorCheck(
        CheckStatus.warning,
        '${shed.round()} request(s) refused with 503 by load shedding',
        'The server was at HTTP_MAX_IN_FLIGHT or HTTP_MAX_QUEUE_DELAY: add '
            'isolates or processes, or make the slow routes faster.',
      );
    }
    final logs = sum('log_lines_dropped_total');
    if (logs > 0) {
      yield DoctorCheck(
        CheckStatus.warning,
        '${logs.round()} log line(s) dropped',
        'The log output fell behind: drain the pipe (a process manager '
            'that reads stdout), or check the disk of a file channel.',
      );
    }
    for (final MapEntry(:key, :value)
        in (series['metrics_series_dropped_total'] ?? const {}).entries) {
      if (value > 0) {
        yield DoctorCheck(
          CheckStatus.warning,
          'Metrics: ${value.round()} label set(s) dropped ($key)',
          'A label takes unbounded values (an id in a route label): keep '
              'labels to a fixed set.',
        );
      }
    }
    final inFlight = series['http_requests_in_flight'] ?? const {};
    if (inFlight.length >= 2) {
      final values = inFlight.values.toList()..sort();
      final median = values[values.length ~/ 2];
      final hottest = inFlight.entries.reduce(
        (a, b) => a.value >= b.value ? a : b,
      );
      if (hottest.value >= 4 &&
          hottest.value >= 3 * (median < 1 ? 1 : median)) {
        yield DoctorCheck(
          CheckStatus.warning,
          'Uneven load: ${hottest.key} has ${hottest.value.round()} requests '
              'in flight, the median worker ${median.round()}',
          'The kernel spreads connections over the shared port unevenly; '
              'long-lived connections (SSE, WebSockets) stay where they '
              'landed. More processes (APP_PROCESSES) behind a proxy spread '
              'them evenly.',
        );
      }
    }
  }

  /// The series of [text] (Prometheus), by metric and label set.
  static Map<String, Map<String, double>> _series(String text) {
    final line = RegExp(r'^([a-zA-Z_:][a-zA-Z0-9_:]*)(\{[^}]*\})?\s+(\S+)');
    final series = <String, Map<String, double>>{};
    for (final raw in text.split('\n')) {
      final match = line.firstMatch(raw.trim());
      if (match == null) {
        continue;
      }
      final value = double.tryParse(match[3]!);
      if (value == null) {
        continue;
      }
      (series[match[1]!] ??= <String, double>{})[match[2] ?? ''] = value;
    }
    return series;
  }
}
