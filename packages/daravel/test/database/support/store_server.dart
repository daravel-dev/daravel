import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'test_databases.dart';

/// A database server for the suites of what keeps its state in the `database`
/// cache store. Each application [boot] makes has connections of its own, as
/// a process or a machine of its own has.
final class StoreServer {
  StoreServer(
    this._url, {
    required this.connection,
    this.otherZone = const {},
    this.configure = _same,
  });

  /// PostgreSQL at `DARAVEL_TEST_PG`, in a database of its own [name], whose
  /// time zone is not UTC: other files use `cache` at the same time.
  factory StoreServer.postgres(String url, String name) =>
      StoreServer(() async {
        final own = await ownPostgresDatabase(url, name);
        final db = postgresFromUrl(own);
        try {
          await db.unprepared(
            'ALTER DATABASE daravel_test_$name '
            "SET timezone TO 'Asia/Makassar'",
          );
        } finally {
          await db.closeAll();
        }
        return own;
      }, connection: 'pgsql');

  static ApplicationBuilder _same(ApplicationBuilder builder) => builder;

  final Future<String> Function() _url;

  /// `DB_CONNECTION`.
  final String connection;

  /// The environment of an application whose sessions are not at UTC, where
  /// an application can choose that.
  final Map<String, String> otherZone;

  /// Adds the driver.
  final ApplicationBuilder Function(ApplicationBuilder builder) configure;

  late String _address;
  late Directory _dir;

  /// Sets the server up for the tests of the group it is called in, each of
  /// which finds the tables of [migrations] and an empty table `orders`.
  void prepare({List<Migration> migrations = const [CreateCacheTable()]}) {
    setUpAll(() async => _address = await _url());
    setUp(() async {
      _dir = Directory.systemTemp.createTempSync('daravel_store_server_');
      addTearDown(() => _dir.deleteSync(recursive: true));
      final app = await boot();
      Future<void> drop() async {
        final schema = await Schema.builder();
        await schema.dropIfExists('orders');
        // Their migrations leave those that have rows.
        for (final table in [
          'cache',
          'cache_locks',
          'jobs',
          'job_batches',
          'failed_jobs',
        ]) {
          await schema.dropIfExists(table);
        }
        for (final migration in migrations) {
          await migration.down(schema);
        }
      }

      addTearDown(() => app.run(drop));
      await app.run(() async {
        await drop();
        final schema = await Schema.builder();
        for (final migration in migrations) {
          await migration.up(schema);
        }
        await schema.create('orders', (table) {
          table.id();
          table.string('item');
        });
      });
    });
  }

  /// An application on the server, through [proxy] when given. It is shut
  /// down after the test.
  Future<Application> boot({
    Map<String, String> env = const {},
    ServerProxy? proxy,
    ApplicationBuilder Function(ApplicationBuilder builder) build = _same,
  }) async {
    final app = build(
      configure(
        Application.configure(basePath: _dir.path).withEnv({
          'APP_ENV': 'testing',
          'APP_KEY': 'base64:AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=',
          'CACHE_STORE': 'database',
          'LOG_CHANNEL': 'null',
          'DB_CONNECTION': connection,
          'DB_URL': proxy == null
              ? _address
              : '${Uri.parse(_address).replace(host: '127.0.0.1', port: proxy.port)}',
          ...env,
        }),
      ),
    ).create();
    await app.boot();
    addTearDown(app.shutdown);
    return app;
  }

  /// The URL of the server, once the tests run.
  String get address => _address;

  /// The environment of an application that looks for the server at [port] of
  /// this machine.
  Map<String, String> at(int port) => {
    'DB_URL': '${Uri.parse(_address).replace(host: '127.0.0.1', port: port)}',
  };

  /// A way to the server that a test can cut.
  Future<ServerProxy> proxy() {
    final uri = Uri.parse(_address);
    return ServerProxy.start(
      uri.host,
      uri.hasPort ? uri.port : (connection == 'pgsql' ? 5432 : 3306),
    );
  }
}

/// A TCP proxy to a server that can go away and come back.
final class ServerProxy {
  ServerProxy._(this._server);

  /// One to [host] at [port], until the test is over.
  static Future<ServerProxy> start(String host, int port) async {
    final proxy = ServerProxy._(
      await ServerSocket.bind(InternetAddress.loopbackIPv4, 0),
    );
    addTearDown(() async {
      await proxy._server.close();
      proxy._cut();
    });
    proxy._server.listen((client) async {
      if (proxy._away) {
        client.destroy();
        return;
      }
      final upstream = await Socket.connect(host, port);
      // A write to one that ends at that moment fails there, and only there.
      client.done.ignore();
      upstream.done.ignore();
      final commands = <int>[0];
      proxy
        .._open.addAll([client, upstream])
        .._clients[client] = Completer<void>()
        .._forward(client, upstream, toServer: true, commands: commands)
        .._forward(upstream, client, commands: commands);
    });
    return proxy;
  }

  final ServerSocket _server;
  final Set<Socket> _open = {};

  /// The clients in [_open] and those of [untilHeard], each with its end.
  final Map<Socket, Completer<void>> _clients = {};

  /// The ends that [untilHeard] waits for, while it cuts.
  List<Future<void>>? _heard;
  bool _away = false;

  /// Nothing passes, and nothing is closed: a host that vanished.
  bool silent = false;

  /// Ends every connection once a client has sent this text (in any case):
  /// the server gets it, and its answer never arrives.
  String? cutAfter;

  /// Makes it [silent] once a client has sent this text (in any case), which
  /// the server still gets.
  String? silentAfter;

  /// How often [cutAfter] passes before: MySQL has a statement without values
  /// checked first, with its text.
  int passes = 0;

  /// Keeps this text (in any case) from the server when a client sends it, and
  /// everything after it on that connection, which stays open; [onHeld] is
  /// told.
  String? holdAt;
  void Function()? onHeld;
  final Set<Socket> _held = {};

  /// Whether it keeps from the client that a transaction is open, as a proxy
  /// of MySQL that answers for its servers may: the flag is off in every
  /// answer.
  bool hidesTransaction = false;

  int get port => _server.port;

  /// Ends every connection and refuses new ones, until [back].
  void away() {
    _away = true;
    _cut();
  }

  void back() => _away = false;

  /// Does [cut], which ends the connections, and waits until every client has
  /// heard of it, however long that takes: it has ended its side too.
  ///
  /// No time is long enough. When it is short of memory, Linux sends the end
  /// of a connection with the next packet that it has to repeat, 200 ms later,
  /// and one connection may have heard of its end long before the other.
  Future<void> untilHeard(void Function() cut) async {
    final heard = _heard = [];
    cut();
    _heard = null;
    await Future.wait(heard).timeout(const Duration(seconds: 20));
  }

  void _cut() {
    final heard = _heard;
    final open = _open.toList();
    // Before the first of them ends. One side that ends takes the other along
    // while both are in it, and then the client's end would be this proxy's
    // own, of which the client has not heard.
    _open.clear();
    for (final socket in open) {
      final end = _clients[socket];
      if (heard == null || end == null) {
        _clients.remove(socket);
        socket.destroy();
      } else {
        // Its end is on the way, and what it does then can still be heard.
        heard.add(end.future);
        socket.close().ignore();
      }
    }
  }

  /// Takes SERVER_STATUS_IN_TRANS out of the answers in [bytes], whole packets
  /// of MySQL; [command] is what they answer.
  static void hideTransaction(Uint8List bytes, int command) {
    const prepare = 0x16;
    var at = 0;
    while (at + 4 < bytes.length) {
      final length = bytes[at] | bytes[at + 1] << 8 | bytes[at + 2] << 16;
      final start = at + 4;
      final kind = bytes[start];
      int? status;
      if (kind == 0 && bytes[at + 3] == 1 && command != prepare && length > 6) {
        // Two numbers go before it.
        int after(int at) =>
            at +
            switch (bytes[at]) {
              0xfc => 3,
              0xfd => 4,
              0xfe => 9,
              _ => 1,
            };
        status = after(after(start + 1));
      } else if (kind == 0xfe && length == 5) {
        status = start + 3;
      }
      if (status != null) {
        bytes[status] &= ~1;
      }
      at = start + length;
    }
  }

  /// Whether the client says [text] in [bytes]; `commit` is not said by the
  /// `autocommit` that a new connection of MySQL sets.
  static bool _says(List<int> bytes, String text) => latin1
      .decode(bytes)
      .toLowerCase()
      .replaceAll('@@autocommit', '')
      .contains(text.toLowerCase());

  void _forward(
    Socket from,
    Socket to, {
    required List<int> commands,
    bool toServer = false,
  }) => from.listen(
    (bytes) {
      if (!_open.contains(from)) {
        return; // Cut: the other side is not there any more.
      }
      if (hidesTransaction && toServer && bytes.length > 4 && bytes[3] == 0) {
        commands[0] = bytes[4];
      } else if (hidesTransaction && !toServer) {
        hideTransaction(bytes, commands[0]);
      }
      if (silent || _held.contains(from)) {
        return;
      }
      if (holdAt case final text? when toServer && _says(bytes, text)) {
        holdAt = null;
        _held.add(from);
        onHeld?.call();
        return;
      }
      to.add(bytes);
      if (silentAfter case final text? when toServer && _says(bytes, text)) {
        silentAfter = null;
        silent = true;
      }
      final text = cutAfter;
      if (toServer && text != null && _says(bytes, text) && passes-- <= 0) {
        cutAfter = null;
        // Not `destroy` at once, which drops what the server is still to get.
        to.flush().whenComplete(_cut).ignore();
      }
    },
    onError: (_) {},
    onDone: () {
      _clients.remove(from)?.complete();
      if (_open.remove(from) | _open.remove(to)) {
        to.destroy();
      }
    },
  );
}
