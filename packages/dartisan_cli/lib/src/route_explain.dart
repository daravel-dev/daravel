import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';

import '../dartisan_cli.dart';
import 'runner_environment.dart';

/// `dartisan route:explain <METHOD> <path>`: why a request matches a
/// route, misses (`404`, `405`) or runs the middleware it runs, from the
/// application's own router and kernel (`HttpKernel.explain`), without
/// starting a server or looking up bound models. Application boot and
/// typed key parsers may run queries. Exit code 0 when a route answers,
/// 1 otherwise (the fallback route answering too), and 2 when the
/// application did not boot or failed while it explained: no report is
/// written then, so a file `--output` names is an older one.
final class RouteExplainCommand extends DaravelCommand {
  /// The `dartisan route:explain` command.
  RouteExplainCommand(super.createApp) {
    argParser
      ..addOption(
        'host',
        help:
            'The request host, for domain routes (default: the host of '
            'the URL given, else of APP_URL).',
      )
      ..addFlag('json', negatable: false, help: 'Output JSON.')
      ..addOption(
        'output',
        valueHelp: 'path',
        help:
            'Write the report to this file instead of stdout. With --json, '
            'stdout keeps no application output of its own, but output '
            'that detached tasks of the application write during boot can '
            'reach it: give --output when a tool reads the report.',
      );
  }

  @override
  String get name => 'route:explain';

  @override
  String get description =>
      'Explain how a request is routed: the route, its parameters, '
      'bindings and middleware, or why it misses.';

  @override
  String get invocation => 'dartisan route:explain <METHOD> <path> [options]';

  @override
  Future<int> run() async {
    final r = argResults!;
    if (r.rest.length != 2) {
      usageException('Give a method and a path: route:explain GET /posts/1.');
    }
    final method = r.rest[0].toUpperCase();
    final target = r.rest[1];
    // A leading // belongs to the request path, even before a host name.
    final relative = target.startsWith('/') ? target : '/$target';
    final url = Uri.tryParse(target);
    final isUrl = url != null && url.hasScheme && url.host.isNotEmpty;
    final path = isUrl
        ? (url.path.isEmpty ? '/' : url.path)
        : Uri.tryParse('http://localhost$relative')?.path;
    if (path == null) {
      usageException('Not a path: $target.');
    }
    final asJson = r['json'] as bool;
    final file = r['output'] as String?;
    if (file != null && file.isEmpty) {
      usageException('--output needs the path of a file.');
    }
    final report = StringBuffer();
    Future<int> explain() => withApp((app) {
      final option = r['host'] as String?;
      final appHost = Uri.tryParse(app.router.baseUrl)?.host;
      final (host, hostFrom) = option != null && option.isNotEmpty
          ? (option, '--host')
          : isUrl
          ? (url.host, 'the URL')
          : appHost != null && appHost.isNotEmpty
          ? (appHost, 'APP_URL')
          : (null, null);
      final explained = app.kernel.explain(method, path, host: host);
      if (asJson) {
        final json = explained.toJson();
        (json['request']! as Map<String, Object?>)['hostFrom'] = hostFrom;
        report.writeln(const JsonEncoder.withIndent('  ').convert(json));
      } else {
        report.write(renderRouteExplanation(explained, hostFrom: hostFrom));
      }
      return explained.isMatch ? 0 : 1;
    });

    final int code;
    try {
      if (asJson) {
        // Keep stdout for the document, including during boot and shutdown;
        // with --output too, so that --json means the same with a file.
        // Detached work forks from the root zone and is not redirected:
        // --output is the file that holds the report alone.
        final diagnostics = stderr;
        code = await IOOverrides.runZoned(
          () => runZoned(
            explain,
            zoneSpecification: ZoneSpecification(
              print: (_, _, _, line) => diagnostics.writeln(line),
            ),
          ),
          stdout: () => diagnostics,
        );
      } else {
        code = await explain();
      }
    } on Object catch (error, stackTrace) {
      // Not the 1 the runner gives an error, which is a miss here.
      stderr.writeln(
        commandFailureReport(
              error,
              stackTrace,
              r.arguments,
              environment: runnerEnvironment(runner),
            ) ??
            'Error: $error\n$stackTrace',
      );
      return 2;
    }
    if (report.isEmpty) {
      // withApp logged the error and returned 1: it does when work that the
      // application tracks was still running at SHUTDOWN_TIMEOUT.
      return 2;
    }
    if (file != null) {
      await File(file).writeAsString(report.toString());
    } else {
      stdout.write(report);
    }
    return code;
  }
}

/// [explained] as `dartisan route:explain` prints it; [hostFrom] says
/// where the host was taken from (`--host`, `the URL`, `APP_URL`).
String renderRouteExplanation(RouteExplanation explained, {String? hostFrom}) {
  final host = explained.host;
  final out = StringBuffer()
    ..writeln(
      '${explained.method} ${explained.path}'
      '${host == null ? ' (no host)' : ' (host $host${hostFrom == null ? '' : ', from $hostFrom'})'}',
    );
  final route = explained.route;
  switch (explained.outcome) {
    case RouteOutcome.matched:
      out.writeln('Matched ${route!.routeName ?? 'an unnamed route'}.');
    case RouteOutcome.fallback:
      out.writeln(
        'No route matches: answered by the fallback route '
        '(exit code 1, as for a miss).',
      );
    case RouteOutcome.automaticOptions:
      out.writeln(
        '200: no OPTIONS route; the kernel answers with '
        'Allow: ${explained.allowedMethods.join(', ')}.',
      );
    case RouteOutcome.methodNotAllowed:
      out.writeln(
        '405 Method Not Allowed: the path answers '
        '${explained.allowedMethods.join(', ')}.',
      );
    case RouteOutcome.notFound:
      out.writeln('404 Not Found: no route answers the path.');
    case RouteOutcome.upstream:
      out.writeln(
        'No route matches: withUpstream forwards the request to the '
        'upstream application.',
      );
  }
  if (route != null) {
    out
      ..writeln()
      ..writeln('Route')
      ..writeln('  Name     ${route.routeName ?? '(none)'}')
      ..writeln('  Methods  ${route.methods.join('|')}')
      ..writeln('  URI      ${route.path}')
      ..writeln('  Action   ${RouteExplanation.actionOf(route)}')
      ..writeln('  Domain   ${route.domainPattern?.source ?? '(any)'}');
  }
  if (explained.parameterDetails.isNotEmpty) {
    out
      ..writeln()
      ..writeln('Parameters');
    for (final p in explained.parameterDetails) {
      final from = switch (p.source) {
        RouteParameterSource.path => '',
        RouteParameterSource.host => ', from the host',
        RouteParameterSource.defaultValue => ', the default value',
      };
      final constraint = p.constraint == null
          ? 'no constraint evaluated'
          : 'matches ${p.constraint}'
                '${p.constraintFromPattern ? ' (Router.pattern)' : ''}';
      out.writeln('  ${p.name} = ${p.value}  ($constraint$from)');
    }
  }
  if (explained.bindings.isNotEmpty) {
    out
      ..writeln()
      ..writeln('Bindings (no model lookups)');
    for (final b in explained.bindings) {
      final model = b.model;
      if (model == null) {
        out.writeln(
          '  ${b.parameter} = ${b.value}  -> Router.bind resolver'
          '${b.orFail ? ', 404 when it returns null' : ''}',
        );
        continue;
      }
      final whenMissing = b.missingHandler
          ? "the route's missing() handler answers"
          : '404';
      final outcome = b.refused
          ? ': invalid key, binding stops here, $whenMissing'
          : b.missingHandler
          ? ', missing() handles a missing model'
          : '';
      final scope = switch (b.scoped) {
        true => ', scoped to the model before it',
        false => '',
        null => ', scope depends on the preceding resolver',
      };
      out.writeln(
        '  ${b.parameter} = ${b.value}  -> ${model.morphClass} by ${b.column}'
        '$scope'
        '${b.withTrashed ? ', soft deleted included' : ''}'
        '$outcome',
      );
    }
  }
  final running = [
    for (final m in explained.middleware)
      if (m.status == MiddlewareStatus.runs) m,
  ];
  final left = [
    for (final m in explained.middleware)
      if (m.status != MiddlewareStatus.runs) m,
  ];
  out
    ..writeln()
    ..writeln('Middleware, in the order they run');
  if (running.isEmpty) {
    out.writeln('  (none)');
  }
  final width = explained.middleware.fold(
    0,
    (width, m) => m.label.length > width ? m.label.length : width,
  );
  for (final (i, m) in running.indexed) {
    out.writeln(
      '  ${'${i + 1}.'.padRight(4)}${m.label.padRight(width)}  ${_origin(m)}',
    );
  }
  if (left.isNotEmpty) {
    out
      ..writeln()
      ..writeln('Named but not run');
    for (final m in left) {
      final why = switch (m.status) {
        MiddlewareStatus.excluded => 'left out by withoutMiddleware',
        MiddlewareStatus.unreachable => 'unreachable after a refused binding',
        MiddlewareStatus.duplicate => 'already named above',
        MiddlewareStatus.runs => throw StateError('Unexpected running layer'),
      };
      out.writeln('  - ${m.label.padRight(width)}  ${_origin(m)}, $why');
    }
  }
  if (explained.candidates.isNotEmpty) {
    out
      ..writeln()
      ..writeln('Routes of this path that did not answer');
    for (final c in explained.candidates) {
      final candidate = c.route;
      final reason = switch (c.rejection) {
        RouteRejection.method =>
          'answers ${candidate.methods.join(', ')}, not ${explained.method}',
        RouteRejection.constraint =>
          '${c.parameter} = "${c.value}" does not match ${c.pattern}',
        RouteRejection.domain =>
          'domain ${candidate.domainPattern!.source} does not match '
              '${explained.host == null ? 'a request without a host' : 'the host ${explained.host}'}',
      };
      out.writeln(
        '  ${candidate.methods.join('|')} ${candidate.path}'
        '${candidate.routeName == null ? '' : ' (${candidate.routeName})'}: '
        '$reason',
      );
    }
  }
  if (!explained.isMatch) {
    out
      ..writeln()
      ..writeln(switch ((
        explained.fallbackRegistered,
        explained.outcome == RouteOutcome.fallback,
      )) {
        (false, _) => 'No fallback route.',
        (true, true) => 'The fallback route answers it.',
        (true, false) => 'The fallback route answers GET and HEAD only.',
      });
  }
  return out.toString();
}

String _origin(MiddlewareExplanation m) {
  final group = m.group == null ? '' : " (middleware group '${m.group}')";
  return switch (m.origin) {
    MiddlewareOrigin.global => 'global',
    MiddlewareOrigin.group => 'router group$group',
    MiddlewareOrigin.route => 'route$group',
    MiddlewareOrigin.bindings => 'route model bindings',
  };
}
