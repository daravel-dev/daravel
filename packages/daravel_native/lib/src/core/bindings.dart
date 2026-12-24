/// The C ABI of `native/src/ffi.rs`.
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:typed_data';

/// Must be what `dn_abi` answers. It stays when something is only added: see
/// [dnCensus].
const int coreAbi = 6;

@Native<Int32 Function()>(symbol: 'dn_abi', isLeaf: true)
external int dnAbi();

@Native<Int32 Function(Pointer<Void>)>(symbol: 'dn_init', isLeaf: true)
external int dnInit(Pointer<Void> data);

@Native<Int64 Function(Int64)>(symbol: 'dn_open')
external int dnOpen(int port);

@Native<
  Int64 Function(Int64, Pointer<Uint8>, Int64, Pointer<Uint8>, Int64, Int64)
>(symbol: 'dn_turn')
external int dnTurn(
  int core,
  Pointer<Uint8> from,
  int length,
  Pointer<Uint8> to,
  int capacity,
  int budgetUs,
);

@Native<Int64 Function(Int64, Pointer<Uint8>, Int64)>(symbol: 'dn_more')
external int dnMore(int core, Pointer<Uint8> to, int capacity);

@Native<
  Int64 Function(
    Int64,
    Pointer<Uint8>,
    Int64,
    Int32,
    Bool,
    Int64,
    Int64,
    Int64,
    Int64,
    Int64,
    Int64,
    Int64,
    Int64,
  )
>(symbol: 'dn_listen', isLeaf: true)
external int dnListen(
  int core,
  Pointer<Uint8> ip,
  int ipLength,
  int port,
  bool shared,
  int headBytes,
  int headFields,
  int inlineBody,
  int maxConnections,
  int idleMs,
  int headMs,
  int bodyMs,
  int stallMs,
);

@Native<Int64 Function(Int32, Pointer<Uint8>, Int64)>(
  symbol: 'dn_error',
  isLeaf: true,
)
external int _dnError(int code, Pointer<Uint8> to, int capacity);

/// What the system calls its error [code].
String dnError(int code) {
  const size = 256;
  final at = dnAlloc(size);
  final n = _dnError(code, at, size);
  final text = utf8.decode(at.asTypedList(n), allowMalformed: true);
  dnFree(at);
  return text;
}

@Native<Int64 Function(Int64)>(symbol: 'dn_connections', isLeaf: true)
external int dnConnections(int core);

/// Since 0.2.0 of the core. On one from before it throws an [ArgumentError],
/// for there is no such function.
@Native<Int64 Function(Int64, Pointer<Uint8>, Int64)>(
  symbol: 'dn_census',
  isLeaf: true,
)
external int dnCensus(int core, Pointer<Uint8> to, int capacity);

@Native<Void Function(Pointer<Void>)>(symbol: 'dn_close')
external void dnClose(Pointer<Void> core);

/// [dnClose] for a core whose isolate ends without it.
final Pointer<NativeFinalizerFunction> dnCloser = Native.addressOf(dnClose);

@Native<Pointer<Uint8> Function(Int64)>(symbol: 'dn_alloc', isLeaf: true)
external Pointer<Uint8> _dnAlloc(int size);

/// Zeros, until [dnFree].
Pointer<Uint8> dnAlloc(int size) {
  final pointer = _dnAlloc(size);
  if (pointer == nullptr) throw const OutOfMemoryError();
  return pointer;
}

@Native<Void Function(Pointer<Uint8>)>(symbol: 'dn_free', isLeaf: true)
external void dnFree(Pointer<Uint8> pointer);

final Pointer<NativeFinalizerFunction> _freer =
    Native.addressOf<NativeFunction<Void Function(Pointer<Uint8>)>>(dnFree)
        .cast();

/// Native memory for both sides, zeros at first; freed when nobody has
/// [bytes] any more, or when the isolate ends.
final class DnBuffer {
  factory DnBuffer(int size) {
    final pointer = dnAlloc(size);
    return DnBuffer._(pointer, pointer.asTypedList(size, finalizer: _freer));
  }

  DnBuffer._(this.pointer, this.bytes);

  /// To be used only as long as [bytes] is held.
  final Pointer<Uint8> pointer;
  final Uint8List bytes;
  late final ByteData data = ByteData.sublistView(bytes);
}

/// Reads its arguments only while it runs, and calls nothing: a leaf.
@Native<
  Int64 Function(
    Pointer<Uint8>,
    Int64,
    Pointer<Uint8>,
    Int64,
    Pointer<Int32>,
    Int64,
    Int64,
    Int64,
    Pointer<Uint8>,
    Int64,
    Int64,
  )
>(symbol: 'dn_json', isLeaf: true)
external int dnJson(
  Pointer<Uint8> plan,
  int planLength,
  Pointer<Uint8> bytes,
  int bytesLength,
  Pointer<Int32> cells,
  int cellsLength,
  int first,
  int from,
  Pointer<Uint8> out,
  int capacity,
  int at,
);
