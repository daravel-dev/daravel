import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// The databases a test needs, on one kind of server: SQLite files, or
/// databases of their own on the server of `DARAVEL_TEST_PG` or
/// `DARAVEL_TEST_MYSQL` (MariaDB too), dropped after the test.
final class TestServer {
  TestServer._(this.name, this._url);

  final String name;
  final String? _url;
  int _made = 0;

  /// SQLite, and the servers the environment names.
  static List<TestServer> get all => [
    TestServer._('SQLite', null),
    for (final (name, key) in const [
      ('PostgreSQL', 'DARAVEL_TEST_PG'),
      ('MySQL', 'DARAVEL_TEST_MYSQL'),
    ])
      if (Platform.environment[key] case final url? when url.isNotEmpty)
        TestServer._(name, url),
  ];

  /// An empty database and how `dartisan` names it.
  Future<String> database(Directory dir) async {
    final name = 'daravel_moved_${pid}_${_made++}';
    final url = _url;
    if (url == null) {
      return 'sqlite:${p.join(dir.path, '$name.sqlite')}';
    }
    await _admin(url, 'CREATE DATABASE $name');
    addTearDown(() => _admin(url, 'DROP DATABASE $name'));
    return Uri.parse(url).replace(path: '/$name').toString();
  }

  static Future<void> _admin(String url, String sql) async {
    final db = DatabaseManager(
      DatabaseConfig(
        defaultConnection: 'admin',
        connections: {'admin': connection(url)},
      ),
      drivers: const {
        'mysql': MySqlDriver.fromConfig,
        'mariadb': MySqlDriver.fromConfig,
      },
    );
    try {
      await db.unprepared(sql);
    } finally {
      await db.closeAll();
    }
  }

  /// The connection [spec] names.
  static ConnectionConfig connection(String spec) => connectionFromSpec(
    spec,
    const DatabaseConfig(defaultConnection: 'none', connections: {}),
    basePath: '/',
  );
}

/// Runs [command] with [args]: its exit code and what it wrote.
Future<(int, String)> runCommand(
  Command<int> command,
  List<String> args,
) async {
  // ignore: close_sinks (the zone's, never opened)
  final out = _Capture();
  final runner = CommandRunner<int>('dartisan', 'test')..addCommand(command);
  final code = await IOOverrides.runZoned<Future<int?>>(
    () => runner.run([command.name, ...args]),
    stdout: () => out,
    stderr: () => out,
  );
  return (code ?? 0, '${out.text}');
}

final class _Capture implements Stdout {
  final StringBuffer text = StringBuffer();

  @override
  Encoding encoding = utf8;

  @override
  void write(Object? object) => text.write(object);

  @override
  void writeln([Object? object = '']) => text.writeln(object);

  @override
  Future<void> flush() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}
