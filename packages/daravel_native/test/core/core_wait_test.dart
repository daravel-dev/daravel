// Which turns of the core wait for a reply, by what it counts.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel_native/src/core/core.dart';
import 'package:daravel_native/src/core/socket.dart';
import 'package:test/test.dart';

import '../support/backend.dart';

/// Holds every request, for the test to answer.
final class _Held implements CoreHttpEvents {
  final List<int> ids = [];
  int lostTimes = 0;

  @override
  void request(Uint8List batch, ByteData data, int at) =>
      ids.add(data.getUint64(at + 8, Endian.little));
  @override
  void body(int id, int end, Uint8List bytes) {}
  @override
  void gone(int id) {}
  @override
  void flushed(int id) {}
  @override
  void lost() => lostTimes++;
}

/// What a socket of the core heard.
final class _Heard {
  final Completer<int> _opened = Completer();
  String text = '';
  int? end;

  late final CoreSocketEvents events = CoreSocketEvents(
    opened: (error, _) => _opened.complete(error),
    data: (bytes) => text += latin1.decode(bytes),
    ended: (error) => end = error,
    written: () {},
  );
}

void main() {
  final shared = testCore();
  if (shared == null) {
    test('the turns that wait', () {}, skip: 'No library of the core here.');
    return;
  }

  late NativeCore core;
  late _Held held;
  late int port;

  // A core of its own for each test: what the waits of another one brought
  // decides which of its turns rest.
  setUp(() {
    shared.http = _Held();
    core = NativeCore.forServer()!;
    shared.http = null;
    expect(core.isShared, isFalse);
    core
      ..http = held = _Held()
      ..log = (_) {};
    const long = Duration(minutes: 1);
    port = core.listen(
      InternetAddress.loopbackIPv4,
      0,
      shared: false,
      headBytes: 1024,
      headFields: 10,
      inlineBody: 0,
      maxConnections: 0,
      idle: long,
      head: long,
      body: long,
      stall: long,
    );
    addTearDown(core.close);
  });

  Future<void> until(bool Function() isSo) async {
    final watch = Stopwatch()..start();
    while (!isSo()) {
      if (watch.elapsed > const Duration(seconds: 10)) fail('It never came');
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
  }

  /// A client whose request is held.
  Future<Socket> ask() async {
    final before = held.ids.length;
    final client = await Socket.connect('127.0.0.1', port);
    addTearDown(client.destroy);
    client.write('GET / HTTP/1.1\r\nHost: a\r\n\r\n');
    await until(() => held.ids.length > before);
    return client;
  }

  /// A connection that left HTTP, and the client of it.
  Future<(int, _Heard, Socket)> upgraded() async {
    // Destroyed by the tear-down of [ask].
    // ignore: close_sinks
    final client = await ask();
    client.listen((_) {}, onError: (Object _) {});
    final heard = _Heard();
    core.openRequests--;
    final id = core.detach(held.ids.last, NativeCore.none, heard.events);
    return (id, heard, client);
  }

  /// A plain socket, as a database driver has it, and its server's end.
  Future<(int, _Heard, Socket)> plain() async {
    final server = await ServerSocket.bind('127.0.0.1', 0);
    addTearDown(server.close);
    final accepted = server.first;
    final heard = _Heard();
    final id = core.connectSocket(
      server.address,
      server.port,
      const Duration(seconds: 5),
      heard.events,
    );
    final peer = await accepted;
    addTearDown(peer.destroy);
    expect(await heard._opened.future, 0);
    peer.listen((_) {}, onError: (Object _) {});
    return (id, heard, peer);
  }

  void say(int id, String text) {
    final bytes = latin1.encode(text);
    core.writeSocket(id, bytes, 0, bytes.length);
  }

  /// Lets what was said go over, in a turn of its own.
  Future<void> turn() => Future<void>.delayed(const Duration(milliseconds: 1));

  void answer(int id) => core
    ..openRequests -= 1
    ..answer(
      id,
      204,
      CoreFields(),
      NativeCore.none,
      contentLength: 0,
      close: false,
    );

  test('pushes to clients that never answer', () async {
    final sockets = [for (var i = 0; i < 5; i++) await upgraded()];
    final before = core.waits;
    for (var i = 0; i < 100; i++) {
      say(sockets[i % 5].$1, 'tick');
      await turn();
    }
    expect(core.waits - before, 0);
  });

  test('a statement waits for its reply, once', () async {
    final (id, heard, peer) = await plain();
    final before = core.waits;
    say(id, 'select 1');
    await turn();
    expect(core.waits - before, 1);
    peer.write('1');
    await until(() => heard.text == '1');
    // Nothing is outstanding, so no answer to a request waits: neither the
    // first, whose turn would rest after a wait in vain, nor the second.
    for (var i = 0; i < 2; i++) {
      await ask();
      answer(held.ids.last);
      await turn();
    }
    expect(core.waits - before, 1);
  });

  test('pushes while a statement is outstanding', () async {
    final (push, _, _) = await upgraded();
    final (statement, _, _) = await plain();
    say(statement, 'select 1');
    await turn();
    final before = core.waits;
    for (var i = 0; i < 100; i++) {
      say(push, 'tick');
      await turn();
    }
    expect(core.waits - before, 0);
  });

  test('a statement after many pushes', () async {
    final (push, _, _) = await upgraded();
    final (statement, _, _) = await plain();
    for (var i = 0; i < 100; i++) {
      say(push, 'tick');
      await turn();
    }
    final before = core.waits;
    say(statement, 'select 1');
    await turn();
    expect(core.waits - before, 1);
  });

  test(
    'a push is a turn that rests after a wait in vain, as any other',
    () async {
      final (push, _, _) = await upgraded();
      final (one, _, _) = await plain();
      final (other, _, _) = await plain();
      final before = core.waits;
      say(one, 'select 1');
      await turn();
      say(push, 'tick');
      await turn();
      expect(core.waits - before, 1);
      say(other, 'select 1');
      await turn();
      expect(core.waits - before, 2);
    },
  );

  for (final size in [8 << 10, 70 << 10]) {
    test('pushes of $size bytes while a statement is outstanding: the socket '
        'asks after each 64 KB whether they are sent', () async {
      // Destroyed by the tear-down of [ask].
      // ignore: close_sinks
      final client = await ask();
      var got = 0;
      client.listen((bytes) => got += bytes.length, onError: (Object _) {});
      core.openRequests--;
      final push = CoreSocket.detached(
        core,
        held.ids.last,
        const [],
        address: InternetAddress.loopbackIPv4,
        port: port,
        remoteAddress: InternetAddress.loopbackIPv4,
        remotePort: client.port,
      );
      final (statement, _, _) = await plain();
      say(statement, 'select 1');
      await turn();
      final before = core.waits;
      final bytes = Uint8List(size);
      for (var i = 0; i < 50; i++) {
        final sent = got + size;
        expect(push.write(bytes), size);
        await until(() => got >= sent);
      }
      expect(core.waits - before, 0);
    });
  }

  test('a statement in one turn with a push', () async {
    final (push, _, _) = await upgraded();
    final (statement, _, _) = await plain();
    final before = core.waits;
    say(statement, 'select 1');
    say(push, 'tick');
    await turn();
    expect(core.waits - before, 1);
  });

  test('an answer while another request waits for its statement', () async {
    final (statement, _, _) = await plain();
    await ask();
    await ask();
    final before = core.waits;
    say(statement, 'select 1');
    // Two requests are open, and one of them has work to do in Dart.
    await turn();
    expect(core.waits - before, 0);
    answer(held.ids.last);
    await turn();
    expect(core.waits - before, 1);
  });

  for (final how in ['is closed here', 'is closed by its client']) {
    test('a WebSocket that $how leaves nothing behind', () async {
      final (push, heard, client) = await upgraded();
      say(push, 'tick');
      await turn();
      if (how == 'is closed here') {
        core.closeSocket(push);
      } else {
        client.destroy();
        await until(() => heard.end != null);
        if (heard.end == 0) core.closeSocket(push);
      }
      await turn();
      final before = core.waits;
      await ask();
      answer(held.ids.last);
      await turn();
      expect(core.waits - before, 0, reason: 'nothing is outstanding');
      final (statement, _, _) = await plain();
      say(statement, 'select 1');
      await turn();
      expect(core.waits - before, 1, reason: 'a statement is');
    });
  }

  test('a core that failed counts from nothing', () async {
    final (push, pushed, _) = await upgraded();
    final (statement, heard, _) = await plain();
    say(push, 'tick');
    say(statement, 'select 1');
    core.fail();
    await until(() => heard.end != null && pushed.end != null);
    expect(held.lostTimes, 1);
    final before = core.waits;
    core.pauseSocket(statement, paused: true); // Of a socket that is gone.
    await turn();
    expect(core.waits - before, 0, reason: 'nothing is outstanding');
    final (again, _, _) = await plain();
    say(again, 'select 1');
    await turn();
    expect(core.waits - before, 1, reason: 'a statement is');
  });
}
