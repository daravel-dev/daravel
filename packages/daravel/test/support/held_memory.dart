import 'dart:ffi';
import 'dart:io';

import 'package:daravel/src/foundation/native_memory.dart';
import 'package:ffi/ffi.dart';

/// Takes and frees 200 buffers of 300 KB, as uploads and downloads do, with
/// 16 KB that stay between two of them, and prints how many MB the process is
/// larger for it. With `give`, after [NativeMemory.giveBack].
void main(List<String> arguments) {
  if (arguments.contains('give')) {
    NativeMemory.giveBack();
  }
  // From here on glibc takes buffers up to this size from its heap, unless
  // it was told another limit.
  _free(_take(8 << 20));
  final before = _resident();
  final large = <Pointer<Uint8>>[];
  for (var i = 0; i < 200; i++) {
    large.add(_take(300 << 10));
    _take(16 << 10);
  }
  large.forEach(_free);
  stdout.write(_resident() - before);
}

Pointer<Uint8> _take(int bytes) {
  final memory = malloc<Uint8>(bytes);
  memory.asTypedList(bytes).fillRange(0, bytes, 1);
  return memory;
}

void _free(Pointer<Uint8> memory) => malloc.free(memory);

int _resident() {
  final status = File('/proc/self/status').readAsStringSync();
  return int.parse(RegExp(r'VmRSS:\s*(\d+)').firstMatch(status)![1]!) >> 10;
}
