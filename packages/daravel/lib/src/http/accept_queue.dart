import 'dart:io';
import 'dart:typed_data';

import 'package:meta/meta.dart';

/// Who has connected to a listening socket and is not accepted yet. Only
/// Linux tells.
@internal
final class AcceptQueue {
  /// Of the socket that listens on [address] and [port].
  AcceptQueue(InternetAddress address, int port)
    : _table = _tableOf(address),
      _socket = _written(address, port);

  final String? _table;
  final String _socket;

  /// How many wait. `null` where the system does not say.
  int? length() {
    final table = _table;
    if (table == null) {
      return null;
    }
    try {
      final file = File(table).openSync();
      try {
        // The listening sockets come first, and the kernel writes no more
        // lines than it is asked for: the connections behind them, there may
        // be 100,000, are not looked through.
        var rest = '';
        var isHeading = true;
        while (true) {
          final read = file.readSync(1024);
          if (read.isEmpty) {
            return null;
          }
          final lines = (rest + String.fromCharCodes(read)).split('\n');
          rest = lines.removeLast();
          for (final line in lines) {
            if (isHeading) {
              isHeading = false;
              continue;
            }
            // Number, own address, the other one, state, and what waits to be
            // sent and to be read: of a listening socket, to be accepted.
            final fields = line.trimLeft().split(_blanks);
            if (fields.length < 5 || fields[3] != _listens) {
              return null;
            }
            if (fields[1] == _socket) {
              return int.tryParse(fields[4].split(':').last, radix: 16);
            }
          }
        }
      } finally {
        file.closeSync();
      }
    } on FileSystemException {
      return null; // No Linux, no /proc, or no file left to look with.
    }
  }

  static final RegExp _blanks = RegExp(' +');

  /// `TCP_LISTEN`.
  static const String _listens = '0A';

  static String? _tableOf(InternetAddress address) => switch (address.type) {
    _ when !Platform.isLinux => null,
    InternetAddressType.IPv4 => '/proc/self/net/tcp',
    InternetAddressType.IPv6 => '/proc/self/net/tcp6',
    _ => null,
  };

  /// As the table has it: words of 32 bits in the byte order of the machine.
  static String _written(InternetAddress address, int port) {
    final raw = ByteData.sublistView(address.rawAddress);
    String hex(int value, int digits) =>
        value.toRadixString(16).toUpperCase().padLeft(digits, '0');
    final words = [
      for (var at = 0; at + 4 <= raw.lengthInBytes; at += 4)
        hex(raw.getUint32(at, Endian.host), 8),
    ];
    return '${words.join()}:${hex(port, 4)}';
  }
}
