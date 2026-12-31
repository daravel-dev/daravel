import 'dart:io';

import 'package:daravel_lints/daravel_lints.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// Module dependency rules for `lib/src/<module>` (BLUEPRINT_V2 ADR-011).
///
/// The map records every edge that exists by design. A new cross-module
/// import fails this test until it is added here deliberately, which keeps
/// accidental coupling (and new cycles) visible in review.
const Map<String, Set<String>> allowedDependencies = {
  'foundation': {},
  // Plain schema documents: nothing else.
  'json_schema': {},
  'concurrency': {'foundation', 'http', 'logging'},
  'process': {'foundation'},
  'logging': {'foundation'},
  'storage': {'foundation'},
  // Ships SQLite's write-ahead log to a disk (Blueprint #30).
  'replication': {'foundation', 'storage'},
  'view': {'foundation', 'http'},
  'translation': {'foundation', 'http'},
  'features': {'foundation', 'database', 'auth', 'http'},
  'mail': {'foundation', 'logging', 'queue'},
  'notifications': {'foundation', 'mail', 'database', 'queue', 'broadcasting'},
  'broadcasting': {
    'json_schema',
    'foundation',
    'auth',
    'database',
    'http',
    'logging',
    'server',
  },
  'routing': {'foundation', 'http', 'validation', 'database', 'support'},
  // A date rule logs a parameter it cannot read (#706).
  'validation': {'foundation', 'http', 'database', 'logging'},
  'database': {'foundation', 'http', 'logging'},
  'http': {
    'foundation',
    'logging',
    'routing',
    'server',
    'support',
    'validation',
    'database',
    'storage',
    // gzip of a large body on a worker isolate (#165). Concurrency reads
    // the scope's Request back: a cycle on purpose, as `auth` hashing.
    'concurrency',
  },
  // Password hashing runs on a bounded compute pool (#163).
  // A key set that cannot be fetched is logged (RS256, #452).
  'auth': {'foundation', 'http', 'database', 'concurrency', 'logging'},
  // The supervisor ends a killed worker's database sessions (#207).
  'server': {
    'foundation',
    'http',
    'cache',
    'logging',
    'observability',
    'database',
  },
  // A lock file that the file store cannot use is logged.
  'cache': {'foundation', 'database', 'server', 'logging'},
  'events': {'foundation', 'queue'},
  'queue': {
    'foundation',
    'cache',
    'database',
    'events',
    'http',
    'logging',
    'server',
  },
  'schedule': {'foundation', 'cache', 'events', 'logging', 'queue', 'server'},
  'observability': {
    'foundation',
    'cache',
    'database',
    'http',
    'logging',
    'server',
  },
  'support': {
    'foundation',
    'auth',
    'cache',
    'database',
    'events',
    'logging',
    'mail',
    'notifications',
    'queue',
    'server',
    'broadcasting',
    'storage',
    // Storage.download and Storage.response answer with a Response.
    'http',
  },
};

/// The composition root may import every module.
const String compositionRoot = 'foundation/application.dart';

final String _src = p.join(Directory.current.path, 'lib', 'src');

Iterable<File> _dartFiles(String dir) =>
    Directory(dir)
        .listSync(recursive: true)
        .whereType<File>()
        .where((f) => f.path.endsWith('.dart'));

String _module(String file) => p.split(p.relative(file, from: _src)).first;

/// Every Dart file under the `test/` of a package or an application of the
/// workspace, with its path from the root.
Iterable<(String, File)> _testFiles() sync* {
  final root = p.normalize(p.join(Directory.current.path, '..', '..'));
  for (final group in ['packages', 'apps']) {
    final dir = Directory(p.join(root, group));
    if (!dir.existsSync()) {
      continue;
    }
    for (final package in dir.listSync().whereType<Directory>()) {
      final tests = Directory(p.join(package.path, 'test'));
      if (tests.existsSync()) {
        for (final file in _dartFiles(tests.path)) {
          yield (p.relative(file.path, from: root), file);
        }
      }
    }
  }
}

/// The library files of every package with their path under `packages`,
/// comment lines left empty.
Iterable<(String, String)> _packageSources() sync* {
  final root = p.normalize(p.join(Directory.current.path, '..'));
  for (final package in Directory(root).listSync().whereType<Directory>()) {
    final lib = p.join(package.path, 'lib');
    if (!Directory(lib).existsSync()) {
      continue;
    }
    for (final file in _dartFiles(lib)) {
      yield (
        p.relative(file.path, from: root).replaceAll(r'\', '/'),
        [
          for (final line in file.readAsLinesSync())
            line.trimLeft().startsWith('//') ? '' : line,
        ].join('\n'),
      );
    }
  }
}

void main() {
  test('no test sets the working directory: dart test runs the files of a '
      'package as isolates of one process', () {
    // `IOOverrides.runZoned(getCurrentDirectory: ...)` moves it for one
    // zone; assigning it moves it for every test file running beside.
    final assigns = RegExp(r'Directory\.current\s*=(?!=)');
    final offenders = <String>[];
    for (final (path, file) in _testFiles()) {
      final lines = file.readAsLinesSync();
      for (var i = 0; i < lines.length; i++) {
        final line = lines[i].trimLeft();
        if (!line.startsWith('//') && assigns.hasMatch(line)) {
          offenders.add('$path:${i + 1}');
        }
      }
    }
    expect(offenders, isEmpty);
  });

  test('no test starts a script of the workspace with dart run: it would '
      'take the SQLite library from the tests beside it (#1002)', () {
    // `dart run` copies the native libraries to a directory of its own,
    // points the workspace's one `.dart_tool/native_assets.yaml` at it, and
    // deletes it when it ends: every process started after that fails to
    // load SQLite. `dart <script>` and `runDartScript` only read the file,
    // which names the copy that `dart test` keeps while the suite runs. A
    // project made by a test has a file of its own; those tests start
    // `dartExecutable()`.
    final runs = RegExp(
      r'Platform\.resolvedExecutable,\s*(?:const\s*)?(?:<String>)?'
      r'''\[\s*['"](?:run|test)['"]''',
    );
    expect([
      for (final (path, file) in _testFiles())
        // Comment lines are left out, their numbers kept.
        if ([
              for (final line in file.readAsLinesSync())
                line.trimLeft().startsWith('//') ? '' : line,
            ].join('\n')
            case final text)
          for (final match in runs.allMatches(text))
            '$path:${'\n'.allMatches(text.substring(0, match.end)).length + 1}',
    ], isEmpty);
  });

  test('module imports follow the allowed dependency graph', () {
    final violations = <String>[];
    final imports = RegExp(r'''^import '([^']+)';''', multiLine: true);
    for (final file in _dartFiles(_src)) {
      final relative = p.relative(file.path, from: _src).replaceAll(r'\', '/');
      if (relative == compositionRoot) {
        continue;
      }
      final from = _module(file.path);
      expect(
        allowedDependencies,
        contains(from),
        reason: 'Unknown module $from',
      );
      for (final match in imports.allMatches(file.readAsStringSync())) {
        final uri = match.group(1)!;
        if (uri.startsWith('package:') || uri.startsWith('dart:')) {
          continue;
        }
        final target = p.normalize(p.join(p.dirname(file.path), uri));
        final to = _module(target);
        if (to != from && !allowedDependencies[from]!.contains(to)) {
          violations.add('$relative imports $to ($uri)');
        }
      }
    }
    expect(violations, isEmpty, reason: violations.join('\n'));
  });

  // An AOT program holds what can be reached, run or not, and unpacks it into
  // the memory of each server when it starts. The registry of pointycastle
  // names every algorithm it has, and its curves and signers all reach it.
  test('the core takes no package that holds every algorithm', () {
    for (final file in _dartFiles(_src)) {
      expect(
        file.readAsStringSync(),
        isNot(contains("'package:pointycastle/")),
        reason: file.path,
      );
    }
  });

  test('the core never depends on testing or CLI packages', () {
    final forbidden = RegExp(
      r'''package:(daravel_test|dartisan_cli|test|daravel_lints)/''',
    );
    for (final file in _dartFiles(_src)) {
      expect(
        forbidden.hasMatch(file.readAsStringSync()),
        isFalse,
        reason: '${file.path} imports a dev-only package',
      );
    }
  });

  test('no reflection, no print, no mutable globals in lib/src', () {
    final issues = <LintIssue>[];
    for (final file in _dartFiles(_src)) {
      issues.addAll(
        lintSource(
          file.readAsStringSync(),
          p.relative(file.path, from: Directory.current.path),
          rules: const [NoDartMirrors(), NoPrintInApp()],
        ),
      );
      final source = file.readAsStringSync();
      final topLevelVar = RegExp(
        r'^(?:var|late var|[A-Z][\w<>?, ]*\s+[a-z_]\w*\s*=)',
        multiLine: true,
      );
      for (final match in topLevelVar.allMatches(source)) {
        final line = source.substring(0, match.start).split('\n').length;
        final text = source.split('\n')[line - 1];
        if (!text.startsWith('final') && !text.startsWith('const')) {
          fail('${file.path}:$line mutable top-level variable: $text');
        }
      }
    }
    expect(issues, isEmpty, reason: issues.join('\n'));
  });

  test('a Future or Completer kept in a field is one of the known ones', () {
    // A future kept in a field and awaited by another request, job or
    // connection must not be one that can fail: each runs in an error
    // zone of its own, and a failure does not cross into another (the
    // waiter hangs). Share a result with SharedResult; a field that is
    // safe (one zone, one owner) is added to _knownFutureFields with why.
    final field = RegExp(
      r'^  (?:static )?(?:final |late |late final )?'
      r'(?:Future<|Completer<|(?:Map|Expando|Set|List)<[^;=]*(?:Future|Completer)<)'
      r'[^;(]*>\??\s+(_?[a-zA-Z0-9_]+)\s*(?:;|=(?!>))',
      multiLine: true,
    );
    final found = <String>{};
    for (final file in _dartFiles(_src)) {
      final path = p.relative(file.path, from: _src).replaceAll(r'\', '/');
      for (final match in field.allMatches(file.readAsStringSync())) {
        found.add('$path:${match.group(1)}');
      }
    }
    final unknown = found.difference(_knownFutureFields.keys.toSet());
    final gone = _knownFutureFields.keys.toSet().difference(found);
    expect(unknown, isEmpty, reason: 'new Future or Completer fields');
    expect(gone, isEmpty, reason: 'listed but no longer there');
  });

  test('the main library of a package does not reach the CLI, which a server '
      'would be compiled with', () {
    final sources = {for (final (path, text) in _packageSources()) path: text};
    final uris = RegExp(
      r'''^(?:import|export)\s+'(?!dart:)([^']+)'''
      "'",
      multiLine: true,
    );
    // `package:name/x.dart` and `x.dart` beside [from] as a path of [sources].
    String pathOf(String uri, String from) => uri.startsWith('package:')
        ? uri.substring('package:'.length).replaceFirst('/', '/lib/')
        : p.url.normalize(p.url.join(p.url.dirname(from), uri));

    final offenders = <String>[];
    for (final path in sources.keys) {
      final name = path.split('/').first;
      // Tests of commands, and what the CLI serves itself.
      if (path != '$name/lib/$name.dart' ||
          const {'dartisan_cli', 'daravel_test'}.contains(name)) {
        continue;
      }
      final cameFrom = <String, String>{path: ''};
      final open = [path];
      while (open.isNotEmpty) {
        final from = open.removeLast();
        for (final match in uris.allMatches(sources[from] ?? '')) {
          final to = pathOf(match.group(1)!, from);
          if (to.startsWith('dartisan_cli/')) {
            offenders.add('$name: $from');
          } else if (!cameFrom.containsKey(to)) {
            cameFrom[to] = from;
            open.add(to);
          }
        }
      }
    }
    expect(offenders, isEmpty);
  });

  test('no package lists a folder with Directory.list(): an isolate that '
      'ends meanwhile takes the process with it', () {
    // listDirectory (foundation/directory_listing.dart) gives the same
    // stream, and listSync is safe too.
    final lists = RegExp(
      r'([\w)\]]+)\s*\.list\(\s*(?:\)|recursive:|followLinks:)',
    );
    // The validation rule.
    const others = {'Rules', '_chain'};
    final offenders = <String>[];
    for (final (path, text) in _packageSources()) {
      if (path == 'daravel/lib/src/foundation/directory_listing.dart' ||
          // The guide, which tells of it.
          path.startsWith('dartisan_cli/lib/src/guide_pages/')) {
        continue;
      }
      for (final match in lists.allMatches(text)) {
        if (!others.contains(match.group(1))) {
          final line = '\n'.allMatches(text.substring(0, match.end)).length + 1;
          offenders.add('$path:$line');
        }
      }
    }
    expect(offenders, isEmpty);
  });

  test('an isolate that a package starts lists folders safely, or is known '
      'to list none', () {
    // One that can be killed runs code of the application: the first thing
    // it does is SafeDirectories.install().
    const listsNone = {
      'daravel/lib/src/database/postgres/pg_login.dart': 'hashes a password',
      'daravel/lib/src/database/sqlite_driver.dart': 'a timer',
      'daravel/lib/src/foundation/start_stop.dart': 'hears a signal',
      'daravel/lib/src/server/exit_backstop.dart': 'counts to the exit',
      // The command line, which kills none of them.
      'dartisan_cli/lib/src/stress.dart': 'sends requests',
    };
    const entries = {
      'daravel/lib/src/concurrency/compute_pool.dart':
          'daravel/lib/src/concurrency/compute_pool.dart',
      'daravel/lib/src/foundation/embedded_workers.dart':
          'daravel/lib/src/foundation/embedded_workers.dart',
      'daravel/lib/src/server/supervisor.dart':
          'daravel/lib/src/server/supervisor.dart',
      'daravel_horizon/lib/src/master.dart':
          'daravel_horizon/lib/src/worker_isolate.dart',
    };
    final starts = RegExp(r'\bIsolate\.(?:spawn|spawnUri|run)\b[<(]');
    final found = <String>{};
    for (final (path, text) in _packageSources()) {
      if (starts.hasMatch(text)) {
        found.add(path);
      }
    }
    expect(found, {...listsNone.keys, ...entries.keys});
    for (final entry in entries.values) {
      expect(
        File(p.join('..', entry)).readAsStringSync(),
        matches(RegExp(r'\) (?:async )?\{\s+SafeDirectories\.install\(\);')),
        reason: entry,
      );
    }
  });

  test('periodic timers and stream listeners are detached or known', () {
    // A Timer.periodic or a listen() started lazily from a request lives on
    // in that request's zone (its scope, log context, cancellation token;
    // Review #149). Each must sit inside runDetached (or Zone.root.run), or
    // be listed in _knownLongLived with how many there are and why.
    final site = RegExp(r'Timer\.periodic\(|\.listen\(');
    // A one-shot Timer whose callback calls the method around it again is
    // a periodic timer too (`void beat() { Timer(d, () { ...; beat(); }) }`).
    final oneShot = RegExp(r'(?<![.\w])Timer\(');
    final method = RegExp(
      r'^\s+(?:[\w<>?]+\s+)?(\w+)\([^)]*\)\s*(?:async\s*)?\{',
    );
    bool recurs(List<String> lines, int at) {
      for (var i = at; i >= 0 && i > at - 15; i--) {
        final name = method.firstMatch(lines[i])?.group(1);
        if (name != null) {
          final after = lines.sublist(at + 1, (at + 15).clamp(0, lines.length));
          return after.any((l) => l.contains('$name();'));
        }
      }
      return false;
    }

    final counts = <String, int>{};
    for (final file in _dartFiles(_src)) {
      final path = p.relative(file.path, from: _src).replaceAll(r'\', '/');
      final lines = file.readAsLinesSync();
      for (var i = 0; i < lines.length; i++) {
        final line = lines[i].trimLeft();
        if (line.startsWith('//')) {
          continue;
        }
        if (!site.hasMatch(line) &&
            !(oneShot.hasMatch(line) && recurs(lines, i))) {
          continue;
        }
        final before = lines.sublist(i < 4 ? 0 : i - 4, i + 1).join('\n');
        if (before.contains('runDetached') ||
            before.contains('Zone.root.run')) {
          continue;
        }
        counts[path] = (counts[path] ?? 0) + 1;
      }
    }
    final listed = {
      for (final MapEntry(:key, :value) in _knownLongLived.entries)
        key: value.$1,
    };
    expect(
      counts,
      listed,
      reason:
          'a new (or removed) periodic timer or listen(): detach it, or '
          'list it in _knownLongLived with why it is safe',
    );
  });

  test('validation reads a path in input_path.dart, and nowhere else', () {
    // Where an attribute is in the input is an InputPath, made once
    // (validation/input_path.dart). Code that splits a dotted string
    // again, looks for its dots or parses a part of it as a number reads a
    // path a second time, and can read it another way than the first.
    // Every such call in validation/ outside that file is counted in
    // _knownDotReaders with what it reads. The numbers only go down: a new
    // one is a path read twice (build an InputPath or a PathPattern), and
    // one that is gone comes off the list.
    //
    // Each file is read with its comment lines left out and its
    // whitespace collapsed, so a call is seen across lines. A dot is
    // `'.'`, `"."`, `r'.'`, `RegExp(r'\.')` (or `'\\.'`), or a constant
    // that holds one. What the scan cannot see: a dot made otherwise (a
    // character code, `RegExp('[.]')`, a string built at run time), a dot
    // passed in from another file, `contains('.')`, `replaceAll('.', ...)`,
    // `codeUnitAt` compared with 0x2E, `double.parse`, and a call after
    // code on the same line as a `//` comment that the line ends with.
    String dot(Set<String> constants) => [
      r'''r?(['"])\.\1''',
      r'''RegExp\( ?r?(['"])\\{1,2}\.\2 ?,? ?\)''',
      for (final name in constants) '\\b${RegExp.escape(name)}\\b',
    ].join('|');
    final constants = RegExp(
      r'''\b(?:const|final) (?:String )?([A-Za-z_$][\w$]*) = r?(['"])\.\2 ?;''',
    );
    final counts = <String, int>{};
    for (final file in _dartFiles(p.join(_src, 'validation'))) {
      final path = p
          .relative(file.path, from: p.join(_src, 'validation'))
          .replaceAll(r'\', '/');
      if (path == 'input_path.dart') {
        continue;
      }
      final source = [
        for (final line in file.readAsLinesSync())
          if (!line.trimLeft().startsWith('//')) line,
      ].join(' ').replaceAll(RegExp(r'\s+'), ' ');
      final dots = dot({
        for (final match in constants.allMatches(source)) match[1]!,
      });
      final readers = {
        'split on dots': RegExp('\\.split\\( ?(?:$dots) ?,? ?\\)'),
        'int.tryParse': RegExp(r'\bint\.tryParse\('),
        'int.parse': RegExp(r'\bint\.parse\('),
        'num.tryParse': RegExp(r'\bnum\.tryParse\('),
        'num.parse': RegExp(r'\bnum\.parse\('),
        'indexOf a dot': RegExp('[iI]ndexOf\\( ?(?:$dots)'),
      };
      for (final MapEntry(key: what, value: call) in readers.entries) {
        final found = call.allMatches(source).length;
        if (found > 0) {
          counts['$path: $what'] = found;
        }
      }
    }
    expect(
      counts,
      {
        for (final MapEntry(:key, :value) in _knownDotReaders.entries)
          key: value.$1,
      },
      reason:
          'a dotted string is split, searched for dots or parsed as a '
          'number in validation/ where it was not (or no longer is): a '
          'path belongs in input_path.dart; anything else is listed in '
          '_knownDotReaders with what it reads',
    );
  });
}

/// The calls in `lib/src/validation` outside `input_path.dart` that split
/// a string on dots, look for a dot or parse text as an integer or a
/// number, per file and kind: how many, and what they read (see the test
/// above). None of them reads an attribute or a rule key, except where it
/// says so.
const Map<String, (int, String)> _knownDotReaders = {
  'dns.dart: split on dots': (2, 'the labels of a host name'),
  'dns_wire.dart: split on dots': (1, 'the labels of a host name'),
  'rules.dart: split on dots': (
    1,
    '`schema.table`, the table of `unique` and `exists` (_table)',
  ),
  'rules.dart: int.tryParse': (
    2,
    'values, not parts of a path: the id that `unique` ignores, the '
        'denominator of a `dimensions` ratio',
  ),
  'rules.dart: int.parse': (
    4,
    'the fields of a date that `DateTime.tryParse` read, and its year, the '
        'exponent of a decimal string the decimal pattern matched, the count '
        'of a relative date of `after` (`+1 day`)',
  ),
  'rules.dart: num.tryParse': (
    1,
    'a rule parameter: a `dimensions` constraint',
  ),
  'rule_parser.dart: int.parse': (1, 'an integer parameter of the DSL'),
  'rule_parser.dart: num.parse': (1, 'a number parameter of the DSL'),
  'php_compare.dart: int.tryParse': (1, 'a numeric string as its number'),
  'php_compare.dart: int.parse': (
    1,
    'the exponent of a double written as an exponential',
  ),
  'php_date_format.dart: int.parse': (
    2,
    'the hours and minutes of a time zone offset',
  ),
  'php_date_format.dart: int.tryParse': (1, 'the digits of a date'),
  'php_email_filter.dart: int.parse': (
    1,
    'an octet of an IPv4 address literal',
  ),
  'php_url.dart: int.parse': (2, 'the port of a URL'),
  'key_pattern.dart: indexOf a dot': (
    1,
    'KeyPattern.matches finds the parts of a dotted key: the empty one, of an '
        'input without anything in it, and those the tests ask about',
  ),
};

/// The periodic timers and `listen()` calls of lib/src outside runDetached,
/// per file: how many, and why each is safe where it is (see the test
/// above).
const Map<String, (int, String)> _knownLongLived = {
  'broadcasting/cluster.dart': (
    1,
    'the relay loop\'s notifications; the loop starts detached',
  ),
  'broadcasting/pusher_server.dart': (
    2,
    'per WebSocket connection: what its client sends, and the messages of '
        'each channel it subscribes to',
  ),
  'concurrency/kept_timer.dart': (
    1,
    'at the entry of an isolate, where no request runs',
  ),
  'database/advisory_lock.dart': (
    1,
    'keeps the session of one lock alive while its holder works (the '
        'migrator, in a command); cancelled when it is released',
  ),
  'database/database_manager.dart': (1, 'NotifyingDriver.listen, a call'),
  'database/postgres/pg_connection.dart': (
    2,
    'the socket of a connection and that of a cancel; both open in the root '
        'zone',
  ),
  'database/postgres/pg_transport.dart': (
    1,
    'the answer to an SSLRequest, for as long as the socket opens',
  ),
  'database/postgres_driver.dart': (
    1,
    'LISTEN for its caller: the detached relay loop, or a worker loop',
  ),
  'foundation/application.dart': (
    3,
    'coordinator.listen() at boot; a streamed body read by '
        'Application.handle, in its request zone until the body ends; '
        'the APP_DEBUG query log listener, a function added '
        'when the DatabaseManager is made (no stream, no zone kept)',
  ),
  'foundation/embedded_workers.dart': (4, 'embedded workers, at boot'),
  'foundation/lock_extensions.dart': (
    1,
    'extends the lock of one computation of the cache or one idempotent '
        'request, in the zone that runs it; cancelled when it ends or the '
        'application shuts down',
  ),
  'foundation/start_stop.dart': (
    2,
    'the signals while a server starts, before it serves, cancelled then; '
        'and SIGTERM in an isolate of its own, until the process ends',
  ),
  'http/buffered_web_socket.dart': (
    4,
    'per WebSocket connection: the application\'s listen, the server\'s '
        'read for a handler that returned without listening, or an empty '
        'stream for a listen after that read ended; and the stream the '
        'application adds, cancelled when the socket closes',
  ),
  'http/websocket_guard.dart': (
    3,
    'per WebSocket connection: the TCP socket read, and what the '
        'WebSocket reads and writes through the guard',
  ),
  'http/client.dart': (2, 'per response body, read or written to a sink'),
  'http/graceful_server_socket.dart': (1, 'the server socket, at start'),
  'http/multipart.dart': (2, 'per request body'),
  'http/request_framing.dart': (
    2,
    'per connection: dart:io reads it through the framing check; per '
        'response held in memory: its head, kept until its body comes',
  ),
  'http/realtime.dart': (
    2,
    'per SSE response: its events and its keep-alive (beat), which end '
        'with the response',
  ),
  'http/request.dart': (
    2,
    'per request body read, whole or as a stream; one refused while reading '
        'is left to the server, which answers and closes the connection',
  ),
  'http/response.dart': (
    1,
    'the streamed body of a status without one (1xx, 204, 304), '
        'listened to only to be cancelled at once, in the request',
  ),
  'http/server_engine.dart': (
    8,
    'the engine at start (lag sampler, sockets, signals), per connection, '
        'and per SSE response whose client was cut off as slow, until its '
        'last write ends',
  ),
  'http/transport_handshake.dart': (
    1,
    'the empty body of a WebSocket handshake, never listened to',
  ),
  'mail/smtp.dart': (1, 'per SMTP connection, closed after the send'),
  'observability/live_doctor.dart': (
    2,
    'the event loop lag sampler and the report publisher of doctor --live, '
        'started once the server listens (Application.startLiveDoctor)',
  ),
  'observability/metrics.dart': (1, 'the metrics publisher, at boot'),
  'process/process.dart': (
    1,
    'the output of one command, for the caller that waits for it; both '
        'reads are cancelled when it returns',
  ),
  'queue/drivers.dart': (1, 'LISTEN of the worker loop that waits'),
  'queue/queue_manager.dart': (
    1,
    'touches one reserved job, in its zone, cancelled when it ends',
  ),
  'replication/replicator.dart': (1, 'the replication loop of its command'),
  'server/broadcast.dart': (1, 'per WebSocket connection (serve)'),
  'server/coordinator.dart': (
    2,
    'the coordinator and its lag probe (_probeLag), created at boot; the '
        "channels' timeout sweep is a timer of the root zone",
  ),
  'server/memory_watch.dart': (
    1,
    'reads the memory of the server from the time it listens until it '
        'stops, in the main isolate',
  ),
  'server/process_supervisor.dart': (
    7,
    'the process supervisor: children output, SIGINT, SIGTERM, SIGHUP '
        '(a swap or a stop), the parent watch',
  ),
  'server/session_endings.dart': (
    1,
    'a worker isolate\'s session reports until it drains',
  ),
  'server/supervisor.dart': (8, 'the isolate supervisor'),
  'support/facades.dart': (1, 'DB.listen, a call'),
  'validation/dns.dart': (
    1,
    'per MX lookup: its UDP socket, cancelled and closed when the lookup '
        'ends (answer, timeout or error)',
  ),
};

/// The Future and Completer fields of lib/src, each with why it is safe to
/// keep (see the test above).
const Map<String, String> _knownFutureFields = {
  'broadcasting/cluster.dart:_loop':
      'the relay loop, awaited only by close() at shutdown',
  'broadcasting/cluster.dart:_wake': 'wakes the relay loop; one owner',
  'broadcasting/cluster.dart:done':
      'completed with no error, after a read, a second or as the loop ends',
  'broadcasting/cluster.dart:_returning':
      'each completed with no error, in the finally of _restore',
  'broadcasting/pusher_server.dart:_leaveFailed': 'completed with no error',
  'broadcasting/pusher_server.dart:_ended':
      'per connection, one zone; completed with no error',
  'broadcasting/pusher_server.dart:_closing':
      'per connection, one zone: awaited by the end of the same connection',
  'broadcasting/pusher_server.dart:done':
      'completed with no error, in the finally of its subscription',
  'broadcasting/pusher_server.dart:_serving':
      'each completed with no error, in the finally of its connection',
  'broadcasting/pusher_server.dart:_waiting':
      'completed with no error, also when the relay is closed',
  'cache/cache.dart:_turn':
      'completed with no error, by a joined caller in its finally',
  'cache/stores.dart:_lastRun':
      'background prune: never fails (catchError), awaited by tests only',
  'cache/stores.dart:_pruning': 'background prune: never fails (catchError)',
  'cache/stores.dart:_turns':
      'one call after the other: completed with no error',
  'cache/stores.dart:done': 'completed with no error',
  'cache/stores.dart:next': 'completed with no error',
  'concurrency/compute_pool.dart:completer': 'one worker spawn, one owner',
  'concurrency/compute_pool.dart:_stopped': 'completed with no error',
  'database/database_manager.dart:_done': 'completed with no error',
  'database/database_manager.dart:_quiet': 'completed with no error',
  'database/database_manager.dart:_waiting': 'completed with no error',
  'database/database_manager.dart:free': 'completed with no error',
  'database/database_manager.dart:last': 'a chain that never fails',
  'database/database_manager.dart:rollbacks': 'completed with no error',
  'database/postgres/pg_connection.dart:_blocked':
      'never fails (it is _cancelling, and what comes after it)',
  'database/postgres/pg_connection.dart:_cancelling':
      'never fails (it closes the connection instead)',
  'database/postgres/pg_connection.dart:_closed': 'completed with no error',
  'database/postgres/pg_connection.dart:_ended': 'completed with no error',
  'database/postgres/pg_connection.dart:_loggingIn':
      'awaited only by the connect() that made it',
  'database/postgres/pg_connection.dart:_over': 'completed with no error',
  'database/postgres/pg_connection.dart:done':
      'awaited only by the caller of its statement; others have _over',
  'database/postgres/pg_connection.dart:quiet': 'completed with no error',
  'database/postgres/pg_connection.dart:settled': 'completed with no error',
  'database/postgres/pg_connection.dart:stopping':
      'never fails (a cancel for others keeps its error); awaited with a limit',
  'database/postgres/pg_client.dart:isBack':
      'completed with no error: what went wrong is its value',
  'database/postgres/pg_client.dart:over':
      'awaited only in the zone that made it, by the one that lends',
  'database/postgres/pg_client.dart:turn':
      'awaited only by the one who waits for a connection',
  'database/postgres/pg_pool.dart:turn':
      'awaited only by the one who waits for a connection',
  'database/orm/model.dart:_allowed':
      'completed with a value; kept only during one synchronous call',
  'database/orm/model.dart:done':
      'the end of an insert: completed without a value, never with an error',
  'database/orm/model.dart:future': 'per object, one owner',
  'database/orphaned_session_ender.dart:_running':
      'endings under way: each tracked future catches its error, never fails',
  'database/sqlite_driver.dart:_transactionQueue': 'a chain that never fails',
  'database/sqlite_driver.dart:_activeDone': 'completed with no error',
  'queue/queue_manager.dart:settled': 'completed with no error',
  'server/supervisor.dart:releasing': 'in one zone; it never fails',
  'foundation/embedded_workers.dart:booted':
      'completed with no error, also when the isolate ends first',
  'foundation/start_stop.dart:_takenOver': 'completed with no error',
  'foundation/container.dart:made':
      'heard once, in the zone that made it; who asks in another error zone '
      'gets one of _given',
  'foundation/container.dart:_ended':
      'completed with no error; the failure is kept beside it',
  'foundation/container.dart:_given':
      'one for each error zone, given only there, and ignored: '
      'pending_singleton_test',
  'foundation/embedded_workers.dart:_stopped':
      'the first stop, completing without an error for later callers',
  'foundation/embedded_workers.dart:_spawning':
      'isolates being spawned: futures settled in the spawning zone, which '
      'never fail, so stop() in another zone hears of them; each removed '
      'when its spawn ends',
  'foundation/drain.dart:_completer': 'completed with no error',
  'foundation/cancellation.dart:_whenCancelled':
      'completed with no error, never with one',
  'foundation/embedded_workers.dart:orEnd':
      'completed with no error: with the port, or by the end of the isolate',
  'foundation/embedded_workers.dart:done': 'per worker, one owner',
  'foundation/embedded_workers.dart:_stopping': 'per worker, one owner',
  'foundation/shared_result.dart:_settled': 'never fails, by design',
  'http/buffered_web_socket.dart:_binding': 'per connection, one zone',
  'http/buffered_web_socket.dart:_closed': 'per connection, one zone',
  'http/buffered_web_socket.dart:_gaveUp': 'completed with no error',
  'http/buffered_web_socket.dart:_drained': 'completed with no error',
  'http/websocket_guard.dart:_written':
      'per connection, one zone; its errors are absorbed',
  'http/websocket_guard.dart:_closed':
      'per connection, completed with no error',
  'http/graceful_server_socket.dart:_binding':
      'never fails (_bindMore catches it all); awaited only by the stop',
  'http/graceful_server_socket.dart:_stopping':
      'the server socket, one owner (stop, HttpServer.close); never fails',
  'http/graceful_server_socket.dart:_closing':
      'the server socket, one owner (stop, HttpServer.close); never fails',
  'http/graceful_server_socket.dart:_finishing':
      'the server socket, one owner (stop, HttpServer.close); never fails',
  'http/graceful_server_socket.dart:_isFinishing': 'completed with no error',
  'http/graceful_server_socket.dart:_isFull':
      'completed with no error; awaited by the stop of the socket only',
  'http/handler_gate.dart:turn':
      'one request in line for its handler; completed with no error',
  'http/kernel.dart:result': 'per request, one zone',
  'http/server_transport.dart:written':
      'has its value from the start, of the root zone',
  'http/middleware/maintenance_mode.dart:_reading':
      'shared read of the maintenance state, detached; never fails',
  'http/multipart.dart:_changed': 'per request body, one zone',
  'http/multipart.dart:writing': 'per file of an upload, one zone',
  'http/realtime.dart:_closeDone': 'completed with no error, never with one',
  'http/request.dart:_ended': 'completed with no error, never with one',
  'http/request_framing.dart:_pending':
      'per write, made in the zone of its writer, which alone awaits it',
  'http/server_engine.dart:_done': 'completed with no error',
  'http/server_engine.dart:_closed': 'completed with no error',
  'http/server_engine.dart:_idle':
      'completed with no error; awaited by the drain of stop() only',
  'http/server_engine.dart:_force': 'completed with no error',
  'http/server_engine.dart:_grace':
      'completed with no error; awaited by the drain of stop() only',
  'http/server_engine.dart:_arrival': 'completed with no error',
  'http/stop_census.dart:_early':
      'looked up only; whoever writes the answer ends it in its own zone',
  'http/stop_census.dart:_earlyWritten':
      'completed with no error; awaited by the drain of stop() only',
  'logging/logger.dart:_idle': 'completed with no error',
  'mail/smtp.dart:_waiting': 'per connection, one owner',
  'queue/drivers.dart:_waiting': 'completed with no error',
  'queue/drivers.dart:_untilSubscribed': 'completed with no error',
  'queue/queue_manager.dart:_future': 'per PendingDispatch, one owner',
  'queue/queue_manager.dart:_idle': 'completed with no error',
  'schedule/schedule.dart:_ticks': 'the scheduler, one owner',
  'schedule/schedule.dart:_running': 'the scheduler, one owner',
  'schedule/schedule.dart:done':
      'a sub-minute tick of the scheduler (_Tick), one owner; completed '
      'with no error',
  'schedule/schedule.dart:_cutOff': 'completed with no error',
  'schedule/schedule.dart:_sleepers': 'completed with no error, by stop()',
  'schedule/schedule.dart:_writes':
      'the notes of one minute run, awaited by it alone; _write catches every '
      'error: never fails',
  'server/broadcast.dart:_leaving':
      '_unregister catches every error: never fails',
  'server/coordinator.dart:completer': 'per call, completed by its reply',
  'server/process_supervisor.dart:_done': 'completed with no error',
  'server/process_supervisor.dart:_incomingFailed':
      'completed with a reason, never an error; one swap at a time',
  'server/process_supervisor.dart:_taking': 'catches every error: never fails',
  'server/supervisor.dart:_done': 'completed with no error',
  'server/supervisor.dart:_finishing': 'the last worker has ended: completed with no error, waited for by stop()',
  'server/session_endings.dart:_cleanups':
      'session endings: catchError logs every error, never fails',
  'server/session_endings.dart:_terminations':
      'settled futures (errors handled), waited for by done',
  'server/session_endings.dart:_endings':
      'per connection name, the queue\'s tail: errors are caught, never fails',
  'server/supervisor.dart:_ready': 'per worker spawn, one owner',
  'server/supervisor.dart:exited': 'rolling restart: completed with no error',
  'server/supervisor.dart:replaced':
      'rolling restart: completed with a bool, never an error',
  'server/supervisor.dart:_rolling':
      'main isolate only; a round never fails (_roll catches all)',
  'server/supervisor.dart:_pendingRoll':
      'completed with a round, which never fails',
};
