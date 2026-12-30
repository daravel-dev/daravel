import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel_native/native_core.dart';
import 'package:daravel_native/src/core/stream_socket.dart';
import 'package:test/test.dart';

import '../../../daravel/test/support/writes_in_parts.dart';
import '../support/backend.dart';

typedef _Connect = Future<Socket> Function(InternetAddress host, int port);
typedef _Raw = Future<RawSocket> Function(InternetAddress host, int port);

/// What a socket in the state [open] says when [end] comes over it, in order.
Future<String> _play(_Connect connect, String open, String end) async {
  final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final socket = await connect(server.address, server.port);
  final peer = await server.first;
  peer.done.ignore();
  final said = <String>[];
  void tell(Future<void> future, String name) => unawaited(
    future.then(
      (_) => said.add(name),
      onError: (Object _) => said.add('$name failed'),
    ),
  );
  StreamSubscription<Uint8List>? reads;
  if (open != 'not listened to' || end == 'cancel') {
    reads = socket.listen(
      (_) => said.add('data'),
      onError: (Object _) => said.add('error'),
      onDone: () => said.add('end'),
    );
  }
  tell(socket.done, 'done');
  final source = StreamController<List<int>>();
  switch (open) {
    case 'written':
      socket.add([1]);
      await socket.flush();
    case 'in a stream':
      tell(socket.addStream(source.stream), 'stream');
    case 'held back':
      socket.add(Uint8List(32 << 20));
    case 'closed':
      unawaited(socket.close());
  }
  await Future<void>.delayed(const Duration(milliseconds: 200));
  switch (end) {
    case 'destroy':
      socket.destroy();
    case 'cancel':
      unawaited(reads!.cancel());
    case 'the peer leaves':
      peer.destroy();
  }
  await Future<void>.delayed(const Duration(milliseconds: 500));
  final all = said.join(', ');
  socket.destroy();
  peer.destroy();
  unawaited(source.close());
  await server.close();
  return all;
}

void main() {
  final core = testCore();
  // `dart:io` leaves `done` open for a socket that is destroyed with nothing
  // on its way, and so does this one.
  for (final (on, raw) in <(String, _Raw)>[
    ('a socket of dart:io', RawSocket.connect),
    ('one of the core', (host, port) => CoreSocket.connect(core!, host, port)),
  ]) {
    test('on $on it ends as the Socket of dart:io does', () async {
      final ends = {
        for (final open in [
          'idle',
          'not listened to',
          'written',
          'in a stream',
          'held back',
          'closed',
        ])
          for (final end in ['destroy', 'cancel', 'the peer leaves'])
            (open, end): (
              _play(Socket.connect, open, end),
              _play(
                (host, port) async => StreamSocket(await raw(host, port)),
                open,
                end,
              ),
            ),
      };
      for (final MapEntry(:key, :value) in ends.entries) {
        final (theirs, ours) = await value.wait;
        expect(ours, theirs, reason: '$key');
      }
      expect(await ends[('idle', 'destroy')]!.$2, 'end');
      expect(await ends[('held back', 'destroy')]!.$2, contains('done'));
    }, skip: core == null && on.contains('core') ? 'No library of it.' : false);
  }

  // A socket that takes 64 KiB in a write, as on Windows. That of the core is
  // in core_border_test.dart.
  test('what is larger than a socket takes in one write arrives whole, in '
      'its order, and before the end', () async {
    final listener = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(listener.close);
    final received = listener.first.then(
      (peer) => peer.fold(BytesBuilder(copy: false), (all, chunk) {
        return all..add(chunk);
      }),
    );
    final raw = WritesInParts(
      await RawSocket.connect(listener.address, listener.port),
    );
    final socket = StreamSocket(raw);
    final frames = [
      for (final (i, size) in [300000, 5, 65536, 65537, 1000000].indexed)
        Uint8List(size)..fillRange(0, size, i + 1),
    ];
    frames.forEach(socket.add);
    await socket.close();
    final got = await received.timeout(const Duration(seconds: 10));
    expect(got.takeBytes(), frames.expand((frame) => frame));
    expect(raw.cut, greaterThan(20));
  });
}
