import 'dart:async';

import 'package:daravel/src/http/websocket_stats.dart';
import 'package:test/test.dart';

/// That everything the WebSocket connections of this isolate held is
/// released once they ended: messages being assembled, what was held for
/// handlers that do not read, what waited to be written, what waited in
/// the send queues and what was left of a chunk unparsed all count zero.
/// A count left over is data left over.
///
/// Registered first in `main` (`tearDown(expectWebSocketCountsReleased)`),
/// it runs after the tests' own tear-downs, the engine's stop included.
Future<void> expectWebSocketCountsReleased() async => expect(
  await webSocketCountsLeft(),
  isEmpty,
  reason: 'released once the connections ended',
);

/// The counts of [expectWebSocketCountsReleased] that are not zero, once they
/// are or five seconds passed.
Future<Map<String, int?>> webSocketCountsLeft() async {
  const names = [
    'assembling',
    'held',
    'heldItems',
    'waiting',
    'queued',
    'unparsed',
    'pinned',
  ];
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  var counts = WebSocketGuardStats.toJson();
  while (names.any((name) => counts[name] != 0) &&
      DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(const Duration(milliseconds: 20));
    counts = WebSocketGuardStats.toJson();
  }
  return {
    for (final name in names)
      if (counts[name] != 0) name: counts[name],
  };
}
