/// The C ABI of `native/src/ffi.rs`.
library;

import 'dart:convert';
import 'dart:ffi';

/// Must be what `dn_abi` answers.
const int coreAbi = 2;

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
  dnFree(at, size);
  return text;
}

@Native<Int64 Function(Int64)>(symbol: 'dn_connections', isLeaf: true)
external int dnConnections(int core);

@Native<Void Function(Int64)>(symbol: 'dn_close')
external void dnClose(int core);

@Native<Pointer<Uint8> Function(Int64)>(symbol: 'dn_alloc', isLeaf: true)
external Pointer<Uint8> dnAlloc(int size);

@Native<Void Function(Pointer<Uint8>, Int64)>(symbol: 'dn_free', isLeaf: true)
external void dnFree(Pointer<Uint8> pointer, int size);

@Native<
  Int64 Function(
    Pointer<Uint8>,
    Int64,
    Pointer<Uint8>,
    Int64,
    Pointer<Int32>,
    Int64,
    Int64,
    Pointer<Uint8>,
    Int64,
    Pointer<Int32>,
    Int64,
    Int64,
    Pointer<Int32>,
    Int64,
    Int64,
    Int64,
    Pointer<Uint8>,
    Int64,
  )
>(symbol: 'dn_json', isLeaf: true)
external int dnJson(
  Pointer<Uint8> plan,
  int planLength,
  Pointer<Uint8> bytes0,
  int bytes0Length,
  Pointer<Int32> cells0,
  int cells0Length,
  int columns0,
  Pointer<Uint8> bytes1,
  int bytes1Length,
  Pointer<Int32> cells1,
  int cells1Length,
  int columns1,
  Pointer<Int32> links,
  int linksLength,
  int from,
  int to,
  Pointer<Uint8> out,
  int capacity,
);
