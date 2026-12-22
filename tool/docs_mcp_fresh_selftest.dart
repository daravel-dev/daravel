import 'dart:io';

import 'docs_mcp_fresh.dart' as check;

void main() {
  final live = 'a' * 40;
  if (check.liveRevision('{"revision":"$live"}') != live) {
    throw StateError('Wrong revision.');
  }
  for (final json in [
    '{}',
    'bad JSON',
    '{"revision":"--all"}',
    '{"revision":1}',
  ]) {
    try {
      check.liveRevision(json);
      throw StateError('Accepted $json.');
    } on FormatException {
      // Expected.
    }
  }

  final now = DateTime.fromMillisecondsSinceEpoch(10000 * 1000, isUtc: true);
  final old = 'b' * 40;
  final recent = 'c' * 40;
  // git log --first-parent --format="%H %ct" <live>..HEAD -- docs/guide
  for (final MapEntry(key: log, value: expected) in {
    '': null, // Current or behind only outside docs/guide.
    '$recent 9999\n': null,
    '$recent 6400\n': null, // Exactly one hour.
    '$old 6399\n': old,
    '$recent 9999\n$old 6399\n': old,
  }.entries) {
    if (check.overdueChange(log, now) != expected) {
      throw StateError('Expected $expected for "$log".');
    }
  }
  stdout.writeln('Docs MCP freshness fixtures passed.');
}
