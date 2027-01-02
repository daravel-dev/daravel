import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:meta/meta.dart';

import '../database/connection_waits.dart';
import '../database/query_executor.dart' show PoolExhaustedException;
import '../database/connection_waits_slot.dart';
import '../foundation/application.dart';
import '../foundation/container.dart';
import '../foundation/env.dart';
import '../foundation/processors.dart';
import '../foundation/retry_after.dart';
import '../foundation/shared_result.dart';
import '../logging/logger.dart';
import 'direct_local_request.dart';
import '../support/request_id.dart';
import 'buffered_web_socket.dart';
import 'concurrency_controller.dart';
import 'exception_handler.dart';
import 'graceful_server_socket.dart';
import 'handler_concurrency.dart';
import 'handler_gate.dart';
import 'headers.dart';
import 'http_exceptions.dart';
import 'kernel.dart';
import 'line_door.dart';
import 'loop_line.dart';
import 'loop_patience.dart';
import 'multipart.dart';
import 'refusal_line.dart';
import 'request.dart';
import 'request_framing.dart';
import 'realtime.dart';
import 'response.dart';
import 'serve_clock.dart';
import 'sse_body.dart';
import 'stop_census.dart';
import 'server_transport.dart';
import 'transport_handshake.dart';
import 'websocket_guard.dart';

part 'transport_serving.dart';

/// A group of embedded queue workers (`SERVER_EMBED_QUEUE_WORKERS`):
/// [processes] isolates beside the HTTP server, each a `queue:work` on
/// [queues] in that order, as one program of Supervisor
/// (`queue:work --queue=media`, `numprocs=2`) or one supervisor of a
/// Horizon environment runs them (#493).
///
/// One serial worker lets a long job hold back every queue: a group of its
/// own for the slow queue keeps the others moving, and more than one
/// process on a queue runs its jobs side by side, each reserved by one
/// worker (the queue driver reserves a job atomically).
final class EmbeddedQueueWorkers {
  /// [processes] workers on [queues].
  EmbeddedQueueWorkers(Iterable<String> queues, {this.processes = 1})
    : queues = List.unmodifiable(queues) {
    if (this.queues.isEmpty) {
      throw ArgumentError.value(queues, 'queues', 'names no queue');
    }
    if (processes < 1 || processes > maxProcesses) {
      throw ArgumentError.value(
        processes,
        'processes',
        'must be from 1 to $maxProcesses',
      );
    }
  }

  /// The environment variable [parse] reads.
  static const String variable = 'SERVER_EMBED_QUEUE_WORKERS';

  /// The most processes of one group: a typo (`*200`) rather than a plan.
  static const int maxProcesses = 64;

  /// Reads `SERVER_EMBED_QUEUE_WORKERS`: groups separated by `;`, each the
  /// queues of its workers separated by `,`, in the order they are worked,
  /// and `*N` after them for N workers (N in digits): `webhooks,messages;media*2` is one
  /// worker on `webhooks` then `messages`, and two on `media`. Spaces
  /// around the names are dropped; an empty value is no group. A group
  /// without a queue, or a count that is not a number from 1 to
  /// [maxProcesses], is an [ArgumentError] naming the variable.
  static List<EmbeddedQueueWorkers> parse(String value) {
    Never refuse(String why) => throw ArgumentError.value(value, variable, why);
    final groups = <EmbeddedQueueWorkers>[];
    for (final raw in value.split(';')) {
      var group = raw.trim();
      if (group.isEmpty) {
        continue;
      }
      var processes = 1;
      final star = group.lastIndexOf('*');
      if (star >= 0) {
        // Digits only: int.parse would take `+2` and `0x10`.
        final digits = group.substring(star + 1).trim();
        final count = RegExp(r'^[0-9]{1,3}$').hasMatch(digits)
            ? int.parse(digits)
            : null;
        if (count == null || count < 1 || count > maxProcesses) {
          refuse(
            'the number after * in "$group" must be from 1 to $maxProcesses',
          );
        }
        processes = count;
        group = group.substring(0, star);
      }
      final queues = [
        for (final name in group.split(','))
          if (name.trim().isNotEmpty) name.trim(),
      ];
      if (queues.isEmpty || queues.any((name) => name.contains('*'))) {
        refuse('"$raw" names no queue');
      }
      groups.add(EmbeddedQueueWorkers(queues, processes: processes));
    }
    return List.unmodifiable(groups);
  }

  /// The queues each worker works, in that order.
  final List<String> queues;

  /// How many workers, each in its own isolate.
  final int processes;

  /// As [parse] reads it: `media*2`, `webhooks,messages`.
  @override
  String toString() =>
      '${queues.join(',')}${processes == 1 ? '' : '*$processes'}';
}

/// When a server that nears the memory limit of its container warns, and
/// when it restarts (`SERVER_MEMORY_*`), in percent of the limit.
///
/// At the limit the kernel kills the process: every isolate, and every
/// request in flight. `Application.serveWith` and [Supervisor] read the
/// memory in use (without the page cache, which the kernel drops first)
/// every five seconds, and act on five readings in a row. Without a limit
/// of a cgroup (another system than Linux, a server that may use the whole
/// machine) nothing is read.
final class MemoryThresholds {
  /// Warns at [warnPercent] and restarts at [restartPercent]; null is never.
  const MemoryThresholds({
    this.warnPercent = 80,
    this.restartPercent,
    this.failReadiness = false,
  }) : assert(
         !failReadiness || (warnPercent != null && restartPercent != null),
         'failReadiness needs warnPercent and restartPercent',
       );

  /// Reads `SERVER_MEMORY_WARN_PERCENT` (80), `SERVER_MEMORY_RESTART_PERCENT`
  /// (off) and `SERVER_MEMORY_FAIL_READINESS` (false); `0` is never. A child
  /// of `APP_PROCESSES` watches nothing: its supervisor does, for all.
  factory MemoryThresholds.fromEnv(Env env) {
    if (env.has('DARAVEL_PROCESS_INDEX')) {
      return never;
    }
    const warnAt = 'SERVER_MEMORY_WARN_PERCENT';
    const restartAt = 'SERVER_MEMORY_RESTART_PERCENT';
    const unready = 'SERVER_MEMORY_FAIL_READINESS';
    int? percent(String name, int fallback) {
      final value = env.integer(name, fallback);
      if (value < 0 || value > 100) {
        throw ArgumentError.value(value, name, 'must be from 0 (off) to 100');
      }
      return value == 0 ? null : value;
    }

    final warn = percent(warnAt, 80);
    final restart = percent(restartAt, 0);
    final failReadiness = env.boolean(unready);
    if (warn != null && restart != null && restart <= warn) {
      throw ArgumentError.value(
        restart,
        restartAt,
        'must be above $warnAt ($warn)',
      );
    }
    if (failReadiness && (warn == null || restart == null)) {
      // With no requests its memory need not fall again: only the restart
      // brings the instance back.
      throw ArgumentError.value(true, unready, 'needs $warnAt and $restartAt');
    }
    return MemoryThresholds(
      warnPercent: warn,
      restartPercent: restart,
      failReadiness: failReadiness,
    );
  }

  /// Watches nothing.
  static const MemoryThresholds never = MemoryThresholds(warnPercent: null);

  /// The exit code of a server that stopped at [restartPercent], for its
  /// process manager to start it again: that of `queue:work --memory`.
  static const int exitCode = 12;

  /// Logs one warning from this part of the limit on.
  final int? warnPercent;

  /// Drains as on `SIGTERM` and exits with [exitCode] from this part on; the
  /// supervisor of `APP_PROCESSES` replaces the process that holds the most
  /// memory instead, one at a time.
  final int? restartPercent;

  /// Whether `/up/ready` fails from [warnPercent] on, so that a load
  /// balancer stops sending requests before the restart, which then comes
  /// after a minute at the latest. Only with other instances to take them.
  /// The processes of `APP_PROCESSES` ignore it: one at a time fails its
  /// readiness, while it drains.
  final bool failReadiness;

  /// The first of the two, or null when neither is set.
  @internal
  int? get first => warnPercent ?? restartPercent;
}

/// Options for [Application.serve].
final class ServeOptions {
  /// Options for serving; the defaults come from `.env` through
  /// `ServeOptions.fromEnv`.
  const ServeOptions({
    this.host = '127.0.0.1',
    this.port = 8000,
    this.isolates = 1,
    this.shared = true,
    this.idleTimeout = const Duration(seconds: 60),
    this.shutdownTimeout = const Duration(seconds: 30),
    this.requestTimeout = const Duration(seconds: 30),
    this.sendTimeout = const Duration(seconds: 300),
    this.handleSignals = true,
    this.readyTimeout = const Duration(seconds: 30),
    this.embedQueue = false,
    this.embedScheduler = false,
    this.embedWorkers = const <String>[],
    this.embedQueueWorkers = const <EmbeddedQueueWorkers>[],
    this.maxInFlight,
    this.maxQueueDelay,
    this.maxConcurrency,
    this.concurrency,
    this.maxBodyBytes = defaultMaxBodyBytes,
    this.maxHeaderBytes = defaultMaxHeaderBytes,
    this.maxHeaderLineBytes = defaultMaxHeaderLineBytes,
    this.maxHeaders = defaultMaxHeaders,
    this.accessLog = true,
    this.drainGrace = const Duration(milliseconds: 250),
    this.drainDelay = Duration.zero,
    this.engine,
    this.memory = const MemoryThresholds(),
    this.reportForcedStop = false,
  });

  /// The exit code of a server whose stop was forced, when
  /// [reportForcedStop] asks for one.
  static const int forcedStopExitCode = 13;

  /// The [engine] that is `dart:io`'s, the default.
  static const String ioEngine = 'io';

  /// The body limit a request starts with: [Request.defaultMaxBodyBytes]
  /// (50 MiB, the widest limit `BodyLimitsMiddleware` applies).
  static const int defaultMaxBodyBytes = Request.defaultMaxBodyBytes;

  /// The default of [maxHeaderBytes]: 32 KiB, about what nginx's default
  /// buffers hold (`large_client_header_buffers 4 8k`), twice Node's
  /// default (16 KiB) and half of an AWS load balancer's (64 KiB).
  static const int defaultMaxHeaderBytes = 32 * 1024;

  /// The default of [maxHeaderLineBytes]: 16 KiB, an AWS load balancer's
  /// limit for one header; nginx's default is 8 KiB per line, so a request
  /// that passes nginx passes here.
  static const int defaultMaxHeaderLineBytes = 16 * 1024;

  /// The default of [maxHeaders]: 100, Apache's `LimitRequestFields`
  /// (`DEFAULT_LIMIT_REQUEST_FIELDS` in httpd.h). `dart:io` sets no limit
  /// on the number of headers, only on their total size (1 MiB).
  static const int defaultMaxHeaders = 100;

  /// Reads `APP_HOST` / `APP_PORT`, overridable by explicit arguments.
  ///
  /// Without `APP_PORT`, the `PORT` variable injected by Cloud Run, Railway,
  /// Render, Fly.io and Heroku is used, and the host then defaults to
  /// `0.0.0.0` so the platform can reach the server (`APP_HOST` still
  /// wins). Otherwise the defaults are `127.0.0.1:8000`.
  ///
  /// [handleSignals] is not read from the environment: a server that a
  /// command starts beside its own work, such as Horizon's dashboard, passes
  /// `false` and keeps the limits `serve` applies.
  factory ServeOptions.fromEnv(
    Env env, {
    String? host,
    int? port,
    bool handleSignals = true,
    int? isolates,
    bool? embedQueue,
    bool? embedScheduler,
    List<String>? embedWorkers,
    List<EmbeddedQueueWorkers>? embedQueueWorkers,
    int? maxInFlight,
    Duration? maxQueueDelay,
    int? maxConcurrency,
    HandlerConcurrency? concurrency,
  }) {
    if (maxConcurrency != null && concurrency != null) {
      throw ArgumentError.value(
        concurrency,
        'concurrency',
        'cannot be given together with maxConcurrency',
      );
    }
    concurrency?.checkBounds('concurrency');
    final mode =
        concurrency ??
        (maxConcurrency == null ? _concurrencyFromEnv(env) : null);
    final platformPort = env.filled('APP_PORT') != null
        ? null
        : env.maybeString('PORT');
    final platform = platformPort != null && int.tryParse(platformPort) != null;
    return ServeOptions(
      host:
          host ??
          env.filled('APP_HOST') ??
          (platform ? '0.0.0.0' : '127.0.0.1'),
      port:
          port ??
          (platform ? int.parse(platformPort) : env.integer('APP_PORT', 8000)),
      isolates: isolates ?? env.integer('APP_ISOLATES', 1),
      shutdownTimeout: env.duration(
        'SHUTDOWN_TIMEOUT',
        const Duration(seconds: 30),
      ),
      drainDelay: env.duration('SHUTDOWN_DRAIN_DELAY', Duration.zero),
      memory: MemoryThresholds.fromEnv(env),
      reportForcedStop: env.boolean('SHUTDOWN_REPORT_FORCED'),
      readyTimeout: _readyTimeoutFromEnv(env),
      requestTimeout: env.duration(
        'HTTP_REQUEST_TIMEOUT',
        const Duration(seconds: 30),
      ),
      idleTimeout: env.duration(
        'HTTP_IDLE_TIMEOUT',
        const Duration(seconds: 60),
      ),
      sendTimeout: env.duration(
        'HTTP_SEND_TIMEOUT',
        const Duration(seconds: 300),
      ),
      embedQueue: embedQueue ?? env.boolean('SERVER_EMBED_QUEUE'),
      embedScheduler: embedScheduler ?? env.boolean('SERVER_EMBED_SCHEDULER'),
      embedWorkers: [
        for (final name
            in embedWorkers ??
                env.list('SERVER_EMBED_WORKERS', const <String>[]))
          if (name.trim().isNotEmpty) name.trim(),
      ],
      embedQueueWorkers:
          embedQueueWorkers ??
          EmbeddedQueueWorkers.parse(
            env.maybeString(EmbeddedQueueWorkers.variable) ?? '',
          ),
      maxInFlight: maxInFlight == null
          ? _maxInFlightFromEnv(env)
          : maxInFlight == 0
          ? null
          : maxInFlight,
      maxQueueDelay: maxQueueDelay == null
          ? _maxQueueDelayFromEnv(env)
          : maxQueueDelay == Duration.zero
          ? null
          : maxQueueDelay,
      maxConcurrency: mode != null
          ? mode.limit
          : maxConcurrency == null
          ? _maxConcurrencyFromEnv(env)
          : _maxConcurrencyOf(maxConcurrency, 'maxConcurrency'),
      concurrency: mode != null && mode.isAuto ? mode : null,
      maxBodyBytes: _maxBodyFromEnv(env),
      maxHeaderBytes: _limitFromEnv(
        env,
        'HTTP_MAX_HEADER_BYTES',
        defaultMaxHeaderBytes,
      ),
      maxHeaderLineBytes: _limitFromEnv(
        env,
        'HTTP_MAX_HEADER_LINE_BYTES',
        defaultMaxHeaderLineBytes,
      ),
      maxHeaders: _limitFromEnv(env, 'HTTP_MAX_HEADERS', defaultMaxHeaders),
      accessLog: env.boolean('HTTP_ACCESS_LOG', true),
      engine: env.maybeString('DARAVEL_ENGINE'),
      handleSignals: handleSignals,
    );
  }

  /// `SERVER_READY_TIMEOUT`: 30 seconds when unset or empty. No worker is
  /// ready in no time, so `0` would end every start: it is refused rather
  /// than read as "no limit", which `0` means for other settings.
  static Duration _readyTimeoutFromEnv(Env env) {
    const name = 'SERVER_READY_TIMEOUT';
    final value = env.duration(name, const Duration(seconds: 30));
    if (value <= Duration.zero) {
      throw ArgumentError.value(
        env.maybeString(name),
        name,
        'must be longer than 0, such as 90s or 2m',
      );
    }
    return value;
  }

  /// A limit from [name]: unset means [fallback], `0` no limit.
  static int? _limitFromEnv(Env env, String name, int fallback) {
    final value = env.integer(name, fallback);
    if (value < 0) {
      throw ArgumentError.value(
        value,
        name,
        'must be a positive number, or 0 for no limit',
      );
    }
    return value == 0 ? null : value;
  }

  /// `HTTP_MAX_BODY` in bytes: unset means [defaultMaxBodyBytes], `0` no
  /// limit.
  static int? _maxBodyFromEnv(Env env) {
    final value = env.integer('HTTP_MAX_BODY', defaultMaxBodyBytes);
    if (value < 0) {
      throw ArgumentError.value(
        value,
        'HTTP_MAX_BODY',
        'must be a positive number of bytes, or 0 for no limit',
      );
    }
    return value == 0 ? null : value;
  }

  /// The [maxQueueDelay] of `ServeOptions.fromEnv` in production
  /// (`APP_ENV=production`, or `APP_ENV` unset) when `HTTP_MAX_QUEUE_DELAY`
  /// is unset or empty: 500 ms. A worker then refuses requests only while
  /// its event loop is half a second behind, or while its queries wait half
  /// a second for a pooled database connection, which a healthy worker
  /// never does: a garbage collection is not refused, and in a load test
  /// neither were bursts of 200 requests sent at once that the worker took
  /// about 1.3 s to clear (Deployment guide, "Load shedding"). Outside
  /// production there is no default, so a paused debugger does not shed
  /// the requests behind it.
  static const Duration defaultMaxQueueDelay = Duration(milliseconds: 500);

  /// Reads [value] as `HTTP_MAX_QUEUE_DELAY` and `serve --max-queue-delay`
  /// take it: a duration (`500ms`, `1s`, a bare number of seconds), or `0`
  /// or `off` (in any case) for no limit, which returns `null`. Throws
  /// [EnvException] for anything else, an empty [value] included.
  static Duration? parseMaxQueueDelay(String value) {
    final trimmed = value.trim();
    if (trimmed.toLowerCase() == 'off') {
      return null;
    }
    final parsed = Env.fromMap({'HTTP_MAX_QUEUE_DELAY': trimmed})
        .duration('HTTP_MAX_QUEUE_DELAY');
    return parsed <= Duration.zero ? null : parsed;
  }

  /// `HTTP_MAX_QUEUE_DELAY`: `0` or `off` means no limit; unset or empty
  /// means [defaultMaxQueueDelay] in production and no limit elsewhere.
  /// `APP_ENV` is read as `AppConfig` reads it (unset is production).
  static Duration? _maxQueueDelayFromEnv(Env env) {
    final raw = env.maybeString('HTTP_MAX_QUEUE_DELAY');
    if (raw == null || raw.trim().isEmpty) {
      return env.string('APP_ENV', 'production') == 'production'
          ? defaultMaxQueueDelay
          : null;
    }
    return parseMaxQueueDelay(raw);
  }

  /// `auto`, `auto:MIN-MAX` and `off` of `HTTP_MAX_CONCURRENCY`; unset or
  /// empty means `auto`, in every environment. A number is left to
  /// [_maxConcurrencyFromEnv], and anything else is refused.
  static HandlerConcurrency? _concurrencyFromEnv(Env env) {
    final raw = env.maybeString('HTTP_MAX_CONCURRENCY')?.trim().toLowerCase();
    if (raw == null || raw.isEmpty) {
      return const HandlerConcurrency.auto();
    }
    if (int.tryParse(raw) != null) {
      return null;
    }
    return HandlerConcurrency.parse(raw);
  }

  /// A number of `HTTP_MAX_CONCURRENCY`: `0` means no limit.
  static int? _maxConcurrencyFromEnv(Env env) => _maxConcurrencyOf(
    env.integer('HTTP_MAX_CONCURRENCY', 0),
    'HTTP_MAX_CONCURRENCY',
  );

  /// A negative number is refused from the environment and as an argument
  /// of [fromEnv] ([name] says which). The constructor takes it as no
  /// limit, and `Application.serveWith` refuses it before anything starts.
  static int? _maxConcurrencyOf(int value, String name) {
    if (value < 0) {
      throw ArgumentError.value(
        value,
        name,
        'must be a positive integer, or 0 for no limit',
      );
    }
    return value == 0 ? null : value;
  }

  /// `HTTP_MAX_IN_FLIGHT`: unset, empty or `0` means no limit.
  static int? _maxInFlightFromEnv(Env env) {
    final value = env.integer('HTTP_MAX_IN_FLIGHT', 0);
    if (value < 0) {
      throw ArgumentError.value(
        value,
        'HTTP_MAX_IN_FLIGHT',
        'must be a positive integer, or 0 for no limit',
      );
    }
    return value == 0 ? null : value;
  }

  /// The address listened on (`APP_HOST`, `127.0.0.1`).
  final String host;

  /// The port (`APP_PORT`, 8000).
  final int port;

  /// Number of HTTP worker isolates (`APP_ISOLATES`, `serve --isolates`).
  /// Above 1, `Application.serveWith` runs a supervisor + workers (ADR-004).
  final int isolates;

  /// Whether several isolates may listen on the port.
  final bool shared;

  /// How long a keep-alive connection may sit without a request before
  /// the server closes it (`HTTP_IDLE_TIMEOUT`, 60 s): the bound on idle
  /// sockets a client opens and never uses, between requests. Within a
  /// request the handler is bounded by [requestTimeout], and a body the
  /// application does not read is not waited for (see
  /// [ServerEngine.unreadBodyDrainLimit]): a client that takes nothing of
  /// that answer for this long is let go, of one up to 64 KB after a second.
  final Duration idleTimeout;

  /// How long shutdown waits for requests in progress (`SHUTDOWN_TIMEOUT`).
  final Duration shutdownTimeout;

  /// Whether a stop that cut requests or jobs off, because [shutdownTimeout]
  /// was over, ends `Application.serveWith` with [forcedStopExitCode] instead
  /// of 0 (`SHUTDOWN_REPORT_FORCED`). A stop that ended with another code for
  /// a reason of its own (a crash, the memory limit) keeps it.
  final bool reportForcedStop;

  /// How long a drain keeps the connections accepted just before it, while
  /// no new one is accepted, so their requests arrive and are answered
  /// ([GracefulServerSocket]); bounded by [shutdownTimeout]. A request that
  /// has arrived when it is over is still read and answered. Zero closes the
  /// idle ones at once, as before.
  final Duration drainGrace;

  /// How long a drain keeps accepting connections, readiness already
  /// failing, before it closes the port (`SHUTDOWN_DRAIN_DELAY`, none by
  /// default): a proxy whose health checks have not seen the `503` yet
  /// still sends requests, and they are answered (`Connection: close`)
  /// rather than reset in the port's backlog when it closes. Set it to the
  /// proxy's health-check interval behind a swap (`APP_PROCESSES`) or a
  /// load balancer that checks `/up/ready`. It comes out of the time the
  /// requests in flight have within [shutdownTimeout], so it takes at most
  /// half of it (a longer one is cut, with a warning at the start).
  final Duration drainDelay;

  /// When the server warns of its memory, and when it restarts
  /// (`SERVER_MEMORY_WARN_PERCENT`, `SERVER_MEMORY_RESTART_PERCENT`).
  /// `Application.serveWith` and the supervisors read it; a
  /// [ServerEngine] on its own does not.
  final MemoryThresholds memory;

  /// Default handler timeout (routes may override with `RouteEntry.timeout`);
  /// `null` disables it.
  final Duration? requestTimeout;

  /// How long a client may take nothing of its answer while some of that
  /// waits for it, before its connection is ended (`HTTP_SEND_TIMEOUT`,
  /// 300 s; zero for no limit). It counts from the last byte the client took,
  /// not from the start of the answer. What the server's system has taken and
  /// the client has not confirmed waits too. A stream of which the client has
  /// all is not cut, however long its source is quiet, nor an upgraded
  /// WebSocket, which has limits of its own.
  ///
  /// It holds while the answer is written. That is over once the server's system
  /// has all of it, which may be megabytes before the client has: the request is
  /// over then, and a client that takes nothing of the rest is no failed write
  /// ([ServerEngine.writeFailures]).
  ///
  /// The system of a client that reads slowly makes room in steps, and may
  /// confirm nothing between two of them: that of Windows confirms 2 MiB at a
  /// time. So with 300 s a client that takes less than about 7 KB a second can
  /// be cut, and a shorter limit cuts faster ones. The server looks once a
  /// second and counts its looks, so a client is usually cut up to two seconds
  /// later than this says, and later still when the isolate is busy: a limit of
  /// less than a second is one of about two.
  ///
  /// On `dart:io` it holds on Linux alone, which tells how many bytes arrived;
  /// before 4.6 not for a client that has no room left. Elsewhere no client is
  /// disconnected for this, except from an answer held in memory, of more than
  /// 64 KB, that does not wait for the rest of the request's body: one that was
  /// not read and has not arrived, or was refused while it was read. The server
  /// sends that in parts and sees each one leave. A streamed one or a file is
  /// written as any other.
  final Duration sendTimeout;

  /// Whether this engine installs SIGINT/SIGTERM handlers (workers under a
  /// supervisor leave signals to the supervisor).
  final bool handleSignals;

  /// How long the supervisor waits for a worker isolate to boot and bind
  /// the port, at the start and after a restart, and that of `APP_PROCESSES`
  /// for a process, at the start and in a swap (`SERVER_READY_TIMEOUT`,
  /// 30 s).
  final Duration readyTimeout;

  /// Runs a queue worker in its own isolate next to the HTTP workers
  /// (`serve --embed-queue`, `SERVER_EMBED_QUEUE`).
  final bool embedQueue;

  /// Runs the scheduler in its own isolate, so no cron entry is needed
  /// (`serve --embed-scheduler`, `SERVER_EMBED_SCHEDULER`).
  final bool embedScheduler;

  /// Embedded isolates registered with `withEmbeddedWorker`, run beside
  /// the HTTP server (`serve --embed-worker=<name>`, repeatable;
  /// `SERVER_EMBED_WORKERS=a,b`).
  final List<String> embedWorkers;

  /// The queue workers [embedQueue] runs, each in its own isolate
  /// (`SERVER_EMBED_QUEUE_WORKERS=webhooks,messages;media*2`): empty for
  /// the one worker on `SERVER_EMBED_QUEUES` (#493).
  final List<EmbeddedQueueWorkers> embedQueueWorkers;

  /// The isolates of the embedded queue worker when it runs: one per
  /// worker of [embedQueueWorkers], else 1.
  int get embeddedQueueIsolates => embedQueueWorkers.isEmpty
      ? 1
      : embedQueueWorkers.fold(0, (sum, group) => sum + group.processes);

  /// How many isolates run beside the HTTP server: the queue workers
  /// ([embedQueue], [embeddedQueueIsolates]), one for the scheduler
  /// ([embedScheduler]) and one for each of [embedWorkers].
  int get embeddedIsolates =>
      (embedQueue ? embeddedQueueIsolates : 0) +
      (embedScheduler ? 1 : 0) +
      embedWorkers.length;

  /// How many connections may wait in the kernel to be accepted, on every
  /// engine. `dart:io` asks for 128 by itself, and the kernel drops what
  /// finds the queue full without a word: its client tries again after 1, 3
  /// and 7 seconds, and no limit of the server sees it. The kernel caps the
  /// number (`net.core.somaxconn`, 4096 on Linux since 5.4).
  static const int listenBacklog = 4096;

  /// Load shedding (`HTTP_MAX_IN_FLIGHT`, `serve --max-in-flight`): the
  /// most requests one worker isolate handles at once. Beyond it a request
  /// is refused with `503 Service Unavailable` and `Retry-After`, before
  /// routing, middleware or a request scope run, so an overloaded worker fails
  /// fast instead of queueing until every client times out. That is at once,
  /// but for those an engine has read together (the native one): they have a
  /// turn of the event loop more, in which the ones before them may end.
  /// The health probes are never refused. `null` (the default) sets no
  /// limit. Under a supervisor the limit is per worker, so the server
  /// takes up to `APP_ISOLATES × HTTP_MAX_IN_FLIGHT` requests at once.
  final int? maxInFlight;

  /// Load shedding by queue delay (`HTTP_MAX_QUEUE_DELAY`,
  /// `serve --max-queue-delay`): a request that would wait for the worker for
  /// longer than this is refused with `503` like [maxInFlight]. Not in a burst,
  /// though: until somebody has been waiting, without a break, for three times
  /// as long, nobody is refused for it (a wait of less than a tenth of this is a
  /// break). After that, whoever comes is refused if those in line will take
  /// longer than this, and one in line only if its turn comes after one and a
  /// half times this. This catches synchronous work: a handler that only touches
  /// SQLite or the CPU finishes within one event-loop turn, so it never counts
  /// as in flight, and the queue in front of it is invisible to [maxInFlight].
  /// The wait is how late the event loop ran when the request was read, and the
  /// time since. And requests are refused while
  /// queries keep waiting longer than this for a pooled database connection
  /// (`ServerEngine.recordPoolWait`), or would if
  /// [HandlerConcurrency.auto] kept no request in line. A pool that gives
  /// nobody a connection refuses a request as it asks for its first one
  /// ([ConnectionWaits]). And behind [maxConcurrency] or [concurrency], a
  /// request that would wait longer than this in a line that keeps growing
  /// is refused. `null` turns it off. It is the
  /// constructor's default; `ServeOptions.fromEnv` gives
  /// [defaultMaxQueueDelay] in production when `HTTP_MAX_QUEUE_DELAY` is
  /// unset, and `HTTP_MAX_QUEUE_DELAY=0` or `off` turns it off there.
  final Duration? maxQueueDelay;

  /// The most requests whose handler one worker isolate runs at once
  /// (`HTTP_MAX_CONCURRENCY`, `serve --max-concurrency`): the middleware,
  /// the route and the controller. A request beyond it waits its turn, in
  /// the order the requests arrived, and holds nothing but itself while
  /// it waits; the handler's slot is given back when the handler has
  /// returned its response or thrown, before the response is written and
  /// before `terminate()`, so a client that reads slowly, a streamed
  /// response and an open WebSocket hold none.
  ///
  /// A worker that takes every request at once keeps what each of them has
  /// loaded alive until its turn comes round again; with hundreds of
  /// requests waiting on the same database that is memory the garbage
  /// collector must trace over and over, and the worker answers fewer
  /// requests a second than it does with a few at a time.
  ///
  /// A request that waits counts as in flight ([maxInFlight] bounds how
  /// many may wait), and its wait counts as queue delay: [maxQueueDelay]
  /// refuses a new request that would wait longer in the line it finds, once
  /// that line keeps growing or its first has waited that long. Only in a
  /// line that keeps growing are those refused as well who have waited half
  /// as long again. Otherwise a request waits for as long as the handlers before
  /// it take, with no deadline of its own, also while the server drains: [requestTimeout] starts when the handler
  /// does. A handler that timeout cuts off gives its turn back while what
  /// it was doing goes on, so more than the limit can be at work behind a
  /// service that does not answer. A request body is read by the handler:
  /// a client that sends its body slowly holds a turn until the body has
  /// arrived or the timeout ends the handler. The timeout covers the
  /// route's middleware and its controller: the application's global
  /// middleware runs with the turn held and no timeout.
  ///
  /// The health probes, `/metrics` and a broadcast being published never
  /// wait. `null`, or a number below 1, sets no limit. It is the
  /// constructor's default; `ServeOptions.fromEnv` gives
  /// [HandlerConcurrency.auto] as [concurrency] when `HTTP_MAX_CONCURRENCY`
  /// is unset, and `HTTP_MAX_CONCURRENCY=0` or `off` turns it off there.
  /// Under a supervisor the limit is per worker.
  final int? maxConcurrency;

  /// The same limit, with the choice to let the worker set it:
  /// [HandlerConcurrency.auto] is `HTTP_MAX_CONCURRENCY=auto`. Give this
  /// or [maxConcurrency]: with both, this one applies.
  /// [ServeOptions.fromEnv] fills it in for `auto`, which is its default,
  /// and [maxConcurrency] for a number.
  ///
  /// With `auto` the worker counts the handlers that wait for a pooled
  /// database connection, also without [maxQueueDelay].
  final HandlerConcurrency? concurrency;

  /// The body limit every request starts with (`HTTP_MAX_BODY`, 50 MiB):
  /// a declared `Content-Length` above it is refused with `413` before
  /// the body is read, and a body that grows past it while read is cut
  /// off. `BodyLimitsMiddleware` lowers it per content type and never
  /// exceeds it; a route's `RouteEntry.bodyLimit` replaces it and may be
  /// larger. Without them an application still never buffers an unbounded
  /// body in memory. `null` (`HTTP_MAX_BODY=0`) sets no limit.
  final int? maxBodyBytes;

  /// The most bytes the request line and headers of a request may hold
  /// together (`HTTP_MAX_HEADER_BYTES`, [defaultMaxHeaderBytes]): the
  /// method, the target and, for each header, its name and value as
  /// received. Above it the request is refused with `431 Request Header
  /// Fields Too Large` and its connection closed, before routing,
  /// middleware or a request scope run, and for a WebSocket handshake
  /// before the upgrade. `null` (`HTTP_MAX_HEADER_BYTES=0`) sets no limit,
  /// for a proxy in front that limits headers already.
  ///
  /// This bounds what the application parses (cookies, tokens, every
  /// middleware reading a header), not what `dart:io` reads: it reads up
  /// to 1 MiB of request line and headers before the engine sees the
  /// request, and closes the connection without an answer beyond that.
  final int? maxHeaderBytes;

  /// The most bytes one header may hold, name and value
  /// (`HTTP_MAX_HEADER_LINE_BYTES`, [defaultMaxHeaderLineBytes]); refused
  /// like [maxHeaderBytes]. A header sent several times counts each time
  /// on its own. `null` (`0`) sets no limit.
  final int? maxHeaderLineBytes;

  /// The most headers a request may have (`HTTP_MAX_HEADERS`,
  /// [defaultMaxHeaders]), a header sent several times counting each
  /// time; refused like [maxHeaderBytes]. Of a request with more `dart:io` is
  /// given no more than that many to read. `null` (`0`) sets no limit.
  final int? maxHeaders;

  /// Whether every request is logged at `info` when it ends (method, path,
  /// status, time; `HTTP_ACCESS_LOG`, on by default). Turn it off when a
  /// proxy in front already writes an access log: the line costs CPU per
  /// request, and `LOG_LEVEL=notice` would hide application `info` logs
  /// too.
  final bool accessLog;

  /// The HTTP engine (`DARAVEL_ENGINE`): [ioEngine] (`dart:io`, the
  /// default), or the name an application registered a [ServerTransport]
  /// under with `ApplicationBuilder.withHttpEngine`, such as
  /// `native`, which `withNativeEngine()` of `package:daravel_native`
  /// registers (experimental). `null` reads `DARAVEL_ENGINE` from the process
  /// environment, so a server started with these options directly (the
  /// testing toolkit's socket transport) follows it too. A name no
  /// transport was registered under is a [ConfigException] at the start; a
  /// transport that cannot serve in this process logs a warning once, and
  /// `dart:io` serves.
  final String? engine;
}

/// Why a production server with one HTTP isolate on a machine with several
/// cores may be undersized, or `null` when it is not the case: one isolate
/// runs one CPU-bound request at a time, so heavy endpoints stop scaling
/// with concurrency. `serve` logs it and `dartisan doctor` reports it.
String? isolateSizingAdvice({
  required bool production,
  required int isolates,
  int? processors,
}) {
  final cores = processors ?? usableProcessors;
  if (!production || isolates != 1 || cores <= 1) {
    return null;
  }
  return 'APP_ISOLATES=1 on $cores cores: one isolate serves one CPU-bound '
      'request at a time. Set APP_ISOLATES to about the number of cores, '
      'as long as the isolates of the process that can be busy at once '
      '(the HTTP isolates, the hashing isolates and Concurrency workers of '
      'each, the embedded workers) stay within the $defaultIsolateRunBudget '
      'the Dart VM runs at a time with its default flags; past that, use '
      'APP_PROCESSES or raise DART_VM_OPTIONS=--new_gen_semi_max_size '
      '(Deployment guide, "Concurrency"). First move state kept in '
      'statics to a shared store, since each isolate has its own memory: '
      "RateLimiter for limits, Cache.store('process') for short-lived "
      'values on one machine, the database or Redis cache for what must '
      'survive a restart (revoked tokens). Keep 1 when instances are '
      'scaled out instead.';
}

/// How many isolates of one process the Dart VM runs at the same time with
/// its default flags, the main isolate among them (measured on Dart 3.14,
/// 64-bit Linux; see [isolateRunBudget]).
const int defaultIsolateRunBudget = 16;

/// How many isolates of this process the Dart VM runs at the same time,
/// the main isolate among them: the isolates that `Isolate.spawn` starts
/// (the HTTP isolates, the hashing isolates, `Concurrency` workers, the
/// embedded workers) are one group, and the VM lets a fixed number of
/// them run at once. One more that has work to do waits for one of the
/// others, also when cores are idle.
///
/// The number is half of `--new_gen_semi_max_size` (megabytes, rounded
/// down, at least 1), and [defaultIsolateRunBudget] without the flag.
/// [vmArguments] are the flags the VM was started with, by default those
/// of this process ([Platform.executableArguments], which in a compiled
/// executable holds the flags of `DART_VM_OPTIONS`); the last
/// `--new_gen_semi_max_size` among them whose value the VM takes counts.
///
/// The value is read as the VM was measured to read it (values up to 256):
/// a whole number, with white space or a sign before it or not, or `0x`
/// and hexadecimal digits; no value at all is 0; with a negative one the
/// VM uses 16 megabytes. A value of another form (`64m`, `64.0`, a space
/// after the number) the VM ignores, and the flag before it stays.
int isolateRunBudget([List<String>? vmArguments]) {
  final megabytes = _newGenSemiMaxSize(vmArguments);
  return megabytes == null ? defaultIsolateRunBudget : max(1, megabytes ~/ 2);
}

/// The flags the VM of a compiled server takes from a `DART_VM_OPTIONS`
/// value, for [isolateRunBudget] and [isolateBudgetAdvice] when the server
/// is another process than this one. The value is cut at its commas and
/// nothing is trimmed. A piece that begins with `--` and a name is a flag;
/// an option of the runtime itself (`-D<name>=<value>`, `-v`, `-r`) is
/// passed over; at any other piece the list ends: after an empty piece,
/// or one that begins with a space, nothing is read as a flag. (`-h` is
/// left out here: with it a compiled program prints the usage of the
/// runtime and does not start.)
List<String> vmOptions(String? dartVmOptions) {
  final flags = <String>[];
  for (final piece in (dartVmOptions ?? '').split(',')) {
    if (piece.length > 2 && piece.startsWith('--')) {
      flags.add(piece);
    } else if (!(piece.startsWith('-D') || piece == '-v' || piece == '-r')) {
      break;
    }
  }
  return flags;
}

/// The megabytes the VM takes from the `--new_gen_semi_max_size` flags in
/// [vmArguments] (those of this process when null), or null when it takes
/// none of them.
int? _newGenSemiMaxSize(List<String>? vmArguments) {
  int? megabytes;
  for (final argument in vmArguments ?? Platform.executableArguments) {
    final value = _newGenSemiMaxSizeFlag.firstMatch(argument)?[1];
    if (value == null) {
      continue;
    }
    final BigInt number;
    if (value.isEmpty) {
      number = BigInt.zero;
    } else if (_hexadecimal.firstMatch(value)?[1] case final digits?) {
      number = BigInt.parse(digits, radix: 16);
    } else if (_decimal.hasMatch(value)) {
      number = BigInt.parse(value.trimLeft());
    } else {
      // The VM ignores the flag.
      continue;
    }
    megabytes = number.isNegative
        ? _megabytesForNegative
        : (number > _mostMegabytes ? _mostMegabytes : number).toInt();
  }
  return megabytes;
}

final RegExp _newGenSemiMaxSizeFlag = RegExp(
  r'^--new[_-]gen[_-]semi[_-]max[_-]size=(.*)$',
  dotAll: true,
);
final RegExp _decimal = RegExp(r'^[ \t\n\v\f\r]*[+-]?[0-9]+$');
final RegExp _hexadecimal = RegExp(r'^0x([0-9a-fA-F]+)$');

/// What the VM uses for a negative `--new_gen_semi_max_size` ("using 16
/// instead").
const int _megabytesForNegative = 16;

/// Larger values are held to this one, so that the number stays an int.
final BigInt _mostMegabytes = BigInt.from(1 << 40);

/// Why isolates of this process may wait for each other, or `null` when
/// they cannot: more of them can be busy at once than the Dart VM runs at
/// a time ([isolateRunBudget] of [vmArguments]). `serve` logs it in
/// production and `dartisan doctor` reports it.
///
/// Counted are the [isolates] that serve HTTP (`APP_ISOLATES`; with more
/// than one, the main isolate next to them), for each of them the [hashing]
/// isolates of its `HashManager` (`HASH_CONCURRENCY`; its default,
/// `HashConfig.defaultConcurrency`, keeps this count within the budget
/// unless one for each HTTP isolate is already more) and the
/// [concurrency] workers of its `Concurrency` pool
/// (`Concurrency.maxWorkers`), and the [embedded] isolates (queue worker,
/// scheduler, embedded workers). Every HTTP isolate has pools of its own,
/// so both are counted once per HTTP isolate. Not counted: the pools an
/// embedded isolate uses itself, the isolates an embedded worker starts
/// (the workers of an embedded Horizon master), and isolates a package or
/// the application starts by itself.
String? isolateBudgetAdvice({
  required int isolates,
  required int hashing,
  required int concurrency,
  int embedded = 0,
  List<String>? vmArguments,
}) {
  final serving = isolates < 1 ? 1 : isolates;
  final busy =
      (serving > 1 ? 1 : 0) + serving * (1 + hashing + concurrency) + embedded;
  final budget = isolateRunBudget(vmArguments);
  if (busy <= budget) {
    return null;
  }
  final pools =
      'up to $hashing hashing ${hashing == 1 ? 'isolate' : 'isolates'} '
      '(HASH_CONCURRENCY) and $concurrency Concurrency '
      '${concurrency == 1 ? 'worker' : 'workers'}';
  final parts = [
    if (serving == 1)
      'the HTTP isolate with $pools'
    else ...[
      '$serving HTTP isolates (APP_ISOLATES), each with $pools',
      'the main isolate',
    ],
    if (embedded > 0)
      '$embedded embedded ${embedded == 1 ? 'isolate' : 'isolates'}',
  ];
  final flags = _newGenSemiMaxSize(vmArguments) == null
      ? 'with its default flags'
      : 'with this --new_gen_semi_max_size';
  // At 1, which the default comes down to with many HTTP isolates, there
  // is no lower HASH_CONCURRENCY to advise.
  final lower = hashing > 1
      ? 'Lower HASH_CONCURRENCY (every HTTP isolate has a pool of its own) '
            'or APP_ISOLATES'
      : 'Lower APP_ISOLATES';
  return 'Up to $busy isolates of one server process can be busy at once '
      '(${parts.join('; ')}), and the Dart VM runs $budget at a time '
      '$flags: past that, an isolate with work to do waits for another '
      'one, also when cores are idle. $lower, spread the isolates '
      'over processes (APP_PROCESSES), or raise what the VM runs at a '
      'time: DART_VM_OPTIONS=--new_gen_semi_max_size=<megabytes> in the '
      'environment of a compiled server makes it half that number '
      '(Deployment guide, "Concurrency").';
}

/// Binds the `dart:io` server, wraps every request in a request scope and
/// performs graceful shutdown on `SIGINT` (and `SIGTERM` outside Windows).
final class ServerEngine {
  /// A server for [app] with [options], dispatching through [kernel].
  ServerEngine(
    this.app,
    this.options, {
    required this.kernel,
    required this.logger,
    this.prepare,
    this.onShed,
    this.onWriteFailure,
    this.onUncaughtError,
    this.onHandlerLimit,
    this.onWaiting,
    @visibleForTesting this.webSocketCloseGrace,
  }) {
    options.concurrency?.checkBounds('options.concurrency');
  }

  /// The application served.
  final Application app;

  /// How long a WebSocket's connection is kept, once the server closes it
  /// or the client breaks the protocol, before it is destroyed
  /// ([WebSocketGuardLimits.closeGrace]); null keeps the guard's default.
  /// For tests that must see the guard's reading bound before the
  /// connection goes.
  @visibleForTesting
  final Duration? webSocketCloseGrace;

  /// How it is served.
  final ServeOptions options;

  /// The HTTP kernel.
  final HttpKernel kernel;

  /// Logs the server's life.
  final Logger logger;

  /// Runs inside each request's scope before the kernel (as
  /// `Application.handle`'s `prepare`); the testing toolkit uses it to
  /// authenticate socket requests (`actingAs`).
  final FutureOr<void> Function(Request request)? prepare;

  /// The kernel's response to [request], after [prepare]: at once when
  /// nothing on its way waited.
  FutureOr<Response> _respond(Request request) {
    final prepared = prepare?.call(request);
    return prepared is Future<void>
        ? prepared.then((_) => kernel.respond(request))
        : kernel.respond(request);
  }

  /// Called for every request refused by load shedding (the application
  /// counts them in `http_requests_shed_total`).
  final void Function()? onShed;

  /// Called with the handler limit this worker applies, once it listens
  /// and whenever [HandlerConcurrency.auto] changes it (the application
  /// shows it as `http_handler_limit`). Never called without a limit.
  final void Function(int limit)? onHandlerLimit;

  /// Called with 1 for every request that starts to wait for a handler
  /// turn and with -1 when it gets one, and once with 0 when a worker
  /// with a limit listens (the application shows the sum as
  /// `http_requests_waiting`). Never called without a limit.
  final void Function(int change)? onWaiting;

  /// Called for every response that could not be written whole (the
  /// application counts them in `http_response_write_failures_total`).
  final void Function()? onWriteFailure;

  /// Called for every error the server's zone was handed (the application
  /// counts them in `http_server_uncaught_errors_total`).
  final void Function()? onUncaughtError;

  HttpServer? _server;

  /// The listening address as `host:port`, for a request without `Host`
  /// (HTTP/1.0): what [Request.fromHttpRequest] puts in its URI then.
  String _listenerAuthority = 'localhost';

  /// Once per isolate, however many servers it runs: a client cannot fill
  /// the log with it. The message carries no header value.
  static bool _forwardingWarned = false;

  /// Says once that a request carried `X-Forwarded-Proto` or
  /// `X-Forwarded-Host` that no trusted proxy applied: behind a proxy the
  /// application then sees the scheme and host the proxy connected with,
  /// not the client's, until `TrustProxiesMiddleware` trusts that proxy.
  void _warnUntrustedForwarding(Request request) {
    if (_forwardingWarned || request.isFromTrustedProxy) {
      return;
    }
    final headers = request.headers;
    if (headers.first('x-forwarded-proto') == null &&
        headers.first('x-forwarded-host') == null) {
      return;
    }
    _forwardingWarned = true;
    logger.warning(
      'A request from ${request.remoteAddress} carried X-Forwarded-Proto or '
      'X-Forwarded-Host, and no trusted proxy applied them: its scheme and '
      'host come from the request line, the Host header and the listener. '
      'Behind a proxy, trust it with TRUSTED_PROXIES (or '
      'middleware.trustProxies(at: [...])). '
      'Said once per server.',
    );
  }

  GracefulServerSocket? _socket;

  /// Those of `dart:io`.
  final OpenConnections _connections = OpenConnections();

  /// How many connections `dart:io` has open here, WebSockets included.
  @visibleForTesting
  int get openConnections => _connections.length;

  /// What became of the connections that were open when this server was
  /// stopped, or came after that; `null` until it has stopped. Without a
  /// supervisor the server logs it.
  StopCensus? get stopCensus => _census;
  StopCensus? _census;

  /// The request [httpRequest] of [connection], if that is known, ended as
  /// [end]: for [stopCensus].
  void _ended(
    HttpRequest httpRequest,
    ConnectionEnd end, {
    RequestFramingSocket? connection,
  }) {
    if (_stopping) {
      (connection ?? RequestFramingSocket.of(httpRequest))?.endedAs(
        end,
        // One of them said so.
        isLast:
            !httpRequest.response.persistentConnection ||
            !httpRequest.persistentConnection,
      );
    }
  }

  /// What a [ServerTransport] listens with, when one serves (#762).
  ServerTransportListener? _listener;

  /// What it was given to answer while this server stops.
  final TransportEnds _given = TransportEnds();
  String? _transportName;

  /// Whether the [ServerTransport] failed to close: it may still hold
  /// connections of this isolate, which the supervisor then counts as lost
  /// to it.
  @internal
  bool get transportHeld => _transportHeld;
  bool _transportHeld = false;

  /// Whether the [ServerTransport] that serves ends with this isolate
  /// ([ServerTransportInfo.closesWithIsolate]); false on `dart:io`.
  @internal
  bool get transportClosesWithIsolate => _transportClosesWithIsolate;
  bool _transportClosesWithIsolate = false;

  /// The engine warnings logged in this isolate ([ServeOptions.engine]),
  /// each once however many servers it runs.
  static final Set<String> _engineWarnings = <String>{};

  /// Whether a server of this isolate logs [ServerTransportInfo.note] and has
  /// old uploads deleted ([sweepUploads]): of the workers of a process, the
  /// first alone does, and not its replacement.
  @internal
  static bool tellsChoice = true;

  /// How long after its start a server has old uploads deleted. Not at once:
  /// nobody waits for it, and what a server does before its first answers is
  /// time in which it does not answer.
  @internal
  static Duration sweepsAfter = const Duration(seconds: 10);
  Timer? _sweepTimer;
  final Completer<void> _done = Completer<void>();
  final List<StreamSubscription<ProcessSignal>> _signals =
      <StreamSubscription<ProcessSignal>>[];
  bool _stopping = false;
  int _inFlight = 0;

  /// How many have been, and are not any more.
  int _served = 0;

  /// The requests that wait for the event loop.
  ///
  /// Those of a [ServerTransport] that are more than a handful of a batch, or
  /// more than [ServeOptions.maxInFlight] lets in: a handler that waits for
  /// nothing ends within its turn of the event loop, but not before the others
  /// of its batch have come. Who still finds as many in flight in the next turn
  /// is refused. Of `dart:io`, those that came while the loop was behind
  /// ([_isBehindLoop]).
  ///
  /// They are no more than the connections there are, but for those whose client
  /// has left meanwhile ([_hasLeft]), and none of them waits for longer than
  /// [_patience] has it.
  late final LoopLine<_Held> _line = LoopLine(
    begin: _begin,
    isLost: (held, atUs) => atUs - held.since > (_patience?.mostUs ?? atUs),
    isFull: () => _isFull,
    zone: () => _zone,
  );

  int _inLine() => _line.length;

  /// Those that are refused and have not been told, for want of time.
  late final RefusalLine _refused = RefusalLine(
    present: () => _inFlight + _line.length,
    served: () => _served,
    zone: () => _zone,
  );

  /// Who has waited for too long when their turn comes, by
  /// [ServeOptions.maxQueueDelay]; `null` without it.
  late final LoopPatience? _patience = switch (options.maxQueueDelay) {
    final delay? => LoopPatience(delay.inMicroseconds),
    null => null,
  };

  /// What the drain of [stop] waits on while requests are in flight:
  /// completed when the last of them is released, or by a forced stop.
  Completer<void>? _idle;

  /// Whether a stop with `force` was asked.
  bool get _forced => _force.isCompleted;
  final Completer<void> _force = Completer<void>();

  /// Runs from the moment a stop begins, for [ServeOptions.shutdownTimeout].
  final ServeWatch _sinceStop = ServeWatch();

  /// In a stop, from its grace on: when those that have been read, and have yet
  /// to begin, are refused, on the clock [_sinceStop] ([_refuseAfter]). At once
  /// with a [ServerTransport] that accepts nobody else, when one of them had to
  /// be, for what it has waited ([_countShed]). `dart:io` has
  /// [GracefulServerSocket.isLate] for that, and this for those of a stop in
  /// which nobody waited when the last call ended: they have come on connections
  /// that were there.
  Duration? _lateAt;

  /// Whether a stop has more to answer than it has time for: they are refused
  /// ([GracefulServerSocket.isLate], [_lateAt]).
  bool get _isLate {
    final lateAt = _lateAt;
    return (_socket?.isLate ?? false) ||
        lateAt != null && _sinceStop.elapsed >= lateAt;
  }

  /// The [grace] of a stop begins, and it refuses who is left once half of the
  /// time has gone by that there is after it. Worked out before: when the grace
  /// has gone by, an event loop that is late may come back long after that, and
  /// has then the less time to refuse them.
  void _refuseAfter(Duration grace) {
    final ends = _sinceStop.elapsed + grace;
    _lateAt = ends + (options.shutdownTimeout - ends) ~/ 2;
  }

  /// Whether the time of the stop is over. Asked wherever a request is let in,
  /// for the timer that ends the stop waits behind all that has arrived.
  ///
  /// Not to be mixed up with [GracefulServerSocket.isLate], which refuses who
  /// waited: this ends everything, whoever connected when.
  bool get _isTimeOver =>
      _isOverdue || _stopping && _sinceStop.elapsed >= options.shutdownTimeout;

  /// Whether the time was over and the connections were closed for it.
  bool _isOverdue = false;

  /// Whether nothing is started any more: the connections are closed, or
  /// about to be.
  bool get _isOver => _forced || _isCutOff || _isTimeOver;

  /// Whether the server has let go of its connections, whatever the stop came
  /// to that by: also by a close that failed.
  bool _isCutOff = false;

  /// What the drain waits on during its grace: completed when the grace is
  /// over, or by a forced stop.
  Completer<void>? _grace;

  /// Whether a stop accepts nobody else and waits for those that are there
  /// ([ServeOptions.drainDelay], which comes before, is no part of the grace).
  @visibleForTesting
  bool get isInGrace => _grace != null && _lateAt != null;

  /// The zones of the requests in flight: a stop asked from one of them,
  /// or from a scope opened within it, comes from a request this server is
  /// handling.
  final Set<Zone> _requestZones = Set<Zone>.identity();

  /// Completed when a stop has closed the listener: what a request that
  /// asked for the stop waits for.
  final Completer<void> _closed = Completer<void>();
  int _shed = 0;
  int _lastShedLogMs = -1;
  int _writeFailures = 0;
  int _uncaughtErrors = 0;
  int _uncaughtUnlogged = 0;

  /// The time since the last line of the server's zone, by a clock that
  /// only goes forward; it does not run before the first line.
  final Stopwatch _uncaughtLogClock = Stopwatch();

  /// The zone the server listens in, where `dart:io` completes the end of
  /// each response; requests run in error zones of their own.
  Zone _zone = Zone.root;
  int _headerRefusals = 0;
  int _lastHeaderLogMs = -1;
  late final Set<String> _neverShed = _healthPaths();
  late final ConcurrencyController? _controller = switch (options.concurrency) {
    HandlerConcurrency(isAuto: true, min: final low?, max: final high?) =>
      ConcurrencyController(min: low, max: high),
    _ => null,
  };
  late final HandlerGate? _gate = switch ((
    _controller,
    options.concurrency == null
        ? options.maxConcurrency
        : options.concurrency!.limit,
  )) {
    (final controller?, _) => HandlerGate(
      controller.limit,
      most: controller.max,
      onWaiting: onWaiting,
      door: _door,
      stillToCome: _inLine,
    ),
    (_, final int limit) when limit > 0 => HandlerGate(
      limit,
      onWaiting: onWaiting,
      door: _door,
      stillToCome: _inLine,
    ),
    _ => null,
  };
  final _Pools _pools = _Pools();

  /// Whom the line for a handler has no room for; `null` without
  /// [ServeOptions.maxQueueDelay].
  late final LineDoor? _door = switch (options.maxQueueDelay) {
    final delay? => LineDoor(delay.inMicroseconds),
    _ => null,
  };

  /// Whether the handlers are watched as they wait for a database
  /// connection: for the limit of [HandlerConcurrency.auto], and to see a
  /// pool that stands still.
  late final bool _watchesPools =
      _controller != null || options.maxQueueDelay != null;
  int _loggedLimit = 0;
  int _loggedLimitMs = 0;
  Timer? _lagTimer;
  int _lagExpectedUs = 0;
  int _lagUs = 0;

  /// When there last was something to do: a request took its slot or gave
  /// it back, or a streamed body was begun, written to or ended. [_lagCalm]
  /// and [lagIdleStop] count from then.
  int _lagBusyUs = 0;

  /// Whether there was since the last tick, but for a request that came: the
  /// tick moves [_lagBusyUs] on.
  bool _lagStirred = false;

  /// The requests in flight whose handler has answered with a streamed body
  /// that is being written: they are no work while nothing is written.
  int _streaming = 0;
  int _poolWindowStartUs = 0;
  int _poolWindowMinUs = -1;
  int _poolWindowWaits = 0;
  int _poolPreviousUs = 0;
  int _poolStandingUs = 0;

  /// The interval over which [recordPoolWait] reads the waits for a pooled
  /// connection: CoDel's 100 ms.
  static const Duration poolWaitInterval = Duration(milliseconds: 100);

  /// How often the lag timer runs; the measured lag is at least this
  /// coarse, so the smallest useful [ServeOptions.maxQueueDelay] is a few
  /// ticks. The timer runs only while requests are being handled and for a
  /// few ticks after the last one, so an idle isolate does not wake up for
  /// it. An upgraded WebSocket holds no slot and does not keep it running,
  /// nor does a streamed response (server-sent events) that writes nothing:
  /// each write is work.
  static const Duration lagTick = Duration(milliseconds: 5);

  /// How long the engine must have been idle (nothing in flight but streams
  /// that write nothing) before the lag timer stops itself, whatever was
  /// measured, unless the lag is over [ServeOptions.maxQueueDelay]. It stops
  /// a few ticks after the last work when nothing it has measured is near a
  /// limit: the next request then starts from zero and is judged no
  /// differently.
  static const Duration lagIdleStop = Duration(seconds: 1);

  /// How long the engine must have been idle before the lag timer stops when
  /// all [_isCalm]. Not at once: a burst of synchronous requests is handled
  /// one after another and the in-flight count can touch zero between two of
  /// them, which must not reset the measured lag; and requests that follow
  /// one another share a timer.
  static const Duration _lagCalm = Duration(milliseconds: 20);

  /// Whether the lag timer is running: only with
  /// [ServeOptions.maxQueueDelay] or [HandlerConcurrency.auto], from the
  /// first accepted request until a few ticks after the last work, or
  /// [lagIdleStop] after it when the engine was near a limit.
  bool get lagTimerActive => _lagTimer != null;

  /// Requests this engine is handling right now (open WebSockets are not
  /// counted once upgraded; see [openWebSockets]).
  int get inFlight => _inFlight;

  /// Requests waiting for a handler ([ServeOptions.maxConcurrency]). They
  /// are counted in [inFlight] too.
  int get waitingRequests => _gate?.waiting ?? 0;

  /// The most handlers this worker runs at once right now: the number of
  /// [ServeOptions.maxConcurrency], or what [HandlerConcurrency.auto] has
  /// set it to: its upper bound until a busy database pool has a queue.
  /// `null` without a limit.
  int? get handlerLimit => _gate?.limit;

  /// How often [HandlerConcurrency.auto] has lowered [handlerLimit]
  /// because handlers waited for a database connection.
  int get handlerLimitDecreases => _controller?.decreases ?? 0;

  /// The handlers that wait for a pooled database connection right now, as
  /// [HandlerConcurrency.auto] and [ServeOptions.maxQueueDelay] count them.
  /// Zero without either.
  @internal
  int get handlersWaitingForConnection => _pools.waiting;

  /// The handlers that have given up their turn: [HandlerConcurrency.auto]
  /// takes it from one that runs query after query.
  @internal
  int get handlersWithoutTurn => _gate?.aside ?? 0;

  /// The same for each database pool.
  @internal
  Map<Object, int> get handlersWaitingByPool => _pools.waitingByPool;

  /// Requests refused with 503 because [ServeOptions.maxInFlight] or
  /// [ServeOptions.maxQueueDelay] was reached.
  int get shedRequests => _shed;

  /// Those of them that have yet to be told.
  @internal
  RefusalLine get refusals => _refused;

  /// Responses that could not be written whole: a body that did not match
  /// its declared length, a source that failed, a response that could not
  /// be ended, on `dart:io` a client given up for taking nothing of it
  /// ([ServeOptions.sendTimeout]). Each is logged (`Failed to write response`),
  /// its request is terminated as any other and its connection is closed.
  int get writeFailures => _writeFailures;

  /// Errors nothing in the server's zone caught (see [start]). Each is
  /// counted. They are logged at `error` (`Uncaught error in the server's
  /// zone`, with the stack trace and the text a failed write is logged
  /// with), one line a second at most, which says how many more came
  /// since the last line.
  int get uncaughtErrors => _uncaughtErrors;

  /// The zone the server runs in, for a test that hands it an error.
  @visibleForTesting
  Zone get zone => _zone;

  /// The event loop's current lag: how late the last lag tick ran, smoothed
  /// over the last few ticks, or how overdue the next tick already is when
  /// that is more. Zero without [ServeOptions.maxQueueDelay], and the lag is
  /// zero while the lag timer is stopped (it runs only while requests are
  /// being handled and a little longer; see [lagTick]).
  ///
  /// It is also the standing wait for a pooled database connection when
  /// that is more and the lag timer runs (see [recordPoolWait]), and how
  /// long the first request in line for a handler has waited
  /// ([ServeOptions.maxConcurrency]) when that is more still, whether the
  /// lag timer runs or not. Under a limit [HandlerConcurrency.auto] has
  /// set below its upper bound, the line counts as the wait for a
  /// connection it takes the place of: how long a query would wait if
  /// everybody in line had been let in.
  ///
  /// While more requests arrive than the worker answers, it is how long the
  /// next request would wait for a handler, when that is the most; or how long
  /// the first of those has waited that were read and have yet to begin.
  Duration get queueDelay {
    final nowUs = ServeClock.read();
    final delayUs = _queueDelayUs(nowUs);
    return Duration(
      microseconds: options.maxQueueDelay != null && _line.isNotEmpty
          ? max(delayUs, nowUs - _line.first.since)
          : delayUs,
    );
  }

  int _queueDelayUs(int nowUs) {
    if (options.maxQueueDelay == null) {
      // Measured for [HandlerConcurrency.auto] alone: nothing is refused.
      return 0;
    }
    return max(_loopOrPoolUs(nowUs), _lineWaitUs(nowUs));
  }

  /// How far the event loop is behind, or the standing wait for a pooled
  /// connection when that is more.
  int _loopOrPoolUs(int nowUs) {
    final lag = _currentLagUs(nowUs);
    return _poolStandingUs > lag && _lagTimer != null ? _poolStandingUs : lag;
  }

  /// How long the next request would wait for a handler, as far as it counts
  /// ([HandlerGate.nextWaitUs]). Zero without [ServeOptions.maxQueueDelay], as
  /// the rest of [queueDelay].
  int _lineWaitUs(int nowUs) {
    final gate = _gate;
    return gate == null || options.maxQueueDelay == null
        ? 0
        : gate.nextWaitUs(heldUs: _heldUs(gate), nowUs: nowUs);
  }

  /// What a wait in [gate]'s line counts as when it is not the first
  /// request's: see [HandlerGate.isOurs].
  int? _heldUs(HandlerGate gate) =>
      gate.isOurs ? _controller!.poolWaitUs : null;

  /// Whether a request was refused since the last tick but one, or would be
  /// now: what a storm is to the rest of the engine.
  bool _isRefusing = false;
  int _shedBefore = 0;

  /// Requests queued behind synchronous work reach [_handle] before the late
  /// tick has run and updated the average, so a tick overdue right now
  /// counts as lag already.
  int _currentLagUs(int nowUs) {
    if (_lagTimer == null) {
      // Stopped, by idleness or by stop(): nothing is measured, and the
      // next start measures from zero.
      return 0;
    }
    final overdue = nowUs - _lagExpectedUs;
    return overdue > _lagUs ? overdue : _lagUs;
  }

  void _startLagTimer(int start) {
    if ((options.maxQueueDelay == null && _controller == null) ||
        _lagTimer != null ||
        _done.isCompleted) {
      return;
    }
    _lagUs = 0;
    _lagExpectedUs = start + lagTick.inMicroseconds;
    _lagBusyUs = start;
    _lagStirred = false;
    _poolWindowStartUs = start;
    _poolWindowMinUs = -1;
    _poolWindowWaits = 0;
    _poolPreviousUs = 0;
    _poolStandingUs = 0;
    final limitUs = options.maxQueueDelay?.inMicroseconds;
    final controller = _controller;
    RequestFramingSocket.tick();
    _lagTimer = Timer.periodic(lagTick, (timer) {
      RequestFramingSocket.tick();
      final now = ServeClock.read();
      if (_lagStirred) {
        _lagStirred = false;
        _lagBusyUs = now;
      }
      final late = (now - _lagExpectedUs).clamp(0, 1 << 40);
      // Up by a short moving average: a single late tick (a GC pause) does
      // not shed, a saturated loop does within a few ticks. Down at once: the
      // tick waited in the same queue as the requests, so what comes after
      // it is no later than it was. An average would refuse for a few turns
      // more, and turns are long when the loop has been behind.
      _lagUs = late < _lagUs ? late : (_lagUs * 3 + late) ~/ 4;
      _lagExpectedUs = now + lagTick.inMicroseconds;
      _rollPoolWindow(now);
      if (controller != null) {
        _control(controller, now);
      }
      _pools.tidy(now);
      if (limitUs != null) {
        for (final use in _pools.uses) {
          use.look(now, limitUs);
        }
        _gate?.sendAway();
        _isRefusing = _shed != _shedBefore || _queueDelayUs(now) > limitUs;
        _shedBefore = _shed;
        _socket?.isHurried = _isRefusing;
      }
      final idleUs = now - _lagBusyUs;
      if (_inFlight == _streaming &&
          (idleUs >= lagIdleStop.inMicroseconds
              ? limitUs == null || _lagUs <= limitUs
              : idleUs >= _lagCalm.inMicroseconds && _isCalm(late))) {
        // Not while the loop is behind: work that blocked it without a
        // request in flight still sheds the requests queued behind it.
        timer.cancel();
        _lagTimer = null;
        _socket?.isHurried = _isRefusing = false;
        // A quiet worker starts over: the next load may be another one.
        if (controller != null) {
          _applyLimit(controller.reset());
        }
        _pools.clear();
      }
    });
  }

  /// Whether nothing the lag timer has measured would make the next request
  /// fare otherwise than a start from zero does: the loop is on time ([late]
  /// is this tick's delay), no wait for a connection is over the limit, and
  /// [HandlerConcurrency.auto] holds nobody back.
  bool _isCalm(int late) {
    if (_controller case final controller?
        when controller.limit < controller.max) {
      return false;
    }
    final limitUs = options.maxQueueDelay?.inMicroseconds;
    return limitUs == null ||
        !_isRefusing &&
            max(late, _lagUs) <= limitUs ~/ 4 &&
            max(_poolPreviousUs, _poolWindowMinUs) <= limitUs;
  }

  /// There is something to do that is no request which came: the lag timer
  /// goes on, or starts for a stream that writes again.
  void _stir() {
    _lagStirred = true;
    if (_lagTimer == null && _streaming > 0) {
      // Not in the zone of the request that writes.
      _zone.run(() => _startLagTimer(ServeClock.read()));
    }
  }

  /// [response], each write of whose streamed body is work for the lag timer
  /// ([_stir]). It counts as [_streaming] until [_streamed].
  Response _streams(Response response, StreamBody body) {
    _streaming++;
    _lagStirred = true;
    return response.withBody(
      StreamBody(
        StreamTransformer<List<int>, List<int>>.fromHandlers(
          handleData: (bytes, sink) {
            _stir();
            sink.add(bytes);
          },
          // `dart:io` takes these two for a client that left, and keeps them
          // to itself: here it is what the answer is made of that broke.
          handleError: (error, stackTrace, sink) => sink.addError(
            error is SocketException || error is TlsException
                ? _SourceFailure(error)
                : error,
            stackTrace,
          ),
        ).bind(body.stream),
        contentLength: body.contentLength,
      ),
    );
  }

  /// A streamed body has ended: what follows is work again.
  void _streamed() {
    _stir();
    _streaming--;
  }

  /// Hands the worker's readings to [controller] and applies the limit it
  /// answers with. Raising it starts the first requests in line at once.
  void _control(ConcurrencyController controller, int nowUs) {
    final gate = _gate!;
    final before = gate.limit;
    final limit = controller.sample(
      nowUs: nowUs,
      running: gate.running,
      waiting: _pools.waiting,
      line: gate.waiting,
      pools: _pools.uses,
    );
    if (limit == before) {
      return;
    }
    _applyLimit(limit);
    // The first change, and after that at most one line a minute, when
    // the limit has doubled or halved since the last line.
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final logged = _loggedLimit;
    if (logged != 0 &&
        (nowMs - _loggedLimitMs < 60000 ||
            (limit < logged * 2 && limit * 2 > logged))) {
      return;
    }
    _loggedLimit = limit;
    _loggedLimitMs = nowMs;
    logger.info(
      'This worker now runs at most $limit handlers at once '
      '(HTTP_MAX_CONCURRENCY=${options.concurrency})',
    );
  }

  /// Sets the limit of [HandlerConcurrency.auto].
  void _applyLimit(int limit) {
    _gate!.limit = limit;
    _tellLimit(limit);
  }

  /// What [onHandlerLimit] throws keeps nothing here from going on: neither a
  /// start, whose port is bound, nor a stop, which has to close it.
  void _tellLimit(int limit) {
    try {
      onHandlerLimit?.call(limit);
    } on Object catch (error, stackTrace) {
      _uncaught(error, stackTrace);
    }
  }

  /// `HTTP_MAX_CONCURRENCY` as a log line names it.
  String _concurrencyLabel() => _controller == null
      ? '${_gate?.limit}'
      : '${options.concurrency}, now ${_gate?.limit}';

  /// Reports that a query waited [waited] for a pooled database
  /// connection. `Application.serve` calls it for every query and every
  /// transaction of the isolate whose driver measured the wait (a pooled
  /// driver; SQLite measures none), while [ServeOptions.maxQueueDelay] is
  /// set. Nothing else needs to.
  ///
  /// A worker whose handlers wait on a database holds every request in
  /// flight while it waits for one of the pool's connections, and its event
  /// loop does not fall behind: that queue is invisible to the lag timer.
  /// As CoDel does with packets, the waits are read over intervals of
  /// [poolWaitInterval]. The pool has a standing queue when even the
  /// shortest wait was over [ServeOptions.maxQueueDelay] in two intervals
  /// in a row, each with at least two waits. Requests are then refused, as
  /// they are while the loop is behind ([queueDelay] is the larger of the
  /// two). One query that got its connection sooner means there is no such
  /// queue. So does one slow checkout alone, such as a connection the pool
  /// had to open again: it waits for the connect, not behind other queries.
  /// Without effect without [ServeOptions.maxQueueDelay], and ignored while
  /// the lag timer is stopped (no request in flight), but for a wait over the
  /// limit while a stream is open, whose queries wait like any others.
  @internal
  void recordPoolWait(Duration waited) {
    if (_streaming > 0) {
      if (options.maxQueueDelay case final limit? when waited > limit) {
        _stir();
      }
    }
    if (_lagTimer == null) {
      return;
    }
    _rollPoolWindow(ServeClock.read());
    final us = waited.inMicroseconds;
    if (_poolWindowMinUs < 0 || us < _poolWindowMinUs) {
      _poolWindowMinUs = us;
    }
    _poolWindowWaits++;
  }

  /// Closes the interval of pool waits once [poolWaitInterval] has passed
  /// (the lag timer's ticks call it too). Its shortest wait counts when it
  /// had two waits or more, and zero otherwise; the standing wait is the
  /// smaller of the last two intervals' (CoDel's `first_above_time`).
  void _rollPoolWindow(int nowUs) {
    if (nowUs - _poolWindowStartUs < poolWaitInterval.inMicroseconds) {
      return;
    }
    final shortest = _poolWindowWaits >= 2 ? _poolWindowMinUs : 0;
    _poolStandingUs = min(shortest, _poolPreviousUs);
    _poolPreviousUs = shortest;
    _poolWindowMinUs = -1;
    _poolWindowWaits = 0;
    _poolWindowStartUs = nowUs;
  }

  /// Completes once the server has stopped.
  Future<void> get done => _done.future;

  /// The paths load shedding never refuses: the health probes and
  /// `/metrics` when it is served, so the refusals can still be scraped
  /// while they happen. The live doctor's endpoint is not one of them: see
  /// [_doctorAsked].
  Set<String> _healthPaths() {
    final health = app.healthPath;
    // MetricsConfig's projection: http does not import observability.
    final config = app.config;
    final metrics = config.get<bool>('metrics.enabled', false)
        ? config.get<String>('metrics.path', '/metrics')
        : null;
    return <String>{
      if (health != null) ...[health, '${health == '/' ? '' : health}/ready'],
      ?metrics,
    };
  }

  /// The live doctor's endpoint (LiveDoctorConfig's projection), or null
  /// when it is off.
  late final String? _doctorPath =
      app.config.get<bool>('doctor_live.enabled', false)
      ? app.config.get<String>('doctor_live.path', '/_daravel/doctor')
      : null;

  /// Whether [httpRequest] asks the live doctor's endpoint as the endpoint
  /// answers it: straight from this machine, for this machine, through no
  /// proxy (isDirectLocalRequest). Only such a request skips load shedding
  /// and the concurrency gate, as it is asked when the server is in
  /// trouble; any other request for the path is shed like the rest, so an
  /// overloaded server does not tell from elsewhere that the doctor is on.
  bool _doctorAsked(HttpRequest httpRequest) {
    final path = _doctorPath;
    if (path == null || httpRequest.uri.path != path) {
      return false;
    }
    final names = <String>[];
    httpRequest.headers.forEach((name, _) => names.add(name));
    // dart:io keeps one Host per request; anything else is no Host.
    final hosts = httpRequest.headers['host'];
    return isDirectLocalRequest(
      httpRequest.connectionInfo?.remoteAddress.address ?? '',
      hosts != null && hosts.length == 1 ? hosts.single : null,
      names,
    );
  }

  /// Whether [httpRequest] must be refused: a limit is reached, and it is not
  /// [exempt] as the health probes are (a liveness probe that fails under load
  /// would get the worker restarted, which is the opposite of help).
  ///
  /// Nor a WebSocket handshake while the server stops, which is upgraded and
  /// told to go away: its client then connects elsewhere ([_upgrade]). Up to
  /// [_mostLateHandshakes] of them, for each is one more in flight than there
  /// may be. Asked once for each request.
  bool _mustShed(
    HttpRequest httpRequest,
    int nowUs,
    int waitedUs, {
    required bool exempt,
  }) {
    if (_isOver) {
      _endOverdue();
      return true;
    }
    return !exempt &&
        _overloadedAt(nowUs, waitedUs) &&
        !(_isLateHandshake(httpRequest) && _takesLateHandshake());
  }

  /// Whether [httpRequest] is never refused and waits for nobody: the health
  /// probes, `/metrics`, a broadcast being published and the live doctor.
  bool _isExempt(HttpRequest httpRequest) {
    final path = httpRequest.uri.path;
    return _neverShed.contains(path) ||
        _isPublish(path) ||
        _doctorAsked(httpRequest);
  }

  /// How many WebSocket handshakes a server that stops lets in beyond its
  /// limits. The others get their `503`, as whoever connects a moment later
  /// finds no server.
  static const int _mostLateHandshakes = 256;
  int _lateHandshakes = 0;

  bool _takesLateHandshake() =>
      _lateHandshakes < _mostLateHandshakes && ++_lateHandshakes > 0;

  /// Whether [httpRequest] is a WebSocket handshake while the server stops: see
  /// [_mustShed].
  bool _isLateHandshake(HttpRequest httpRequest) {
    if (!_stopping) {
      return false;
    }
    try {
      return WebSocketTransformer.isUpgradeRequest(httpRequest);
    } on Object {
      return false; // Its headers do not read as one.
    }
  }

  /// Whether [ServeOptions.maxInFlight] or [ServeOptions.maxQueueDelay] is
  /// reached at [nowUs] for one that has waited for [waitedUs], or a stop has
  /// more to answer than it has time for, or is over.
  ///
  /// It is asked before anybody knows what was read: that may be half a
  /// request, or one that is never refused. What follows from a refusal is for
  /// [_countShed], and from the end of a stop for who asks first
  /// ([_endOverdue]): that closes the connection it is asked for.
  bool _overloadedAt(int nowUs, int waitedUs) =>
      _isOver || _isLate || _isFull || _isBehindAt(nowUs, waitedUs);

  /// Whether as many requests are in flight as [ServeOptions.maxInFlight]
  /// lets in.
  bool get _isFull {
    final limit = options.maxInFlight;
    return limit != null && _inFlight >= limit;
  }

  /// Whether one that has waited for [waitedUs] at [nowUs] has done so for too
  /// long ([LoopPatience]), or would wait for longer than
  /// [ServeOptions.maxQueueDelay] for a handler or for a pooled connection.
  bool _isBehindAt(int nowUs, int waitedUs) {
    final patience = _patience;
    if (patience == null) {
      return false;
    }
    final limitUs = patience.limitUs;
    return patience.refuses(waitedUs, nowUs) ||
        _poolStandingUs > limitUs && _lagTimer != null ||
        _lineWaitUs(nowUs) > limitUs;
  }

  /// Whether one that comes at [nowUs] is refused at once: the line is that of
  /// a storm ([LoopPatience.isStorm]), and those in it will take longer than
  /// [ServeOptions.maxQueueDelay].
  bool _isLineTooLong(int nowUs) {
    final patience = _patience;
    return patience != null &&
        _line.isNotEmpty &&
        patience.isStorm(nowUs - _line.first.since, nowUs) &&
        _line.takesLonger(nowUs, thanUs: patience.limitUs);
  }

  /// Closes all connections of a stop whose time is over, whose own timer is
  /// late: it waits behind thousands of requests that would all be read. A
  /// forced stop closes them itself, and so does the one of a
  /// [ServerTransport].
  void _endOverdue() {
    final server = _server;
    if (server != null && !_forced && !_isOverdue && !_isCutOff) {
      _isOverdue = true;
      logger.warning(_timeoutReached);
      unawaited(_cutOff(server));
    }
  }

  /// Closes every connection of [server]. The idle ones first, in the same
  /// turn: of the others it is known then that they are in use.
  Future<void> _cutOff(HttpServer server) {
    _connections.mayBeUnread = true;
    unawaited(server.close());
    _connections.isCuttingOff = true;
    try {
      _connections.cutEarly();
      return server.close(force: true);
    } finally {
      _connections.isCuttingOff = false;
    }
  }

  static const String _timeoutReached =
      'Shutdown timeout reached; closing remaining connections.';

  /// The turn of a handler that came through [gate], in whose zone it runs.
  _Turn _turn(HandlerGate? gate) => _Turn(
    _pools,
    gate,
    gives: _controller != null,
    refuses: options.maxQueueDelay != null,
  );

  /// A broadcast another server is publishing through this one
  /// (`POST <prefix>/apps/{id}/events` or `.../batch_events`): its sender
  /// throws on a 503, and a request of that server fails with it.
  bool _isPublish(String path) {
    for (final prefix in app.broadcastPublishPrefixes) {
      if (!path.startsWith('$prefix/apps/')) {
        continue;
      }
      final rest = path.substring(prefix.length + 6).split('/');
      if (rest.length == 2 &&
          rest[0].isNotEmpty &&
          (rest[1] == 'events' || rest[1] == 'batch_events')) {
        return true;
      }
    }
    return false;
  }

  /// The largest unread request body the server waits for, and throws
  /// away, before it answers, so the connection can stay open for the
  /// next request (Go's `net/http` reads up to the same 256 KiB). A larger
  /// or chunked body is not waited for: the response goes out at once and
  /// the connection is closed after it.
  static const int unreadBodyDrainLimit = 256 * 1024;

  /// How long the server waits for an unread body within
  /// [unreadBodyDrainLimit] before it answers anyway and closes the
  /// connection (never longer than [ServeOptions.requestTimeout]).
  static const Duration unreadBodyDrainTimeout = Duration(seconds: 1);

  /// How long a connection closed under a client still sending its body
  /// keeps reading (and throwing away) what arrives after the response,
  /// so the client reads the response before the connection goes. And how
  /// long a stop waits for a client that takes nothing of that response.
  static const Duration _linger = RequestFramingSocket.lingering;

  /// How much of such a response is written at a time, to see that the client
  /// goes on taking it. `dart:io` hands Windows no more at once either.
  static const int _part = 64 << 10;

  /// How often it is looked at whether its client takes it.
  static const Duration _look = Duration(milliseconds: 250);

  /// Takes the body of [httpRequest] off `dart:io` and throws it away, or
  /// returns `null` for a request without a body: one without
  /// `Transfer-Encoding` that declares a length of 0 or no length at all, as
  /// a `GET` is sent (RFC 9112 §6.3, item 7: its body has length zero;
  /// `dart:io` gives it a [HttpRequest.contentLength] of -1). Any
  /// `Transfer-Encoding` that `dart:io` lets through is a chunked body, even
  /// when [HttpHeaders.chunkedTransferEncoding] is false (`Chunked`,
  /// `gzip, chunked`) and even next to `Content-Length: 0`.
  ///
  /// Without a listener, `dart:io` reads the whole declared body before it
  /// writes the response headers, with no timeout: a client that sends its
  /// body slowly, or never, held the response and its in-flight slot for as
  /// long as it kept the socket open, and a `413` refusing a declared
  /// gigabyte was sent only after the gigabyte (#144). With one, the
  /// response goes out at once.
  static _DiscardedBody? _discardBody(HttpRequest httpRequest) {
    final headers = httpRequest.headers;
    if (httpRequest.contentLength <= 0 &&
        !headers.chunkedTransferEncoding &&
        headers[HttpHeaders.transferEncodingHeader] == null) {
      return null;
    }
    final body = _DiscardedBody();
    try {
      httpRequest.listen(
        null,
        onError: (Object _) => body._end(),
        onDone: body._end,
      );
    } on StateError {
      return null; // Already listened to.
    }
    return body;
  }

  /// Before answering a request whose body nothing read: waits for a small
  /// body to arrive, briefly, to keep the connection (see [_discardBody]).
  Future<_DiscardedBody?> _settleUnreadBody(HttpRequest httpRequest) async {
    final body = _discardBody(httpRequest);
    final declared = httpRequest.contentLength;
    if (body == null || declared < 0 || declared > unreadBodyDrainLimit) {
      return body;
    }
    final requestTimeout = options.requestTimeout;
    final wait =
        requestTimeout != null && requestTimeout < unreadBodyDrainTimeout
        ? requestTimeout
        : unreadBodyDrainTimeout;
    await body.arrival.timeout(wait, onTimeout: () {});
    return body;
  }

  /// Writes [response] to a client that may still be sending a body the
  /// server will not read, and closes the connection after it.
  ///
  /// Left to `dart:io`, the socket would be destroyed right after the
  /// response, and the body bytes still arriving would make the server's
  /// system answer with a reset, which can discard the response before the
  /// client reads it. As Go's `net/http` and nginx do, the connection is
  /// half-closed after the response instead and keeps reading what arrives
  /// for up to [_linger]. Only for a response held in memory; a streamed
  /// one goes out through [Response.writeTo], and its connection ends the
  /// same way as `dart:io` destroys it ([RequestFramingSocket.destroy]).
  ///
  /// The response itself may take as long as its client goes on reading, as
  /// any other may. One that takes nothing of it is let go after
  /// [ServeOptions.sendTimeout], or [ServeOptions.idleTimeout] without a limit
  /// there, and after [_linger] when the server stops or the response is
  /// short: refusals are, and what is refused is not to keep a server that has
  /// too much to do. This server sees each part leave, so it holds on every
  /// system.
  ///
  /// The detached socket belongs to the zone the server accepts in, and
  /// so do the futures of its end: all of this runs in that zone, and its
  /// outcome is handed to the caller's (see [Response.writeTo]).
  ///
  /// It returns once the response is written, or its client has left; [end] is
  /// what the connection ends as when it is. It throws when the client was let
  /// go before that, other than by a stop. One that is let go later, with the
  /// rest still in the system, is not told of: the request would have to wait
  /// for that, which the ones of other answers do not.
  Future<void> _writeClosing(
    HttpRequest httpRequest,
    Response response, {
    required ConnectionEnd end,
  }) => _zone
      .run(
        () => SharedResult<void>(() {
          final written = _writeDetached(httpRequest, response, end);
          _early(httpRequest, written);
          return written;
        }),
      )
      .value;

  Future<void> _writeDetached(
    HttpRequest httpRequest,
    Response response,
    ConnectionEnd answered,
  ) async {
    // Closed with the detached socket.
    // ignore: close_sinks
    final connection = RequestFramingSocket.of(httpRequest);
    // Closed by detachSocket below.
    // ignore: close_sinks
    final out = httpRequest.response;
    // The status, the headers and the length, by the rules of writeTo.
    final payload = response.writeHeadTo(
      out,
      head: httpRequest.method == 'HEAD',
    );
    out.persistentConnection = false;
    final closed = Completer<void>();
    Timer? timer;
    void end() {
      timer?.cancel();
      if (!closed.isCompleted) {
        closed.complete();
      }
    }

    var isWritten = false;
    var hasSentAll = false;
    final isShort = payload.length <= _part;
    // How long the client has taken nothing. Looked at again and again, for the
    // server may stop meanwhile.
    final still = Stopwatch();
    var reached = 0;
    // What the client was let go after, before it was written.
    String? givenUpAfter;
    void look() {
      // A stop waits for nobody once the system has all of the response.
      final now = isWritten && _stopping ? null : connection?.reached;
      if (now != null && now.bytes > reached) {
        reached = now.bytes;
        still.reset();
      }
      final hasIt = isWritten && (now?.isAll ?? true);
      final (most, after) = isShort || hasIt || _stopping
          ? (_linger, 'a second')
          : options.sendTimeout > Duration.zero
          ? (options.sendTimeout, _sendLimit)
          : options.idleTimeout > _linger
          ? (options.idleTimeout, 'as long as HTTP_IDLE_TIMEOUT allows')
          : (_linger, 'a second');
      final left = most - still.elapsed;
      if (left > Duration.zero) {
        timer = Timer(left < _look ? left : _look, look);
      } else {
        if (!isWritten && !_stopping) {
          givenUpAfter = after;
        }
        end();
      }
    }

    final Socket socket;
    final Future<void> written;
    try {
      if (connection?.isEnded ?? false) {
        // `dart:io` ends it when the client leaves in the middle of a body, and
        // fails on a null of its own when it is to let go of it after that.
        throw const SocketException('the client left before its answer');
      }
      socket = await out.detachSocket();
      connection?.owes();
      socket.listen(
        null,
        onError: (Object _) => end(),
        // The client sends no more, and may read on: the response goes first.
        onDone: () {
          hasSentAll = true;
          if (isWritten) {
            end();
          }
        },
        cancelOnError: true,
      );
      List<int> part(int from) =>
          payload.sublist(from, min(from + _part, payload.length));
      socket.add(isShort ? payload : part(0));
      // Sends the response and then FIN; reading continues.
      Future<void> send() async {
        for (
          var from = _part;
          from < payload.length && !closed.isCompleted;
          from += _part
        ) {
          await socket.flush();
          still.reset();
          socket.add(part(from));
        }
        await socket.close();
      }

      written = send().then<void>(
        (_) {
          connection?.endedAs(answered, isLast: true);
          isWritten = true;
          still.reset();
          if (hasSentAll) {
            end();
          }
        },
        onError: (Object _) {
          connection?.giveUp();
          end();
        },
      );
    } on Object {
      // dart:io has let go of it, also when it failed at the head: nobody else
      // closes it.
      connection
        ?..endedAs(.writeFailed, isLast: true)
        ..destroy();
      rethrow;
    }
    still.start();
    timer = Timer(_look, look);
    final gone = closed.future.whenComplete(() {
      connection?.giveUp();
      socket.destroy();
    });
    // The request is over when its answer is out, as with any other: a stop
    // that did not wait ended the process with a part of it unsent.
    await Future.any([written, gone]);
    if (connection?.isGivenUp ?? false) {
      // Its own check was first.
      givenUpAfter = _sendLimit;
    }
    if (givenUpAfter case final after?) {
      throw _notTaken(after);
    }
  }

  /// Answers `503` without routing, scope or body read. A body-less
  /// request (most `GET`s) keeps its keep-alive connection, which costs the
  /// server less than a reconnect; one with a body is answered without
  /// waiting for it, and its connection is closed after the answer, so a
  /// client streaming into an overloaded worker is not kept.
  ///
  /// It is counted now, and told once there is time for that ([_refused]).
  void _shedRequest(
    HttpRequest httpRequest,
    RequestFramingSocket? connection,
    int number, {
    int loopUs = 0,
    bool isAtDoor = false,
  }) {
    _countShed(
      httpRequest.method,
      httpRequest.uri.path,
      loopUs: loopUs,
      isAtDoor: isAtDoor,
    );
    _refused.add(() => _tellShed(httpRequest, connection, number));
  }

  void _tellShed(
    HttpRequest httpRequest,
    RequestFramingSocket? connection,
    int number,
  ) {
    if (_stopping) {
      httpRequest.response.persistentConnection = false;
    }
    final body = _discardBody(httpRequest);
    if (body != null) {
      unawaited(
        _writeClosing(httpRequest, _refusal(), end: .refused).catchError((
          Object _,
        ) {
          // Client gone.
        }),
      );
      return;
    }
    _owes(httpRequest, connection);
    final response = httpRequest.response
      ..statusCode = HttpStatus.serviceUnavailable
      ..headers.contentType = ContentType.json
      ..headers.set(HttpHeaders.retryAfterHeader, RetryAfterSpread.next())
      ..headers.set(HttpHeaders.cacheControlHeader, 'no-store')
      ..contentLength = _refusalBody.length;
    response.write(_refusalBody);
    _early(
      httpRequest,
      response.close().then<void>(
        (_) {
          connection?.answered(number);
          _ended(httpRequest, .refused, connection: connection);
        },
        onError: (Object _) {
          // Client gone.
          _ended(httpRequest, .writeFailed, connection: connection);
        },
      ),
      connection: connection,
    );
  }

  /// An answer to [httpRequest] of [connection], if that is known, is on its
  /// way that no request in flight waits for, or that `dart:io` has let go of:
  /// a stop waits until it is [written].
  void _early(
    HttpRequest httpRequest,
    Future<void> written, {
    RequestFramingSocket? connection,
  }) {
    if (connection ?? RequestFramingSocket.of(httpRequest) case final one?) {
      _connections.writes(one, written);
    }
  }

  /// An answer is on its way that no request in flight waits for: [_ended]
  /// tells when it is written.
  void _owes(HttpRequest httpRequest, [RequestFramingSocket? connection]) {
    if (_stopping) {
      (connection ?? RequestFramingSocket.of(httpRequest))?.owes();
    }
  }

  /// [_shedRequest] for a request `dart:io` has not read, given whole: the
  /// bytes of its answer when it is refused, `null` when `dart:io` is to
  /// read it. That is also for each one there is more to: a path that is
  /// never refused or that `dart:io` may read as another one, a method that
  /// is not plain letters, a `HEAD`, whose answer has no body.
  /// Asked only while the server is overloaded.
  Uint8List? _refuseUnread(Uint8List request) {
    const space = 0x20;
    const slash = 0x2f;
    var at = 0;
    while (request[at] >= 0x41 && request[at] <= 0x5a) {
      at++;
    }
    if (at == 0 || request[at] != space || request[at + 1] != slash) {
      return null; // Also `OPTIONS *` and a whole URL.
    }
    final method = String.fromCharCodes(request, 0, at);
    final start = ++at;
    for (; request[at] != space && request[at] != 0x3f; at++) {
      final byte = request[at];
      if (byte < space ||
          byte >= 0x7f ||
          byte == 0x25 || // %
          byte == 0x5c || // a backslash
          byte == 0x23 || // #
          (byte == slash &&
              (request[at + 1] == slash || request[at + 1] == 0x2e))) {
        return null;
      }
    }
    final path = String.fromCharCodes(request, start, at);
    if (method == 'HEAD' ||
        _neverShed.contains(path) ||
        _isPublish(path) ||
        path == _doctorPath) {
      return null;
    }
    if (_stopping && _asksForUpgrade(request)) {
      return null; // [_mustShed] looks whether it is a handshake.
    }
    final nowUs = ServeClock.read();
    final waitedUs = _currentLagUs(nowUs);
    _countShed(
      method,
      path,
      loopUs: waitedUs,
      isAtDoor: !_overloadedAt(nowUs, waitedUs),
    );
    return (_stopping ? _lastRefusals : _refusals)[RetryAfterSpread.next()];
  }

  /// Whether the head of [request], given whole, may have an `Upgrade` field.
  static bool _asksForUpgrade(Uint8List request) =>
      latin1.decode(request).toLowerCase().contains('\nupgrade');

  /// The answer to a request that is not let in, where [Response]s are
  /// written.
  static Response _refusal() => Response(
    status: HttpStatus.serviceUnavailable,
    headers: Headers(<String, Object>{
      'content-type': 'application/json',
      'retry-after': RetryAfterSpread.next(),
      'cache-control': 'no-store',
    }),
    body: BytesBody(utf8.encode(_refusalBody)),
  );

  static const String _refusalBody = '{"message":"Service Unavailable"}';

  /// The answer to a request that has waited for a handler since [since] and
  /// gets none: it was sent away from the line, or its turn came when nothing
  /// [_isOver] starts. Nobody reads it where the connections are closed already.
  Response _notLetIn(Request request, int since) {
    if (!_isOver) {
      _countShed(
        request.method,
        request.path,
        handlerUs: ServeClock.read() - since,
      );
    }
    return _refusal();
  }

  /// The answer of [_refuseUnread] for each `Retry-After`.
  static final Map<String, Uint8List> _refusals = _refusalsWith('');

  /// The same while the server stops: the connection closes behind it.
  static final Map<String, Uint8List> _lastRefusals = _refusalsWith(
    'connection: close\r\n',
  );

  static Map<String, Uint8List> _refusalsWith(String header) => {
    for (final seconds in const ['1', '2', '3'])
      seconds: utf8.encode(
        'HTTP/1.1 503 Service Unavailable\r\n'
        '$header'
        'content-type: application/json; charset=utf-8\r\n'
        'cache-control: no-store\r\n'
        'retry-after: $seconds\r\n'
        'content-length: ${_refusalBody.length}\r\n'
        '\r\n'
        '$_refusalBody',
      ),
  };

  /// Counts a request refused by load shedding, which has waited for its turn in
  /// the event loop for [loopUs] or for a handler for [handlerUs], or was refused
  /// [isAtDoor] ([_isLineTooLong]), and logs why, once a second at most.
  ///
  /// In a stop [ServeOptions.maxQueueDelay] refuses once and for good, when one
  /// has waited for too long: see [GracefulServerSocket.refuseRest]. Who comes
  /// behind too many others says nothing about those, who are still in time.
  /// Nor does [ServeOptions.maxInFlight]: it says how many are served at once,
  /// and not that the server is behind.
  void _countShed(
    String method,
    String path, {
    int loopUs = 0,
    int handlerUs = 0,
    bool isAtDoor = false,
  }) {
    _shed++;
    _stir();
    final wasLate = _isLate;
    // Not when only [ServeOptions.maxInFlight] refuses it.
    final most = options.maxInFlight;
    if (most == null ||
        _inFlight < most ||
        _lineWaitUs(ServeClock.read()) >
            (options.maxQueueDelay?.inMicroseconds ?? 0)) {
      _gate?.refused();
    }
    if (!isAtDoor && (most == null || _inFlight < most)) {
      _socket?.refuseRest();
      if (_listener != null && _closed.isCompleted) {
        _lateAt = Duration.zero;
      }
    }
    onShed?.call();
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - _lastShedLogMs >= 1000) {
      _lastShedLogMs = now;
      final limit = options.maxInFlight;
      final String reason;
      if (_isTimeOver) {
        reason = 'the time of the stop is over (SHUTDOWN_TIMEOUT)';
      } else if (_forced) {
        reason = 'the stop is forced';
      } else if (_isCutOff) {
        reason = 'the server has stopped';
      } else if (limit != null && _inFlight >= limit) {
        reason = '$limit requests in flight (HTTP_MAX_IN_FLIGHT=$limit)';
      } else if (wasLate) {
        reason = 'more had connected before the stop than it has time for';
      } else {
        String ms(int us) => (us / 1000).toStringAsFixed(0);
        final waited = handlerUs > 0
            ? handlerUs
            : _lineWaitUs(ServeClock.read());
        // As [_queueDelayUs] reads it: not a wait left from before the
        // lag timer stopped.
        final pooled = _lagTimer == null ? 0 : _poolStandingUs;
        // The longest of these waits is what holds the worker up.
        final loop = isAtDoor ? _line.aheadUs(ServeClock.read()) : loopUs;
        final gate = waited > loop && waited > pooled ? _gate : null;
        final cause = gate != null && handlerUs == 0 && _door!.knowsPace
            ? 'one more request would wait ${ms(waited)}ms for a handler, '
                  'behind ${gate.before} others '
                  '(HTTP_MAX_CONCURRENCY=${_concurrencyLabel()})'
            : gate != null && handlerUs == 0 && gate.isOurs
            ? 'a query would wait ${ms(waited)}ms for a database connection '
                  'if nobody were in line, where ${gate.waiting} requests '
                  'are '
                  '(HTTP_MAX_CONCURRENCY=${_concurrencyLabel()})'
            : gate != null
            ? 'a request has waited ${ms(waited)}ms for a handler '
                  '(HTTP_MAX_CONCURRENCY=${_concurrencyLabel()})'
            : pooled > loop
            ? 'queries waited ${ms(pooled)}ms for a database connection'
            : isAtDoor
            ? 'one more request would wait ${ms(loop)}ms for the event loop, '
                  'behind ${_line.length} others'
            : 'a request has waited ${ms(loop)}ms for the event loop';
        reason =
            '$cause (HTTP_MAX_QUEUE_DELAY='
            '${options.maxQueueDelay!.inMilliseconds}ms)';
      }
      logger.warning(
        'Load shedding: $reason; refused '
        '${Request.methodTextOf(method)} '
        '$path with 503 '
        '($_shed refused so far).',
      );
    }
  }

  /// The bound port (useful when `port: 0` was requested).
  int? get port => _server?.port ?? _listener?.port;

  /// The engine serving: [ServeOptions.ioEngine] for `dart:io`, or the
  /// name of the [ServerTransport] (`native`); `null` before [start].
  String? get engineName => _listener != null
      ? _transportName
      : _server != null
      ? ServeOptions.ioEngine
      : null;

  /// How many connections this engine accepted since [start]: it only
  /// grows, and is not the number of connections open now (a connection
  /// closed long ago still counts). For metrics and tests. Always 0 on a
  /// [ServerTransport], which does not report it.
  int get acceptedConnections => _socket?.accepted ?? 0;

  /// Binds and starts listening.
  ///
  /// The server runs in an error zone of its own, the requests in error
  /// zones inside it, which report their own errors as before. An error
  /// nothing in the server's zone caught is logged, counted
  /// ([uncaughtErrors]), and the server goes on serving. An
  /// [OutOfMemoryError] or a [StackOverflowError] is counted and handed on
  /// to the zone around the server's, where it ends the isolate: its text
  /// is then on the error output, and its line is in the log when the
  /// isolate lives long enough to write it. A failure to bind is thrown
  /// here, to the caller.
  Future<void> start() {
    if (options.drainDelay > _drainDelay) {
      logger.warning(
        'SHUTDOWN_DRAIN_DELAY (${options.drainDelay.inMilliseconds} ms) is '
        'more than half of SHUTDOWN_TIMEOUT '
        '(${options.shutdownTimeout.inMilliseconds} ms): a stop waits '
        '${_drainDelay.inMilliseconds} ms, so that the requests in flight '
        'keep the rest of the timeout.',
      );
    }
    // Made outside that zone, where the caller is: a future hands its
    // error to the listeners of its own error zone only.
    final started = Completer<void>();
    runZonedGuarded(() {
      unawaited(
        _start().then<void>((_) {
          if (tellsChoice && !_stopping) {
            _sweepTimer = Timer(sweepsAfter, () => unawaited(sweepUploads()));
          }
          started.complete();
        }, onError: started.completeError),
      );
    }, _uncaught);
    return started.future;
  }

  /// Reports [error], an application's error that reached no zone of the
  /// server's (a timer a provider started at boot), as one of its own:
  /// logged, rate-limited as those are, and counted in [uncaughtErrors].
  /// Not for an [OutOfMemoryError] or a [StackOverflowError], which the
  /// server's zone would throw on.
  @internal
  void reportUncaught(Object error, StackTrace stackTrace) =>
      _uncaught(error, stackTrace);

  void _uncaught(Object error, StackTrace stackTrace) {
    _uncaughtErrors++;
    final fatal = error is OutOfMemoryError || error is StackOverflowError;
    // The report runs in a zone of its own, which drops what it throws or
    // leaves behind (a log handler that fails): nothing of it is handed
    // to the zone around the server's, and nothing reports it.
    runZonedGuarded(() {
      onUncaughtError?.call();
      if (!fatal &&
          _uncaughtLogClock.isRunning &&
          _uncaughtLogClock.elapsedMilliseconds < 1000) {
        _uncaughtUnlogged++;
        return;
      }
      _uncaughtLogClock
        ..reset()
        ..start();
      final unlogged = _uncaughtUnlogged;
      _uncaughtUnlogged = 0;
      logger.error(
        "Uncaught error in the server's zone: "
        '${writeFailureText(error)}'
        '${unlogged == 0 ? '' : ' ($unlogged more since the last line)'}',
        stackTrace: stackTrace,
      );
    }, (Object _, StackTrace _) {});
    if (fatal) {
      // Not a state to go on serving in: handed on to the zone around the
      // server's, as an error outside the server's zone is.
      Error.throwWithStackTrace(error, stackTrace);
    }
  }

  /// Whether a [start] has not ended yet.
  bool _isStarting = false;

  Future<void> _start() async {
    if (_isStarting || _server != null || _listener != null) {
      throw StateError('ServerEngine is already running.');
    }
    _isStarting = true;
    try {
      await _bind();
    } finally {
      _isStarting = false;
    }
  }

  Future<void> _bind() async {
    if (app.selectHttpEngine(options.engine)
        case (final name, final transport)?) {
      if (await _startTransport(name, transport)) {
        return;
      }
    }
    // Through a socket whose stream outlives its accepting, so a drain can
    // stop new connections and still answer those just accepted.
    late final GracefulServerSocket socket;
    socket = await GracefulServerSocket.bind(
      options.host,
      options.port,
      shared: options.shared,
      heardAgain: () => RequestFramingSocket.heardAgain,
      inLine: _inLine,
      // Each connection's request framing is read before dart:io reads
      // it: see _handle.
      wrap: (connection) => RequestFramingSocket(
        connection,
        refusal: _refuseUnread,
        refuses: () {
          if (_isOver) {
            _endOverdue();
            return true;
          }
          final nowUs = ServeClock.read();
          return _overloadedAt(nowUs, _currentLagUs(nowUs)) ||
              _isLineTooLong(nowUs);
        },
        tells: _refused.add,
        closes: () => _stopping,
        onHeard: () => _heard++,
        connections: _connections,
        onFirst: (connection) => socket.heard(connection),
        idleTimeout: options.idleTimeout,
        sendTimeout: options.sendTimeout > Duration.zero
            ? options.sendTimeout
            : null,
        maxHeaders: options.maxHeaders,
      ),
    );
    if (_stopping) {
      // stop() came while the port was being bound and has drained what
      // there was: nothing listens.
      await socket.close();
      return;
    }
    _socket = socket;
    final server = HttpServer.listenOn(socket);
    server.idleTimeout = options.idleTimeout;
    // dart:io starts every response from these defaults (X-Frame-Options:
    // SAMEORIGIN, ...) and shares their value lists, so adding to a response
    // header appended to the server's defaults: values piled up across
    // requests. Daravel's middleware sets these headers itself.
    server.defaultResponseHeaders.clear();
    kernel.defaultTimeout = options.requestTimeout;
    _server = server;
    // dartisan doctor --live: measured while the server runs.
    app.startLiveDoctor();
    final handlerGate = _gate;
    if (handlerGate != null) {
      _tellLimit(handlerGate.limit);
      onWaiting?.call(0);
    }
    final address = server.address;
    _listenerAuthority = address.type == InternetAddressType.IPv6
        ? '[${address.host}]:${server.port}'
        : '${address.host}:${server.port}';
    if (options.handleSignals) {
      _installSignalHandlers();
    }
    logger.info(
      'Daravel server listening on http://${options.host}:${server.port}',
    );
    _zone = Zone.current;
    server.listen(
      _handle,
      onError: (Object error, StackTrace stackTrace) => logger.error(
        'HTTP server error',
        error: error,
        stackTrace: stackTrace,
      ),
      // The listener ended. During a stop that is its first step, with
      // requests still in flight: [stop] completes [done] when they have
      // ended.
      onDone: () {
        if (!_stopping && !_done.isCompleted) {
          _done.complete();
        }
      },
    );
  }

  /// Open WebSockets, with the spread of their close at shutdown
  /// ([Response.webSocketDrainSpread]).
  final Map<WebSocket, Duration?> _sockets = <WebSocket, Duration?>{};

  /// The guard of each upgraded socket ([_upgrade]), handed the
  /// BufferedWebSocket over it in [_session], which is what closes the
  /// connection once the application's frames flow.
  final Expando<WebSocketGuard> _guards = Expando<WebSocketGuard>('guard');

  /// Open WebSocket connections on this engine.
  int get openWebSockets => _sockets.length;

  /// What upgrades a WebSocket request in place of
  /// [WebSocketTransformer.upgrade], for tests of an upgrade that fails
  /// before or after it took the connection over. For tests only: it is
  /// never read from configuration, it applies to every engine of the
  /// isolate, and a test that sets it puts it back to null in its
  /// `tearDown`.
  @visibleForTesting
  static Future<WebSocket> Function(
    HttpRequest request, {
    CompressionOptions compression,
    int? maxPayloadLength,
  })?
  webSocketUpgradeOverride;

  /// The 400 a handshake that cannot be upgraded gets ([_refuseHandshake]),
  /// as `kernel.terminate` sees it.
  static Response get _handshakeRefused =>
      Response.text('Bad Request', status: 400);

  /// Upgrades [httpRequest] (its middleware has passed): the socket, or
  /// none and what was answered instead, for `kernel.terminate`. Requests
  /// that do not ask for an upgrade are answered by [_handle]. A handshake
  /// that does not
  /// read as one, or an upgrade that fails: 400. An upgrade that fails
  /// after it took the connection over answers nothing (the socket is
  /// destroyed); terminate sees that 400 too, the answer the handshake
  /// failed with.
  ///
  /// A WebSocket request read while the server stops (accepted just before
  /// it stopped accepting) is upgraded too, and closed `goingAway` within
  /// its route's drain spread like the sockets already open ([_session]):
  /// its client reconnects to another worker. It used to get 426, which
  /// tells a client asking for an upgrade that it must upgrade: Pusher
  /// clients took that as a failure, and a rolling restart refused the
  /// connections that landed on the worker going down.
  Future<({WebSocket? socket, Response? answered, ConnectionEnd end})> _upgrade(
    HttpRequest httpRequest,
    Request request,
    Response response,
    String id,
  ) async {
    final ask = _upgradeAsk(httpRequest, request);
    if (ask == _UpgradeAsk.malformed) {
      logger.warning(
        'WebSocket handshake refused for request $id: its headers do not '
        'read as one handshake',
        <String, Object?>{'request_id': id, 'path': httpRequest.uri.path},
      );
      await _refuseHandshake(httpRequest);
      return (
        socket: null,
        answered: _handshakeRefused,
        end: ConnectionEnd.answered,
      );
    }
    // The server reads the frames itself (WebSocketGuard): a message is
    // limited as a whole, fragments are assembled before the WebSocket
    // reads them, control frames are rate limited, and what waits to be
    // written (PONGs included) is counted.
    final guard = WebSocketGuard(
      WebSocketGuardLimits(
        maxMessageBytes: response.webSocketMaxPayloadBytes,
        maxBufferedBytes: response.webSocketMaxBufferedBytes,
        assembleTimeout: response.webSocketAssembleTimeout,
        controlFrameBurst: response.webSocketControlFrameBurst,
        controlFramesPerSecond: response.webSocketControlFramesPerSecond,
        closeGrace:
            webSocketCloseGrace ?? WebSocketGuardLimits.defaultCloseGrace,
      ),
      onViolation: (code, reason) => logger.warning(
        'WebSocket closed ($code): $reason',
        <String, Object?>{'request_id': id, 'path': httpRequest.uri.path},
      ),
      onSlowClient: () {
        app.container.tryMake<SlowClients>()?.record(SlowClients.webSocket);
        logger.warning(
          'WebSocket closed: the client read too slowly '
          '(more than ${response.webSocketMaxBufferedBytes} bytes waiting '
          'to be written)',
          <String, Object?>{'request_id': id, 'path': httpRequest.uri.path},
        );
      },
    );
    try {
      final socket =
          await (webSocketUpgradeOverride ?? WebSocketTransformer.upgrade)(
            guard.wrap(httpRequest),
            // An offer with a window size RFC 7692 does not allow is
            // declined: the connection goes on uncompressed.
            compression:
                response.webSocketCompression &&
                    _deflateOfferAcceptable(httpRequest.headers)
                ? CompressionOptions.compressionDefault
                : CompressionOptions.compressionOff,
            // With the guard's assembly, the limit of a whole message (and
            // of what a compressed one inflates to).
            maxPayloadLength: response.webSocketMaxPayloadBytes,
          );
      guard.attach(socket);
      _guards[socket] = guard;
      return (socket: socket, answered: null, end: ConnectionEnd.upgraded);
    } catch (error) {
      logger.warning(
        'WebSocket upgrade failed for request $id: $error',
        <String, Object?>{'request_id': id, 'path': httpRequest.uri.path},
      );
      final isTaken = guard.detached;
      if (isTaken) {
        // The socket was taken over: nothing to answer with.
        guard.abort();
      } else {
        await _refuseHandshake(httpRequest);
      }
      return (
        socket: null,
        answered: _handshakeRefused,
        end: isTaken ? ConnectionEnd.writeFailed : ConnectionEnd.answered,
      );
    }
  }

  /// The headers of a WebSocket handshake.
  static const List<String> _handshakeHeaders = [
    'upgrade',
    'sec-websocket-accept',
    'sec-websocket-extensions',
    'sec-websocket-protocol',
  ];

  /// Whether [httpRequest] asks for the WebSocket protocol, read without
  /// throwing: a request whose handshake headers do not read as one (a
  /// single-valued one given twice, such as `Sec-WebSocket-Key`) is
  /// [_UpgradeAsk.malformed], answered 400 by [_upgrade] and taken as no
  /// upgrade by the drain ([_handle]). `Connection`, `Sec-WebSocket-Protocol`
  /// and `Sec-WebSocket-Extensions` may come as lists or repeated
  /// (RFC 6455 §4.1), and that is not malformed.
  static _UpgradeAsk _upgradeAsk(HttpRequest httpRequest, Request request) {
    if (!isWebSocketUpgrade(request)) {
      return _UpgradeAsk.none;
    }
    try {
      return WebSocketTransformer.isUpgradeRequest(httpRequest)
          ? _UpgradeAsk.upgrade
          : _UpgradeAsk.none;
    } on Object {
      return _UpgradeAsk.malformed;
    }
  }

  /// Answers a handshake that cannot be upgraded with 400 and closes the
  /// connection, not left to its idle timeout: without any handshake
  /// header the upgrade may have set already, so the client does not read
  /// it as half an upgrade.
  Future<void> _refuseHandshake(HttpRequest httpRequest) async {
    try {
      final response = httpRequest.response;
      for (final name in _handshakeHeaders) {
        response.headers.removeAll(name);
      }
      response
        ..statusCode = HttpStatus.badRequest
        ..persistentConnection = false
        ..headers.set(HttpHeaders.connectionHeader, 'close')
        ..headers.contentType = ContentType.text
        ..write('Bad Request');
      // Ended in the server's zone: see [Response.writeTo].
      await _zone.run(() => SharedResult<void>(response.close)).value;
    } on Object {
      // Answered already, or gone: closed either way.
    }
  }

  /// Runs [handler] in the request's scope until [socket] closes. It holds
  /// no [HttpRequest]: an idle connection keeps only what it needs.
  Future<void> _session(
    WebSocket upgraded,
    Request request,
    Response response,
    WebSocketHandler handler,
    String id,
  ) async {
    // Frames wait in a counted queue: a client that reads too slowly is
    // closed instead of growing the heap (BufferedWebSocket).
    final slowClients = app.container.tryMake<SlowClients>();
    final socket = BufferedWebSocket(
      upgraded,
      maxBufferedBytes: response.webSocketMaxBufferedBytes,
      slowClientCode: response.webSocketSlowClientCode,
      onSlowClient: () {
        slowClients?.record(SlowClients.webSocket);
        logger.warning(
          'WebSocket closed: the client read too slowly '
          '(more than ${response.webSocketMaxBufferedBytes} bytes waiting)',
          <String, Object?>{'request_id': id, 'path': request.path},
        );
      },
    );
    _guards[upgraded]?.attach(socket);
    _sockets[socket] = response.webSocketDrainSpread;
    logger.info(
      '${request.method} ${request.path} 101 (WebSocket)',
      <String, Object?>{'request_id': id},
    );
    try {
      final handled = Future<void>.sync(() => handler(socket, request));
      if (_stopping) {
        // Upgraded during the drain: told to go away like the others, once
        // its handler has greeted it (a Pusher server's
        // `connection_established`), or after [drainGreeting] for a handler
        // that runs until the socket closes.
        unawaited(
          Future.any<void>(
            [
              handled.then<void>((_) {}, onError: (Object _) {}),
              Future<void>.delayed(drainGreeting),
            ],
          ).then((_) => _closeGoingAway(socket, response.webSocketDrainSpread)),
        );
      }
      await handled;
      // A handler that returned without listening may still listen later
      // (once its async setup is done). If nothing has listened after
      // [_lateListen], what the client sends is read here and dropped, so
      // its close or its going away ends the session; a listen after that
      // takes the reading over. Not when the socket is closing or closed
      // (its close reads the client's answer itself).
      final takeOver = Timer(_lateListen, () {
        if (socket.readyState == WebSocket.open && !socket.isListened) {
          try {
            socket.drainUnlistened();
          } on StateError {
            // A last fence: the stream was read without going through this
            // socket (none of the server's paths does that), so it is read
            // already and nothing is left to do.
          }
        }
      });
      try {
        await socket.done;
      } finally {
        // Also when `done` fails: the timer is not left behind.
        takeOver.cancel();
      }
    } catch (error, stackTrace) {
      logger.error(
        'WebSocket handler failed for request $id',
        error: error,
        stackTrace: stackTrace,
        context: <String, Object?>{'request_id': id, 'path': request.path},
      );
      await socket.close(WebSocketStatus.internalServerError);
    } finally {
      _sockets.remove(socket);
      _goingAway.remove(socket)?.cancel();
      await kernel.terminate(request, response);
    }
  }

  /// What a failed write is logged with: the type of [error] and the first
  /// line of its text, [writeFailureTextLength] characters at most. Never
  /// the whole text: `dart:io` quotes in it what it did not take, the chunk
  /// that went past a declared length (`... expected 1024. [<the chunk>]`)
  /// or a header value (`... field value: "<the value>"`), which are parts
  /// of the response, and it ends an `HttpException` with the URL of the
  /// request or of an upstream (`, uri = ...`), whose query may hold a
  /// signature or a token. The text ends before each of them.
  @visibleForTesting
  static String writeFailureText(Object error) {
    if (error case _SourceFailure(:final reason)) {
      return writeFailureText(reason);
    }
    var text = '$error';
    for (final (said, quote) in const [
      ('Content size exceeds', '['),
      ('Invalid HTTP header field value', ': "'),
      ('', ', uri = '),
    ]) {
      final quoted = text.indexOf(quote, text.indexOf(said) + 1);
      if (text.contains(said) && quoted >= 0) {
        text = text.substring(0, quoted).trimRight();
      }
    }
    final line = text.indexOf('\n');
    if (line >= 0) {
      text = text.substring(0, line);
    }
    if (text.length > writeFailureTextLength) {
      text = '${text.substring(0, writeFailureTextLength)}…';
    }
    final type = '${error.runtimeType}';
    return text.startsWith(type) ? text : '$type: $text';
  }

  /// The most characters of an error's text a failed write is logged with.
  static const int writeFailureTextLength = 200;

  /// Stops accepting connections, waits for the requests in flight (their
  /// responses written, `terminate()` run), up to
  /// [ServeOptions.shutdownTimeout], then closes the connections that are
  /// left and completes [done]. With [force] nothing is waited for, also
  /// when it is asked while an earlier stop still waits, in its grace or
  /// for the requests.
  ///
  /// The future ends with [done]. A request that asks for the stop (a route
  /// calling `Application.restart`) is in flight itself: inside a request
  /// this server is handling, also in a scope opened within it (a job run
  /// inline), the future ends earlier, once the listener is closed, and
  /// [done] waits for that request as for the others. Code that a request
  /// only waits for (a listener subscribed at boot or by an earlier
  /// request) is not in it and gets [done]: a request that awaits such a
  /// stop waits for itself, until the timeout. A step that fails is logged,
  /// and [done] completes all the same.
  Future<void> stop({bool force = false}) {
    if (force && !_forced) {
      _force.complete();
    }
    if (!_stopping) {
      _stopping = true;
      _sweepTimer?.cancel();
      _sinceStop.start();
      _connections.begin();
      if (_listener case final listener?) {
        _given.begin(listener, webSockets: _sockets.length);
      }
      unawaited(_drain(force));
    } else if (force) {
      // The drain under way stops waiting, and closes what is left.
      // What has come to those that are open is not known: closing the socket
      // closes the idle ones in this very turn.
      _connections.mayBeUnread = true;
      unawaited(_socket?.finish()); // also when it still takes some in
      for (final MapEntry(key: socket, value: timer)
          in _goingAway.entries.toList()) {
        timer.cancel();
        _sendAway(socket);
      }
      _grace?.complete();
      _grace = null;
      _idle?.complete();
      _idle = null;
    }
    return askedFromRequest ? _closed.future : done;
  }

  /// Whether the code running now belongs to a request in flight here.
  @internal
  bool get askedFromRequest {
    if (_requestZones.isEmpty) {
      return false;
    }
    for (Zone? zone = Zone.current; zone != null; zone = zone.parent) {
      if (_requestZones.contains(zone)) {
        return true;
      }
    }
    return false;
  }

  /// [ServeOptions.drainDelay], at most half of the shutdown timeout: the
  /// delay comes out of the time of the requests in flight, which keep
  /// the other half.
  Duration get _drainDelay {
    final half = options.shutdownTimeout ~/ 2;
    return options.drainDelay < half ? options.drainDelay : half;
  }

  Future<void> _drain(bool force) async {
    // One deadline for all of it.
    final drainWatch = _sinceStop;
    // [done] is completed here and nowhere else once a stop has begun (the
    // listener's end no longer does it), so also when a step below throws.
    try {
      app.serverStopping(options.shutdownTimeout);
      _refused.stop();
      // Until the last answer who comes is judged as before, by the lag
      // timer, the door and the limit: a stop in a storm has thousands left
      // to answer. Outside of one the requests in line all start now.
      if (_controller case final controller? when !_isRefusing) {
        _applyLimit(controller.reset());
      }
      for (final subscription in _signals) {
        await subscription.cancel();
      }
      _signals.clear();
      // Open WebSockets would hold the shutdown until its timeout: tell
      // clients the server is going away so they reconnect elsewhere. Those
      // of a route with a drain spread (the Pusher server) close at random
      // moments within it, so their clients do not all reconnect at once.
      for (final MapEntry(key: socket, value: spread)
          in _sockets.entries.toList()) {
        _closeGoingAway(socket, spread);
      }
      await _stopTransport(force: force);
      final server = _server;
      if (server != null) {
        // Readiness already fails (markDraining above). After drainDelay,
        // still accepting, accept no new
        // connection; keep the ones accepted just before for drainGrace, so
        // their requests are read and answered (with `Connection: close`)
        // instead of the connection closing on them; then the idle ones go.
        final socket = _socket;
        if (socket != null && !force) {
          final delay = _drainDelay;
          if (delay > Duration.zero && !_forced) {
            // Still accepting, readiness failing: the proxy's next check
            // takes this server out before the port closes.
            final waited = _grace = Completer<void>();
            final timer = Timer(delay, () {
              if (identical(_grace, waited)) {
                _grace = null;
                waited.complete();
              }
            });
            await waited.future;
            timer.cancel();
          }
          // Those it takes in are to be answered as well: at most half of
          // what is left goes by meanwhile.
          await socket.stopAccepting(
            within: options.shutdownTimeout - drainWatch.elapsed,
          );
          final rest = options.shutdownTimeout - drainWatch.elapsed;
          final grace = options.drainGrace < rest ? options.drainGrace : rest;
          _refuseAfter(grace);
          var isAllRead = false;
          if (grace > Duration.zero && !_forced) {
            final waited = _grace = Completer<void>();
            final timer = Timer(grace, () {
              if (identical(_grace, waited)) {
                _grace = null;
                waited.complete();
              }
            });
            await waited.future;
            timer.cancel();
            isAllRead = await _untilAllAreRead(drainWatch);
          }
          _connections.mayBeUnread = !isAllRead;
          await _within(
            Future.any([socket.finish(), _force.future]),
            options.shutdownTimeout - drainWatch.elapsed,
          );
        }
        // What is left of the shutdown timeout once the grace was spent, so
        // the whole drain stays within it.
        final left = options.shutdownTimeout - drainWatch.elapsed;
        try {
          try {
            await Future<void>(() async {
              // Before that closes the connections of those that wait for it,
              // and to have all of these answers to wait for below.
              _refused.tellAll();
              await (force ? _cutOff(server) : server.close());
              if (!_closed.isCompleted) {
                _closed.complete();
              }
              // HttpServer.close ends with the listener and the idle
              // connections. The connections whose requests are being
              // handled stay open, and nothing of dart:io waits for them.
              if (!force && !_forced && (_inFlight > 0 || _line.isNotEmpty)) {
                await (_idle ??= Completer<void>()).future;
              }
              // Nor for the answers that no such request stands for.
              if (!force &&
                  !_forced &&
                  !await _connections.earlyWritten(
                    within: _linger,
                    unless: _force.future,
                  )) {
                await _cutOff(server);
              }
            }).timeout(left.isNegative ? Duration.zero : left);
            if (_forced && !force) {
              await _cutOff(server);
            }
          } on TimeoutException {
            if (!_isOverdue) {
              _isOverdue = true;
              logger.warning(_timeoutReached);
            }
            await _cutOff(server);
          }
        } catch (error, stackTrace) {
          logger.error(
            'Error while closing server',
            error: error,
            stackTrace: stackTrace,
          );
        } finally {
          // HttpServer.close does not close a socket given to listenOn (it
          // stays the caller's): without this a forced stop, or a close that
          // threw, left the port bound and accepting connections nobody
          // served. Idempotent after the drain above.
          if (socket != null) {
            final left = options.shutdownTimeout - drainWatch.elapsed;
            await _within(
              socket.finish(),
              left < mostForClosing ? left : mostForClosing,
            );
          }
        }
      }
    } catch (error, stackTrace) {
      logger.error(
        'Error while stopping the server',
        error: error,
        stackTrace: stackTrace,
      );
    } finally {
      _lagTimer?.cancel();
      _lagTimer = null;
      _takeCensus();
      // Whoever still holds a handler may never give it back.
      _isCutOff = true;
      _gate?.sendAllAway();
      if (!_closed.isCompleted) {
        _closed.complete();
      }
      if (!_done.isCompleted) {
        _done.complete();
      }
    }
  }

  /// The stop has ended: see [stopCensus]. A supervisor writes the line of
  /// its workers itself.
  void _takeCensus() {
    try {
      final elapsed = _sinceStop.elapsed;
      final census = _census = _listener == null
          ? _connections.end(elapsed: elapsed, isTimedOut: _isOverdue)
          : _given.end(
              engine: _transportName!,
              elapsed: elapsed,
              isTimedOut: _isOverdue,
            );
      if (!app.supervised) {
        census.logTo(logger, 'Server stopped');
      }
    } on Object {
      // Neither the count nor a log that fails keeps a stop from its end.
    }
  }

  /// On how many connections something came since the stop began.
  int _heard = 0;

  /// Waits, once [ServeOptions.drainGrace] is over, for the requests that had
  /// arrived by then: to close their connection resets it.
  ///
  /// The clock does not tell. `dart:io` reports what has arrived a few
  /// connections at a time, and on a machine that is late, or while requests
  /// are being handled, the grace can end between two reports. But it looks
  /// between the start of a timer and its end: where nobody was heard in a few
  /// turns, nobody waited, as in [GracefulServerSocket.stopAccepting].
  ///
  /// Whether nobody waited: not known when the time was over before, or the
  /// stop was forced. Nor when a handler held up the last turn, for what came
  /// meanwhile lies behind the timer: a few more turns are for that, and no
  /// more, as handlers may go on like this.
  Future<bool> _untilAllAreRead(ServeWatch drainWatch) async {
    bool isOver() => _forced || drainWatch.elapsed >= options.shutdownTimeout;
    var quiet = 0;
    while (!isOver() && quiet < 16) {
      final before = _heard;
      final began = drainWatch.elapsed;
      await Future<void>.delayed(const Duration(milliseconds: 1));
      quiet = _heard == before ? quiet + 1 : 0;
      if (quiet >= 4 && drainWatch.elapsed - began < _heldUp) {
        return !isOver();
      }
    }
    return false;
  }

  /// A turn of the event loop that takes as long was held up. A timer of one
  /// millisecond takes up to 32 on Windows.
  static final Duration _heldUp = Duration(
    milliseconds: Platform.isWindows ? 50 : 10,
  );

  /// How long a forced stop waits for what it closes to be closed. That is
  /// done at once, unless the system or a [ServerTransport] hangs.
  @internal
  static const Duration mostForClosing = Duration(seconds: 1);

  /// Waits for [step], which never fails, for [atMost]: it goes on, and the
  /// stop as well.
  static Future<void> _within(Future<void> step, Duration atMost) => step
      .timeout(atMost.isNegative ? Duration.zero : atMost, onTimeout: () {});

  final Random _drainRandom = Random();

  /// How long a WebSocket upgraded during the drain is given to greet its
  /// client before it is told to go away, when its handler has not returned
  /// by then (one that runs until the socket closes).
  static const Duration drainGreeting = Duration(milliseconds: 100);

  /// How long a `router.ws` handler that returned without listening has to
  /// listen before the server reads (and drops) what its client sends.
  static const Duration _lateListen = Duration(seconds: 5);

  /// Closes [socket] `goingAway` at once, or at a random moment within its
  /// route's drain [spread] (bounded by what is left of the shutdown timeout),
  /// which a forced stop does not wait for.
  void _closeGoingAway(WebSocket socket, Duration? spread) {
    final left = options.shutdownTimeout - _sinceStop.elapsed;
    final bound = spread == null || spread < left ? spread : left;
    if (_forced || bound == null || bound <= Duration.zero) {
      _sendAway(socket);
    } else if (_sockets.containsKey(socket)) {
      _goingAway[socket] = Timer(
        bound * _drainRandom.nextDouble(),
        () => _sendAway(socket),
      );
    }
  }

  /// The open ones that are to go away at their moment within the spread.
  final Map<WebSocket, Timer> _goingAway = <WebSocket, Timer>{};

  static void _sendAway(WebSocket socket) => unawaited(
    socket.close(WebSocketStatus.goingAway, 'Server shutting down'),
  );

  void _installSignalHandlers() {
    _signals.add(
      ProcessSignal.sigint.watch().listen((_) => _onSignal('SIGINT')),
    );
    if (!Platform.isWindows) {
      _signals.add(
        ProcessSignal.sigterm.watch().listen((_) => _onSignal('SIGTERM')),
      );
    }
    if (hangupStops()) {
      _signals.add(
        ProcessSignal.sighup.watch().listen((_) => _onSignal('SIGHUP')),
      );
    }
  }

  /// Whether `SIGINT`, `SIGTERM` or `SIGHUP` stopped this server: its process is to
  /// end.
  @internal
  bool get stoppedBySignal => _stoppedBySignal;
  bool _stoppedBySignal = false;

  void _onSignal(String name) {
    _stoppedBySignal = true;
    logger.info('Received $name, shutting down gracefully...');
    unawaited(stop());
  }

  /// Answers a request that could not be turned into a [Request] (see
  /// [Request.fromHttpRequest]) with its [HttpException] status, or 400, and
  /// closes the connection: nothing of it was read or trusted.
  void _rejectMalformed(HttpRequest httpRequest, String id, Object error) {
    _discardBody(httpRequest);
    final status = error is HttpException
        ? error.status
        : HttpStatus.badRequest;
    final message = error is HttpException && status < 500
        ? error.message
        : 'Bad Request';
    logger.warning(
      'Malformed request refused with $status: $error',
      <String, Object?>{'request_id': id},
    );
    try {
      final response = httpRequest.response
        ..statusCode = status
        ..headers.contentType = ContentType.json
        ..headers.set(HttpHeaders.connectionHeader, 'close')
        ..headers.set(HttpHeaders.cacheControlHeader, 'no-store');
      response.write(jsonEncode(<String, Object?>{'message': message}));
      _owes(httpRequest);
      _early(
        httpRequest,
        response.close().then<void>(
          (_) => _ended(httpRequest, .answered),
          // Client gone.
          onError: (Object _) => _ended(httpRequest, .writeFailed),
        ),
      );
    } on Object {
      _ended(httpRequest, .writeFailed);
      // Headers already sent or the socket is gone: nothing left to do.
    }
  }

  /// Why [httpRequest]'s headers exceed [ServeOptions.maxHeaderBytes] or
  /// [ServeOptions.maxHeaderLineBytes] (the largest header's name and size,
  /// never its value), or `null` within both. One pass over what `dart:io`
  /// parsed already; header strings hold one character per byte received.
  String? _headersTooLarge(HttpRequest httpRequest) => _headersOverLimit(
    httpRequest.method.length + httpRequest.uri.toString().length,
    httpRequest.headers.forEach,
  );

  /// [_headersTooLarge] for a request line of [lineBytes] (the method and
  /// the target) and the headers [forEach] goes through.
  String? _headersOverLimit(
    int lineBytes,
    void Function(void Function(String name, List<String> values)) forEach,
  ) {
    final total = options.maxHeaderBytes;
    final line = options.maxHeaderLineBytes;
    final count = options.maxHeaders;
    if (total == null && line == null && count == null) {
      return null;
    }
    var size = lineBytes;
    var headers = 0;
    var largest = '';
    var largestSize = 0;
    forEach((name, values) {
      for (final value in values) {
        headers++;
        final header = name.length + value.length;
        size += header;
        if (header > largestSize) {
          largest = name;
          largestSize = header;
        }
      }
    });
    if (count != null && headers > count) {
      return '$headers headers, above $count';
    }
    if (line != null && largestSize > line) {
      return 'header "${loggable(largest)}" holds $largestSize bytes, above $line';
    }
    if (total != null && size > total) {
      return 'request line and headers hold $size bytes, above $total '
          '(largest: "${loggable(largest)}", $largestSize bytes)';
    }
    return null;
  }

  /// What a handler answered; a 500 in its place, logged, when that is not
  /// an answer. After a status below 200 the client waits on (RFC 9110,
  /// 15.2): it would take the answer to its next request on the connection
  /// for the one to this. The 101 of a WebSocket never comes here.
  Response _finalAnswer(Request request, Response response) {
    if (response.status >= 200) return response;
    logger.error(
      '${request.methodText} ${request.path} was answered with the status '
      '${response.status}, which ends no request: 500 was sent in its place. '
      'Answer with a status from 200 on.',
      context: <String, Object?>{'request_id': request.id},
    );
    response.letGoOfBody();
    return laravelErrorResponse(const <String, Object?>{
      'message': 'Server Error',
    }, status: 500);
  }

  /// Writes [response] to [httpRequest].
  Future<void> _write(
    Response response,
    HttpRequest httpRequest,
    RequestFramingSocket? connection,
  ) {
    if (response.body case final StreamBody body) {
      return _writeStream(response, body, httpRequest, connection);
    }
    return response.writeTo(
      httpRequest.response,
      sinkZone: _zone,
      head: httpRequest.method == 'HEAD',
    );
  }

  /// Throws when the client of [httpRequest], whose answer is written as far
  /// as `dart:io` tells, was given up ([RequestFramingSocket.isGivenUp]): then
  /// it was not.
  void _checkTaken(HttpRequest httpRequest, RequestFramingSocket? connection) {
    if ((connection ?? RequestFramingSocket.of(httpRequest))?.isGivenUp ??
        false) {
      throw _notTaken(_sendLimit);
    }
  }

  static const String _sendLimit = 'as long as HTTP_SEND_TIMEOUT allows';

  static SocketException _notTaken(String after) =>
      SocketException('the client took nothing of its answer for $after');

  /// Writes [response] with its streamed [body] to [httpRequest]; it counts
  /// as [_streams] tells meanwhile.
  ///
  /// A client that was cut off for being slow ([SseBody]) loses its
  /// connection when nothing arrived in [BufferedWebSocket.closeGraceCap],
  /// from one look to the next: no byte, or no chunk where the system does
  /// not tell of bytes ([RequestFramingSocket.reached]). `dart:io` would wait
  /// for it for as long as it keeps that open. Not sooner: the system of a
  /// client that reads slowly makes room in steps, of hundreds of kilobytes
  /// or more, and nothing arrives between two of them.
  Future<void> _writeStream(
    Response response,
    StreamBody body,
    HttpRequest httpRequest,
    RequestFramingSocket? connection,
  ) async {
    Timer? giveUp;
    if (httpRequest.protocolVersion == '1.0' &&
        body.contentLength == null &&
        httpRequest.method != 'HEAD') {
      (connection ?? RequestFramingSocket.of(httpRequest))?.endsByClosing();
    }
    if (body.stream case final SseBody events) {
      // Closed with its connection.
      // ignore: close_sinks
      final socket = connection ?? RequestFramingSocket.of(httpRequest);
      (int, int?) taken() => (events.taken, socket?.reached?.bytes);
      void wait() {
        final before = taken();
        giveUp = Timer(BufferedWebSocket.closeGraceCap, () {
          if (taken() == before) {
            httpRequest.response.deadline = Duration.zero;
          } else {
            wait();
          }
        });
      }

      events.onCutOff = wait;
    }
    try {
      await _streams(response, body).writeTo(
        httpRequest.response,
        sinkZone: _zone,
        head: httpRequest.method == 'HEAD',
      );
    } finally {
      giveUp?.cancel();
      _streamed();
    }
  }

  /// The answer in place of [response], whose header [name] cannot be sent:
  /// the error page, and the error reported, as if the handler had thrown.
  /// The kernel does so for what a route answers, behind the global
  /// middleware; this is for a value one of those gave.
  Future<Response> _errorForHeader(
    String name,
    Request request,
    Response response,
  ) async {
    response.letGoOfBody();
    try {
      final answer = await kernel.exceptions.handle(
        Headers.unsendableError(name),
        StackTrace.current,
        request,
      );
      if (answer.status >= 200 &&
          answer.webSocket == null &&
          answer.headers.unsendable(allowsDelete: false) == null) {
        return answer;
      }
      answer.letGoOfBody();
    } on Object catch (error, stackTrace) {
      logger.error(
        'The error page of ${request.methodText} ${request.path} failed',
        error: error,
        stackTrace: stackTrace,
        context: <String, Object?>{'request_id': request.id},
      );
    }
    return laravelErrorResponse(const <String, Object?>{
      'message': 'Server Error',
    }, status: 500);
  }

  /// [text] from a client, fit for a log line: at most [max] characters
  /// (then `…`), and every control or non-ASCII character as `?`, so a
  /// header name or path cannot forge log lines or fill them.
  @visibleForTesting
  static String loggable(String text, {int max = 64}) {
    final cut = text.length > max ? text.substring(0, max) : text;
    final safe = String.fromCharCodes([
      for (final unit in cut.codeUnits)
        unit < 0x20 || unit > 0x7e ? 0x3f : unit,
    ]);
    return text.length > max ? '$safe…' : safe;
  }

  /// Answers `431 Request Header Fields Too Large` (RFC 6585 §5) and closes
  /// the connection; logged at most once a second, so a client sending
  /// large headers in a loop does not fill the log.
  void _refuseHeaders(HttpRequest httpRequest, String reason) {
    _discardBody(httpRequest);
    _countHeaderRefusal(httpRequest.method, httpRequest.uri.path, reason);
    try {
      final response = httpRequest.response
        ..statusCode = HttpStatus.requestHeaderFieldsTooLarge
        ..headers.contentType = ContentType.json
        ..headers.set(HttpHeaders.connectionHeader, 'close')
        ..headers.set(HttpHeaders.cacheControlHeader, 'no-store');
      response.write(
        jsonEncode(<String, Object?>{
          'message': 'Request Header Fields Too Large',
        }),
      );
      _owes(httpRequest);
      _early(
        httpRequest,
        response.close().then<void>(
          (_) => _ended(httpRequest, .answered),
          // Client gone.
          onError: (Object _) => _ended(httpRequest, .writeFailed),
        ),
      );
    } on Object {
      _ended(httpRequest, .writeFailed);
      // The socket is gone: nothing left to do.
    }
  }

  /// Counts a `431` and logs it, once a second at most.
  void _countHeaderRefusal(String method, String path, String reason) {
    _headerRefusals++;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - _lastHeaderLogMs >= 1000) {
      _lastHeaderLogMs = now;
      logger.warning(
        'Request headers too large: $reason; refused '
        '${loggable(method)} ${loggable(path)} '
        'with 431 '
        '($_headerRefusals refused so far).',
      );
    }
  }

  void _handle(HttpRequest httpRequest) {
    final arrived = ServeClock.read();
    final connection = RequestFramingSocket.handing;
    final number = connection?.number ?? 0;
    (connection ?? RequestFramingSocket.of(httpRequest))?.gives();
    if (RequestFraming.hadTooManyHeaders(httpRequest)) {
      // Nothing behind its head is read any more: refused before any request
      // is shed, which would keep the connection.
      _refuseHeaders(httpRequest, 'more than ${options.maxHeaders} headers');
      return;
    }
    if (RequestFraming.isRefused(httpRequest)) {
      // Its body framing is ambiguous (a `Transfer-Encoding: chunked`
      // next to a `Content-Length`, or `chunked` named twice) and was
      // refused before dart:io read it ([RequestFraming]). RFC 9112 §6.1
      // lets a server refuse a request with both headers, and forbids
      // applying `chunked` twice. Or it has more than one `Host` line
      // (§3.2), or a target with a `\` in its path. Answered 400, the
      // connection closed, before anything else
      // reads it.
      _rejectMalformed(
        httpRequest,
        RequestId.generate(),
        BadRequestHttpException(
          RequestFraming.hadMalformedTarget(httpRequest)
              ? 'Malformed request URI or Host.'
              : 'Malformed request framing.',
        ),
      );
      return;
    }
    final exempt = _isExempt(httpRequest);
    // It lay behind whatever the event loop is late for.
    final waitedUs = _currentLagUs(arrived);
    if (!exempt && _isBehindLoop(arrived) && !_isLateHandshake(httpRequest)) {
      if (_isLineTooLong(arrived)) {
        _shedRequest(httpRequest, connection, number, isAtDoor: true);
      } else if (!_refusesHeaders(httpRequest)) {
        _line.add(
          _HeldRequest(httpRequest, connection, number, arrived - waitedUs),
        );
      }
      return;
    }
    if (_mustShed(httpRequest, arrived, waitedUs, exempt: exempt)) {
      _shedRequest(httpRequest, connection, number, loopUs: waitedUs);
    } else if (!_refusesHeaders(httpRequest)) {
      _letIn(
        httpRequest,
        connection,
        number,
        exempt: exempt,
        arrived: arrived,
        now: arrived,
      );
    }
  }

  /// Whether one that `dart:io` has read at [nowUs] waits in [_line]: others
  /// do, or it lay behind some that took longer than [_behindUs], by the tick
  /// of the lag timer that has not run since ([_lagExpectedUs]).
  ///
  /// So a request costs nothing more while the loop is on time. That timer runs
  /// with [ServeOptions.maxQueueDelay], or where the number of handlers follows
  /// the pool ([HandlerConcurrency.auto]); without it each is begun as it comes.
  bool _isBehindLoop(int nowUs) =>
      _lagTimer != null &&
      !_isOver &&
      (_line.isNotEmpty || nowUs - _lagExpectedUs > _behindUs);

  /// How late the event loop is when the line begins. Who stands in it has been
  /// read already, and lives on with all that `dart:io` made of it: that made
  /// the smallest handlers a fifth slower, where a few hundred connections had
  /// the next request ready at any moment. For less than this nobody else needs
  /// a turn so soon.
  ///
  /// Nor later than the limit, where that is less: only by those in line is a
  /// lag that stays told from one that passes ([LoopPatience]).
  late final int _behindUs = min(50000, _patience?.limitUs ?? 50000);

  /// Refuses [httpRequest] if its headers are too large, and tells whether they
  /// are. Before it waits for its turn: all of them would be kept until then.
  bool _refusesHeaders(HttpRequest httpRequest) {
    final reason = _headersTooLarge(httpRequest);
    if (reason != null) {
      _refuseHeaders(httpRequest, reason);
    }
    return reason != null;
  }

  /// Answers [httpRequest] of [connection], which came at [arrived] and has its
  /// turn [now].
  void _letIn(
    HttpRequest httpRequest,
    RequestFramingSocket? connection,
    int number, {
    required bool exempt,
    required int arrived,
    required int now,
  }) {
    // The slot is held until the response is written and terminate() has
    // run (deferred work runs on this worker's event loop too), or until a
    // WebSocket upgrade: a session can last hours and holds a socket, not a
    // slot (see [openWebSockets]). Released exactly once on every path.
    _inFlight++;
    _startLagTimer(now);
    _lagBusyUs = now;
    var released = false;
    Zone? zone;
    void release() {
      if (!released) {
        released = true;
        _requestZones.remove(zone);
        _released();
      }
    }

    final id = RequestId.generate();
    final Request request;
    try {
      // The listener is plain TCP (GracefulServerSocket): TLS ends in front
      // of it, and only a trusted proxy may say otherwise.
      request = Request.fromHttpRequest(
        httpRequest,
        id: id,
        listenerAuthority: _listenerAuthority,
      );
    } on Object catch (error) {
      // This runs inside the server's listen callback: an error thrown here
      // is uncaught and ends the isolate (the whole process with one
      // isolate, a worker under a supervisor). A request dart:io accepted
      // but the engine cannot represent is a client error: answer it.
      release();
      _rejectMalformed(httpRequest, id, error);
      return;
    }
    request.maxBodyBytes = options.maxBodyBytes;
    if (_stopping && _upgradeAsk(httpRequest, request) != _UpgradeAsk.upgrade) {
      // A request during drain reconnects after its response. An upgrade
      // becomes a WebSocket and receives the session's goingAway close.
      httpRequest.response.persistentConnection = false;
    }
    // Those that are never refused never wait for a handler either.
    final gate = exempt ? null : _gate;
    // The closure below lives as long as a WebSocket does: it lets go of
    // the HTTP request once the socket has taken over.
    HttpRequest? raw = httpRequest;

    // The handler's turn is in the zone of its request, not in one of its
    // own.
    final slot = exempt || !_watchesPools ? null : ConnectionWaitsSlot();

    unawaited(
      app.container
          .runScopedWith<void>(
            {ConnectionWaitsSlot.key: ?slot},
            'request',
            (scope) async {
              var bodyDetached = false;
              if (!released) {
                _requestZones.add(zone = Zone.current);
              }
              try {
                scope.put<Request>(request);
                Response response;
                var end = ConnectionEnd.answered;
                // Held from here until the handler has answered or
                // thrown: not while the response is written.
                var holdsHandler = false;
                _Turn? turn;
                try {
                  if (gate != null) {
                    final wait = gate.enter();
                    holdsHandler = wait == null || await wait;
                  }
                  if (gate != null && (!holdsHandler || _isOver)) {
                    response = _notLetIn(request, now);
                    end = .refused;
                  } else {
                    if (slot != null) {
                      slot.waits = turn = _turn(holdsHandler ? gate : null);
                    }
                    final answer = _respond(request);
                    response = answer is Future<Response>
                        ? await answer
                        : answer;
                  }
                  _warnUntrustedForwarding(request);
                } catch (error, stackTrace) {
                  logger.error(
                    'Unhandled error while handling '
                    '${request.methodText} ${request.path}',
                    error: error,
                    stackTrace: stackTrace,
                    context: <String, Object?>{'request_id': request.id},
                  );
                  response = laravelErrorResponse(const <String, Object?>{
                    'message': 'Server Error',
                  }, status: 500);
                } finally {
                  if (turn != null) {
                    turn.end();
                    // A body or a session may keep the rest for hours.
                    slot!.waits = turn = null;
                  } else if (holdsHandler) {
                    gate?.leave();
                  }
                }
                if (response.webSocket != null &&
                    _upgradeAsk(raw!, request) == _UpgradeAsk.none) {
                  response = Response.json(const <String, Object?>{
                    'message': 'Upgrade Required',
                  }, status: 426).withHeader('upgrade', 'websocket');
                }
                final onSocket = response.webSocket;
                if (onSocket != null) {
                  final (:socket, :answered, :end) = await _upgrade(
                    raw!,
                    request,
                    response,
                    request.id,
                  );
                  (connection ?? RequestFramingSocket.of(raw!))?.endedAs(
                    end,
                    isLast: true,
                  );
                  raw = null;
                  request.detachBody();
                  if (socket != null) {
                    release();
                    // The session terminates the request when it ends.
                    await _session(
                      socket,
                      request,
                      response,
                      onSocket,
                      request.id,
                    );
                  } else {
                    // Answered without a socket (400): terminated
                    // once, with what was answered, as a plain request is
                    // (kernel.terminate logs what fails in it and goes on).
                    await kernel.terminate(request, answered!);
                    release();
                  }
                  return;
                }
                response = _finalAnswer(request, response);
                if (response.headers.unsendable(allowsDelete: true)
                    case final name?) {
                  response = await _errorForHeader(name, request, response);
                }
                _DiscardedBody? unread;
                if (request.hasUnreadBody) {
                  // A 404, 401, 429, 413 or a handler that ignores the
                  // body: answer without waiting for it.
                  request.detachBody();
                  unread = await _settleUnreadBody(raw!);
                }
                // Over its limit while it was read (chunked, or longer than
                // declared): the rest is still coming, so answer, then close.
                final refused = request.bodyRefusedWhileReading;
                try {
                  if ((refused || (unread != null && !unread.arrived)) &&
                      response.body is! StreamBody) {
                    // The detached socket reads off the rest; the body is
                    // not cancelled, which would end the connection before
                    // the response leaves.
                    await _writeClosing(raw!, response, end: end);
                    // The detached socket owns the remaining body read.
                    bodyDetached = true;
                  } else {
                    if (_stopping ||
                        refused ||
                        (unread != null && !unread.arrived)) {
                      // A request in flight when the drain began, or a
                      // body still arriving: dart:io closes behind the
                      // answer then, and the client is told.
                      raw!.response.persistentConnection = false;
                    }
                    // Its reader may stop only now: a streamed answer can be
                    // made of the body.
                    request.passRefusedBody();
                    final givenUp = RequestFramingSocket.givenUp;
                    await _write(response, raw!, connection);
                    if (RequestFramingSocket.givenUp != givenUp) {
                      _checkTaken(raw!, connection);
                    }
                    connection?.answered(number);
                    _ended(raw!, end, connection: connection);
                    if (request.bodyRefusedWhileReading) {
                      // Written and flushed: the connection may go now.
                      await request.releaseRefusedBody();
                    }
                  }
                } catch (error) {
                  await request.releaseRefusedBody();
                  _writeFailures++;
                  onWriteFailure?.call();
                  _ended(raw!, .writeFailed, connection: connection);
                  logger.warning(
                    'Failed to write response for request ${request.id}: '
                    '${writeFailureText(error)}',
                  );
                  // A response that was not written whole ends its
                  // connection.
                  raw?.response.deadline = Duration.zero;
                }
                // Time to response, without terminate() and deferred work.
                int? answered;
                if (kernel.needsTerminate(request)) {
                  answered = ServeClock.read();
                  await kernel.terminate(request, response);
                }
                if (options.accessLog && logger.writes(.info)) {
                  answered ??= ServeClock.read();
                  final elapsed = (answered - arrived) / 1000;
                  logger.info(
                    '${request.methodText} ${request.path} '
                    '${response.status} '
                    '${elapsed.toStringAsFixed(2)}ms',
                    <String, Object?>{'request_id': request.id},
                  );
                }
              } finally {
                try {
                  if (!bodyDetached && request.bodyRefusedWhileReading) {
                    await request.releaseRefusedBody();
                  }
                } finally {
                  release();
                }
              }
            },
            onUncaughtError: (error, stackTrace) => logger.error(
              'Uncaught asynchronous error in request ${request.id}',
              error: error,
              stackTrace: stackTrace,
            ),
          )
          .catchError((Object error, StackTrace stackTrace) {
            release();
            logger.error(
              'Request scope failed for ${request.id}',
              error: error,
              stackTrace: stackTrace,
            );
          }),
    );
  }
}

/// The database pools the handlers of a worker use, for
/// [HandlerConcurrency.auto] and [ServeOptions.maxQueueDelay].
final class _Pools {
  final Map<Object, PoolUse> _uses = Map<Object, PoolUse>.identity();

  Iterable<PoolUse> get uses => _uses.values;

  Map<Object, int> get waitingByPool => {
    for (final MapEntry(key: pool, value: use) in _uses.entries)
      pool: use.waiting,
  };

  /// The handlers that wait for a connection of any of them: once each,
  /// also when they wait for several.
  int waiting = 0;

  PoolUse of(Object pool, int connections) {
    return _uses[pool] ??= PoolUse(connections);
  }

  /// Forgets the pools nobody uses, every few milliseconds: a worker that
  /// opens and closes them (one per tenant) keeps only those in use. The only
  /// one it has stays.
  void tidy(int nowUs) {
    if (_uses.length > 1) {
      _uses.removeWhere((_, use) => use.isIdle(nowUs));
    }
  }

  /// Forgets them all: no handler is at work.
  void clear() => _uses.clear();
}

/// A handler's turn, in whose zone the handler runs: what it waits for
/// counts until it has answered, once for each pool, however many queries it
/// has going.
///
/// Under [HandlerConcurrency.auto], a handler that has been given
/// [ConcurrencyController.longHandler] connections runs query after query,
/// as an export does. It would keep its turn for long, so it gives it up
/// and goes on without one: the next in line starts, and what it waits for
/// from then on is no reason to hold anyone back.
final class _Turn implements ConnectionWaits {
  _Turn(
    this._pools,
    this._gate, {
    required this._gives,
    required this._refuses,
  });

  final _Pools _pools;

  /// The gate the handler came through; `null` without a limit.
  final HandlerGate? _gate;

  /// Whether a long handler gives up its turn: not under a fixed limit.
  final bool _gives;

  /// Whether a request is refused when its pool stands still
  /// ([ServeOptions.maxQueueDelay]).
  final bool _refuses;

  static int _turns = 0;
  final int _number = _turns++;

  /// One for each pool the handler has asked: one or two, so a list is
  /// looked through sooner than a map.
  final List<_PoolWaits> _waits = [];
  int _open = 0;
  int _given = 0;
  bool _aside = false;
  bool _ended = false;

  @override
  void Function({required bool connected}) begin(Object pool, int connections) {
    if (_ended) {
      // Work the handler left behind holds no turn.
      return _nothing;
    }
    final use = _pools.of(pool, connections);
    if (_refuses && _given + _open == 0) {
      // It would wait behind others for as long as they do, and holds
      // nothing yet. One that was given a connection before goes on: what
      // it did would be for nothing.
      if (use.noneFreeForUs case final us?) {
        use.refused();
        throw PoolExhaustedException('database', Duration(microseconds: us));
      }
    }
    use.asked++;
    final waiting = _waitsOf(use);
    if (!_aside) {
      if (waiting.open++ == 0) {
        use.join();
      }
      if (_open++ == 0) {
        _pools.waiting++;
      }
    }
    var waits = true;
    return ({required connected}) {
      if (!waits) {
        return;
      }
      waits = false;
      if (connected) {
        use.moved();
      }
      if (_ended) {
        return;
      }
      if (connected) {
        use.gave(_number);
      }
      if (_aside) {
        return;
      }
      if (--waiting.open == 0) {
        use.leave();
      }
      if (--_open == 0) {
        _pools.waiting--;
      }
      if (connected &&
          ++_given == ConcurrencyController.longHandler &&
          _gives) {
        _aside = true;
        _forgetWaits();
        _gate?.stepAside();
      }
    };
  }

  _PoolWaits _waitsOf(PoolUse use) {
    for (final waits in _waits) {
      if (identical(waits.use, use)) {
        return waits;
      }
    }
    use.users++;
    final waits = _PoolWaits(use);
    _waits.add(waits);
    return waits;
  }

  /// The handler has answered or thrown. A query it did not wait for, or
  /// one its request timeout cut off, may still wait for a connection.
  void end() {
    _ended = true;
    if (!_aside) {
      _forgetWaits();
    }
    for (final waits in _waits) {
      waits.use.done(_number);
    }
    _gate?.leave(aside: _aside);
  }

  void _forgetWaits() {
    if (_open > 0) {
      _pools.waiting--;
    }
    for (final waits in _waits) {
      if (waits.open > 0) {
        waits.use.leave();
      }
    }
  }

  static void _nothing({required bool connected}) {}
}

/// How many waits of one [_Turn] are open for the pool of [use].
final class _PoolWaits {
  _PoolWaits(this.use);

  final PoolUse use;
  int open = 0;
}

/// The [reason] why the source of a streamed answer broke, other than by its
/// client.
final class _SourceFailure implements Exception {
  const _SourceFailure(this.reason);

  final Object reason;

  @override
  String toString() => '$reason';
}

/// A request body the server takes off the connection and throws away.
final class _DiscardedBody {
  final Completer<void> _arrival = Completer<void>();

  /// Whether all of it has arrived (or the connection failed).
  bool get arrived => _arrival.isCompleted;

  /// Completes when it has.
  Future<void> get arrival => _arrival.future;

  void _end() {
    if (!_arrival.isCompleted) {
      _arrival.complete();
    }
  }
}

/// Whether the permessage-deflate offer of [headers] may be agreed to.
///
/// The offer is read the way the handshake reads it to agree:
/// `headers.value('sec-websocket-extensions')`, then
/// `HeaderValue.parse(value, valueSeparator: ',')`, whose first value
/// must be `permessage-deflate` for compression to be agreed to at all,
/// and whose parameters give the window sizes. Each window size named
/// there must be one RFC 7692 §7.1.2 allows: a decimal 8 to 15 without a
/// leading zero (`client_max_window_bits` may also come without a value).
///
/// A value holding a quote or a backslash is not agreed to whatever it
/// says: clients do not quote these parameters, and no two readers can
/// then disagree on what it names. Otherwise compression is not agreed to
/// for the handshake, and the connection goes on without it.
bool _deflateOfferAcceptable(HttpHeaders headers) {
  final String? value;
  try {
    value = headers.value('sec-websocket-extensions');
  } on Object {
    // Given more than once: the upgrade itself refuses that (400).
    return false;
  }
  if (value == null) {
    return true;
  }
  if (value.contains('"') || value.contains(r'\')) {
    return false;
  }
  final HeaderValue offer;
  try {
    offer = HeaderValue.parse(value, valueSeparator: ',');
  } on Object {
    // A value that does not parse is never agreed to (the handshake's own
    // reading refuses it too), and never an error here.
    return false;
  }
  if (offer.value != 'permessage-deflate') {
    // Nothing the handshake would agree to.
    return true;
  }
  final window = RegExp(r'^(?:[89]|1[0-5])$');
  for (final name in const [
    'server_max_window_bits',
    'client_max_window_bits',
  ]) {
    if (!offer.parameters.containsKey(name)) {
      continue;
    }
    final bits = offer.parameters[name];
    if (bits == null) {
      if (name == 'client_max_window_bits') {
        continue;
      }
      return false;
    }
    if (!window.hasMatch(bits)) {
      return false;
    }
  }
  return true;
}

/// What a request asks of the WebSocket protocol ([ServerEngine]).
enum _UpgradeAsk {
  /// Not an upgrade.
  none,

  /// A WebSocket handshake.
  upgrade,

  /// A handshake whose headers do not read as one.
  malformed,
}
