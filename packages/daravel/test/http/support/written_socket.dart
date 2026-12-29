import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

/// A socket that keeps the size of every write.
final class WrittenSocket extends Stream<Uint8List> implements Socket {
  /// [_inner], whose writes are noted in [sizes].
  WrittenSocket(this._inner, this.sizes);

  final Socket _inner;

  /// The length of each write, in order.
  final List<int> sizes;

  @override
  void add(List<int> data) {
    sizes.add(data.length);
    _inner.add(data);
  }

  @override
  Future<void> addStream(Stream<List<int>> stream) => _inner.addStream(
    stream.map((chunk) {
      sizes.add(chunk.length);
      return chunk;
    }),
  );

  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => _inner.listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  Future<void> flush() => _inner.flush();

  @override
  Future<void> close() => _inner.close();

  @override
  void destroy() => _inner.destroy();

  @override
  Future<void> get done => _inner.done;

  @override
  InternetAddress get address => _inner.address;

  @override
  InternetAddress get remoteAddress => _inner.remoteAddress;

  @override
  int get port => _inner.port;

  @override
  int get remotePort => _inner.remotePort;

  @override
  bool setOption(SocketOption option, bool enabled) =>
      _inner.setOption(option, enabled);

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
