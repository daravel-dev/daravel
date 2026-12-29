import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:crypto/crypto.dart' show sha1;
import 'package:ffi/ffi.dart';
import 'package:meta/meta.dart';

/// An exclusive lock of the operating system on a file, between the isolates
/// of a process as well as between processes, with or without a coordinator.
/// The system gives it up when its holder dies, so none is left behind.
///
/// The mutex is byte [_mutexByte] of the file. A plain poll starves a waiter,
/// since a holder that unlocks takes the lock back at once, so a waiter holds
/// a shared lock on byte [_queueByte]. A caller takes the mutex at once only
/// when it can lock the queue byte exclusively, i.e. nobody waits; otherwise
/// it joins the waiters, and all of them try the mutex on the same tick, so
/// each handover goes to one of them. The mutex alone keeps the callers
/// apart: a race on the queue byte costs a turn, never exclusivity.
///
/// It polls because a blocking request parks a thread per waiting key (some
/// 32 of them stall every file operation of the process, the holder's too),
/// and because the kernel can report a deadlock (EDEADLK) when two processes
/// each wait for a key the other holds.
///
/// One file can hold the mutexes of all keys: each has two bytes of its own,
/// which the file need not be long enough for.
abstract base class FileMutex {
  FileMutex._(int? slot)
    : _mutexByte = slot ?? 0,
      _queueByte = slot == null ? 1 : slot + _slots;

  /// Opens [file], creating it if needed: the mutex of a key in it, by its
  /// [slotOf], or the one of the whole file.
  static Future<FileMutex> open(File file, {int? slot}) async {
    if (Platform.isWindows) {
      return HandleMutex(await _create(file), slot);
    }
    for (var attempt = 1; ; attempt++) {
      final mutex = OpenFileMutex.open(file.path, slot: slot);
      if (mutex != null) {
        return mutex;
      }
      // Not there yet, or an error that this names.
      await (await _create(file)).close();
      if (attempt >= _attempts) {
        throw FileSystemException('Cannot open the lock file', file.path);
      }
    }
  }

  static Future<RandomAccessFile> _create(File file) async {
    for (var attempt = 1; ; attempt++) {
      try {
        await file.parent.create(recursive: true);
        return await file.open(mode: FileMode.append);
      } on FileSystemException {
        if (attempt >= _attempts) {
          rethrow;
        }
      }
    }
  }

  /// Deletes [file], the mutex of one key and empty, unless somebody has it or
  /// waits for it; whether it did. Who had opened it before, and locks it
  /// afterwards, holds a mutex that nobody else will see: [isRemoved] tells.
  static Future<bool> remove(File file) async {
    if (Platform.isWindows) {
      try {
        await file.delete();
        return true;
      } on FileSystemException {
        return false; // Somebody has it open, or it is gone.
      }
    }
    final mutex = OpenFileMutex.open(file.path);
    try {
      return await mutex?._remove() ?? false;
    } finally {
      await mutex?.close();
    }
  }

  /// Whether [remove] has deleted the file since it was opened here. For who
  /// has the mutex: nobody deletes the file then.
  bool get isRemoved;

  static const int _attempts = 5;

  /// How many keys have bytes of their own. Two keys that share theirs wait
  /// for each other, no more.
  static const int _slots = 1 << 32;

  /// Where the bytes of [key] are: the first of them is the one that the
  /// versions before 1.33 lock on Windows to forget it.
  static int slotOf(String key) => sha1
      .convert(utf8.encode(key))
      .bytes
      .take(4)
      .fold(0, (slot, byte) => slot << 8 | byte);

  final int _mutexByte;
  final int _queueByte;

  /// Takes the mutex if it is free, before anybody who waits for it.
  ///
  /// This and the others that take it throw a [FileSystemException] at once
  /// where the system gives no lock to anybody, instead of waiting for one.
  Future<bool> tryLock() => _tryLock(_mutexByte);

  /// Takes the mutex in turn with everybody who waits for it; false when
  /// that took longer than [timeout].
  Future<bool> lock(Duration timeout) async {
    if (await _tryLock(_queueByte)) {
      await _unlock(_queueByte);
      if (await tryLock()) {
        return true;
      }
    }
    // A Stopwatch, not Clock.now(): a test that freezes the clock still
    // gives up.
    final waited = Stopwatch()..start();
    var queued = false;
    try {
      while (true) {
        queued = queued || await _tryLock(_queueByte, shared: true);
        // Windows rounds the wait up to the next system tick (15.6 ms). A
        // holder that keeps it for a second is asked less often.
        await Future<void>.delayed(
          Duration(milliseconds: waited.elapsedMilliseconds < 1000 ? 1 : 10),
        );
        if (await tryLock()) {
          return true;
        }
        if (waited.elapsed > timeout) {
          return false;
        }
      }
    } finally {
      if (queued) {
        await _unlock(_queueByte);
      }
    }
  }

  /// Takes the mutex beside others that take it so, and apart from who takes
  /// it with [lockAlone]; false when that took longer than [timeout].
  Future<bool> lockShared(Duration timeout) => _poll(timeout, () async {
    if (!await _tryLock(_queueByte, shared: true)) {
      return false; // One that wants it alone waits, or has it.
    }
    try {
      return await _tryLock(_mutexByte, shared: true);
    } finally {
      await _unlock(_queueByte);
    }
  });

  /// Takes the mutex apart from everybody; false when that took longer than
  /// [timeout]. It keeps the queue byte for itself from the start, so those of
  /// [lockShared] that come later wait, and it does not starve.
  Future<bool> lockAlone(Duration timeout) async {
    final waited = Stopwatch()..start();
    return await _poll(timeout, () => _tryLock(_queueByte)) &&
        await _poll(timeout - waited.elapsed, tryLock);
  }

  static Future<bool> _poll(
    Duration timeout,
    Future<bool> Function() attempt,
  ) async {
    final waited = Stopwatch()..start();
    while (!await attempt()) {
      if (waited.elapsed > timeout) {
        return false;
      }
      // As in [lock].
      await Future<void>.delayed(
        Duration(milliseconds: waited.elapsedMilliseconds < 1000 ? 1 : 10),
      );
    }
    return true;
  }

  /// Gives the mutex up, and keeps the file open for the next turn.
  Future<void> unlock() => _unlock(_mutexByte);

  /// Gives the mutex up, if it is held, and closes the file.
  Future<void> close();

  Future<bool> _tryLock(int byte, {bool shared = false});

  Future<void> _unlock(int byte);
}

/// Windows, where the lock of a [RandomAccessFile] belongs to its handle, so
/// it keeps isolates apart as it is.
@visibleForTesting
final class HandleMutex extends FileMutex {
  /// The mutex in the file that [_handle] has open.
  HandleMutex(this._handle, [super.slot]) : super._();

  final RandomAccessFile _handle;

  /// Never: Windows does not delete a file that is open.
  @override
  bool get isRemoved => false;

  @override
  Future<bool> _tryLock(int byte, {bool shared = false}) async {
    try {
      await _handle.lock(
        shared ? FileLock.shared : FileLock.exclusive,
        byte,
        byte + 1,
      );
      return true;
    } on FileSystemException catch (error) {
      if (error.osError?.errorCode == _lockViolation) {
        return false;
      }
      // No lock to be had here (a share without them).
      rethrow;
    }
  }

  /// `ERROR_LOCK_VIOLATION`, what `LockFileEx` answers when another handle
  /// has the byte.
  static const int _lockViolation = 33;

  @override
  Future<void> _unlock(int byte) async {
    try {
      await _handle.unlock(byte, byte + 1);
    } on FileSystemException {
      // Not held, or closing the handle releases it.
    }
  }

  @override
  Future<void> close() async {
    await _unlock(_mutexByte);
    await _unlock(_queueByte);
    await _handle.close();
  }
}

typedef _OpenNative = Int Function(Pointer<Utf8>, Int, VarArgs<(Int,)>);
typedef _FcntlNative = Int Function(Int, Int, VarArgs<(Pointer<Uint8>,)>);
typedef _FlockNative = Int Function(Int, Int);
typedef _CloseNative = Int Function(Int);
typedef _SeekNative = Long Function(Int, Long, Int);
typedef _WriteNative = Long Function(Int, Pointer<Uint8>, Size);
typedef _ErrnoNative = Pointer<Int> Function();

/// Linux and macOS, by a lock that belongs to the open file (`F_OFD_SETLK`).
///
/// `RandomAccessFile.lock` takes a record lock there (`F_SETLK`), which
/// belongs to the process: a second isolate gets it too, and any isolate that
/// closes the file gives it up for all of them. The two kinds exclude each
/// other, so a process of an earlier version of Daravel, which has the whole
/// file locked, is kept out too.
///
/// The system closes the files of a process that dies, and the finalizer
/// those of an isolate that does.
@visibleForTesting
final class OpenFileMutex extends FileMutex implements Finalizable {
  OpenFileMutex._(this._descriptor, this._path, super.slot) : super._() {
    _closer.attach(this, Pointer.fromAddress(_descriptor), detach: this);
  }

  /// Opens the file at [path]; null when it is not there or cannot be opened
  /// for writing. As [FileMutex.open] for the rest.
  static OpenFileMutex? open(String path, {int? slot}) {
    final name = path.toNativeUtf8();
    try {
      final descriptor = _open(name, _readWriteCloseOnExec, 0);
      return descriptor < 0 ? null : OpenFileMutex._(descriptor, path, slot);
    } finally {
      malloc.free(name);
    }
  }

  final int _descriptor;
  final String _path;

  /// A removed file has a byte in it: see [_remove].
  @override
  bool get isRemoved => _seek(_descriptor, 0, _seekEnd) > 0;

  Future<bool> _remove() async {
    if (!await _tryLock(_queueByte) || !await _tryLock(_mutexByte)) {
      return false;
    }
    if (isRemoved) {
      return false; // By another, and the path is a new file's.
    }
    final mark = calloc<Uint8>();
    try {
      // In this order, with nothing between them: a file that is marked and
      // still there would be nobody's for ever.
      File(_path).deleteSync();
      _write(_descriptor, mark, 1);
      return true;
    } on FileSystemException {
      return false;
    } finally {
      calloc.free(mark);
    }
  }

  @override
  Future<bool> _tryLock(int byte, {bool shared = false}) async {
    final type = shared ? _readLock : _writeLock;
    var error = _record(type, byte);
    if (error == 0) {
      return true;
    }
    if (_unknownCommand.contains(error)) {
      // A system without locks of an open file (an old gVisor sandbox, for
      // one) does not know the command. `flock` is one too, but on the whole
      // file: the mutex works, its waiters are not known, and nobody shares
      // it.
      if (byte != _mutexByte || _flock(_descriptor, _flockExclusiveNow) == 0) {
        return true;
      }
      error = _errno().value;
    }
    // Its holder may have left between the two questions: then locks are
    // given here, as the byte that nobody has alone shows.
    if (_held.contains(error) ||
        error == _accessDenied && (_isHeld(type, byte) || _givesLocks())) {
      return false;
    }
    throw FileSystemException(
      'Cannot lock the file',
      _path,
      OSError('', error),
    );
  }

  /// Whether the system gives a lock on this file at all.
  bool _givesLocks() {
    if (_record(_readLock, _sharedByte) != 0) {
      return false;
    }
    _record(_noLock, _sharedByte);
    return true;
  }

  /// A byte after those of the keys, which is only ever locked shared.
  static const int _sharedByte = 2 * FileMutex._slots;

  /// Whether another holds [byte] in a way that keeps a lock of [type] out;
  /// false where the system does not say.
  bool _isHeld(int type, int byte) {
    final record = _recordOf(type, byte);
    try {
      return _fcntl(_descriptor, _askCommand, record) == 0 &&
          (record + _typeOffset).cast<Int16>().value != _noLock;
    } finally {
      calloc.free(record);
    }
  }

  @override
  Future<void> _unlock(int byte) async {
    if (_record(_noLock, byte) != 0 && byte == _mutexByte) {
      _flock(_descriptor, _flockUnlock);
    }
  }

  @override
  Future<void> close() async {
    _closer.detach(this);
    // Not left to the close: a child process being started holds a copy of
    // the descriptor for a moment, and the lock with it.
    await _unlock(_mutexByte);
    await _unlock(_queueByte);
    _close(_descriptor);
  }

  /// Sets the lock of one [byte] to [type]: 0, or the `errno` of the refusal.
  int _record(int type, int byte) {
    final record = _recordOf(type, byte);
    try {
      // Two leaf calls with nothing between them, not even the `free`: other
      // work of the VM could change `errno`.
      if (debugRefusal?.call(byte) case final error? when type != _noLock) {
        return error;
      }
      return _fcntl(_descriptor, debugCommand, record) == 0
          ? 0
          : _errno().value;
    } finally {
      calloc.free(record);
    }
  }

  /// A `struct flock`; what is not set stays 0 (`SEEK_SET`, no process).
  static Pointer<Uint8> _recordOf(int type, int byte) {
    final record = calloc<Uint8>(_recordSize);
    (record + _typeOffset).cast<Int16>().value = type;
    (record + _startOffset).cast<Int64>().value = byte;
    (record + _startOffset + 8).cast<Int64>().value = 1; // The length.
    return record;
  }

  static final bool _darwin = Platform.isMacOS || Platform.isIOS;

  // struct flock {short type, whence; off_t start, len; pid_t pid;} on Linux
  // and {off_t start, len; pid_t pid; short type, whence;} on macOS.
  static const int _recordSize = 32;
  static final int _typeOffset = _darwin ? 20 : 0;
  // `off_t` is aligned to 4 bytes on 32-bit x86 only.
  static final int _startOffset = _darwin
      ? 0
      : (Abi.current() == Abi.linuxIA32 ? 4 : 8);
  static final int _readLock = _darwin ? 1 : 0;
  static final int _writeLock = _darwin ? 3 : 1;
  static const int _noLock = 2;
  static final int _readWriteCloseOnExec = 2 | (_darwin ? 0x1000000 : 0x80000);
  static const int _flockExclusiveNow = 2 | 4;
  static const int _flockUnlock = 8;
  static const int _seekEnd = 2;

  /// What a system that does not know the command answers: `EINVAL`. macOS
  /// hands it to the file system, which says `ENOTTY` or `ENOTSUP`.
  static final Set<int> _unknownCommand = {
    22,
    if (_darwin) ...{25, 45},
  };

  /// The errors that say another holds the lock (`EAGAIN`), or that a signal
  /// came first (`EINTR`).
  static final Set<int> _held = {_darwin ? 35 : 11, 4};

  /// `EACCES`: another holds the lock, on some network file systems (CIFS), or
  /// nobody may have one here, by a policy of the system (an AppArmor profile
  /// without `k`). [_isHeld] and [_givesLocks] tell the two apart.
  static const int _accessDenied = 13;

  /// `F_OFD_GETLK`, which no policy is asked about.
  static final int _askCommand = _darwin ? 92 : 36;

  /// `F_OFD_SETLK`; replaced in a test by a command no system knows.
  @visibleForTesting
  static int debugCommand = _darwin ? 90 : 37;

  /// The `errno` with which the system refuses a lock of the byte, in a test.
  @visibleForTesting
  static int? Function(int byte)? debugRefusal;

  static final DynamicLibrary _libc = DynamicLibrary.process();
  static final _open = _libc
      .lookupFunction<_OpenNative, int Function(Pointer<Utf8>, int, int)>(
        'open',
      );
  // Leaf calls: see [_record].
  static final _fcntl = _libc
      .lookupFunction<_FcntlNative, int Function(int, int, Pointer<Uint8>)>(
        // The one with a 64-bit `off_t`: glibc on a 32-bit system has two.
        sizeOf<IntPtr>() == 4 && _libc.providesSymbol('fcntl64')
            ? 'fcntl64'
            : 'fcntl',
        isLeaf: true,
      );
  static final _flock = _libc
      .lookupFunction<_FlockNative, int Function(int, int)>(
        'flock',
        isLeaf: true,
      );
  static final _seek = _libc
      .lookupFunction<_SeekNative, int Function(int, int, int)>('lseek');
  static final _write = _libc
      .lookupFunction<_WriteNative, int Function(int, Pointer<Uint8>, int)>(
        'write',
      );
  static final _close = _libc.lookupFunction<_CloseNative, int Function(int)>(
    'close',
  );
  static final _errno = _libc
      .lookupFunction<_ErrnoNative, Pointer<Int> Function()>(
        _darwin ? '__error' : '__errno_location',
        isLeaf: true,
      );

  // The descriptor is the "pointer" that `close` gets.
  static final NativeFinalizer _closer = NativeFinalizer(
    _libc.lookup<NativeFinalizerFunction>('close'),
  );
}
