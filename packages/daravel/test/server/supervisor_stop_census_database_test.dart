// What the line of a stop says of requests whose database does not answer, or
// goes away in the middle of it.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import '../database/support/fake_postgres.dart';
import 'support/free_port.dart';

/// Its database is that of `DB_URL`.
Application databaseApp() =>
    Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing'})
        .withLogLevel(LogLevel.critical)
        .withRouting(
          apiPrefix: '',
          api: (router) => router
            ..post('/save/{row}', (request) async {
              final row = request.routeParams['row'];
              await DB.transaction(() => DB.unprepared('INSERT $row'));
              return 'saved';
            })
            ..post('/own/{row}', (request) async {
              final row = request.routeParams['row'];
              await DB.transaction(() => DB.unprepared('INSERT $row; COMMIT'));
              return 'saved';
            }),
        )
        .create();

/// The answer to a request, as its status; null for none.
Future<int?> ask(int port, String path) async {
  final socket = await Socket.connect('127.0.0.1', port);
  socket.write(
    'POST $path HTTP/1.1\r\nHost: x\r\nAccept: application/json\r\n'
    'Content-Length: 0\r\n\r\n',
  );
  final bytes = <int>[];
  try {
    await socket.forEach(bytes.addAll);
  } on SocketException {
    // Reset: what has come counts.
  }
  socket.destroy();
  final answer = latin1.decode(bytes);
  return answer.isEmpty ? null : int.parse(answer.split(' ')[1]);
}

void main() {
  for (final client in PostgresClient.values) {
    for (final restarts in [false, true]) {
      test('client ${client.name}, ${restarts ? 'a rolling restart' : 'a stop'}'
          ': a request whose COMMIT nobody answers is dropped, and one whose '
          'database is lost has an answer', () async {
        // By the row: a COMMIT that hangs, or is lost with its server; an
        // INSERT that is lost so.
        final stopping = Completer<void>();
        var arrived = 0;
        final allThere = Completer<void>();
        final rows = <FakeSession, String>{};
        final transactions = <FakeSession, FakeTransactions>{};
        final database = await FakePostgres.start(
          onBatch: (session, last) async {
            if (last == '') {
              return session.send(Reply.trusted);
            }
            final sent = [
              for (final (_, body) in session.messages) latin1.decode(body),
            ].join('\n');
            Future<void> isHeld() async {
              if (++arrived == 5) {
                allThere.complete();
              }
              await stopping.future;
              await Future<void>.delayed(const Duration(milliseconds: 300));
            }

            Future<void> lost() async {
              await isHeld();
              session.send(Reply.pooler('server conn crashed?'));
              await session.socket.close();
            }

            if (RegExp(r'INSERT (\d)').firstMatch(sent) case final insert?) {
              rows[session] = insert[1]!;
            }
            if (sent.contains('INSERT 5')) {
              return lost();
            }
            if (sent.contains('COMMIT')) {
              switch (rows[session]) {
                case '1' || '2':
                  await isHeld();
                  return; // Never answered.
                case '3' || '4':
                  return lost();
              }
            }
            await (transactions[session] ??= FakeTransactions()).answer(
              session,
              last,
            );
          },
        );
        addTearDown(database.stop);
        final log = MemoryHandler();
        final port = await freePort();
        final supervisor = Supervisor(
          databaseApp,
          ServeOptions(
            host: '127.0.0.1',
            port: port,
            isolates: 1,
            handleSignals: false,
            engine: ServeOptions.ioEngine,
            shutdownTimeout: const Duration(seconds: 1),
            drainGrace: const Duration(milliseconds: 50),
          ),
          logger: Logger(handlers: [log]),
          environment: {
            'DB_URL':
                'postgres://u@127.0.0.1:${database.port}/d'
                '?sslmode=disable&pool=5&client=${client.name}',
          },
        );
        addTearDown(supervisor.stop);
        await supervisor.start();
        final answers = Future.wait([
          ask(port, '/save/1'),
          ask(port, '/own/2'),
          ask(port, '/save/3'),
          ask(port, '/own/4'),
          ask(port, '/save/5'),
        ]);
        await allThere.future;
        stopping.complete();
        await (restarts ? supervisor.rollingRestart() : supervisor.stop());
        expect(await answers, [null, null, 500, 500, 503]);
        final line = log.records.singleWhere(
          (record) => record.context.containsKey('dropped_handling'),
        );
        expect(
          line.message,
          startsWith('${restarts ? 'Worker 0' : 'Server'} stopped: open 5'),
        );
        expect(line.level, LogLevel.warning);
        expect(line.context, containsPair('answered', 3));
        // The server's own 503 are these.
        expect(line.context, containsPair('refused', 0));
        expect(line.context, containsPair('dropped_handling', 2));
        expect(line.context, containsPair('unresolved', 0));
      });
    }
  }
}
