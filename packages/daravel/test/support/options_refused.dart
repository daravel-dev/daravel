import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// What `dart:io` throws for a call to the system that fails: no
/// [SocketException], and not even an [IOException].
const invalidArgument = OSError('Invalid argument', 22);

/// A [RawSocket] that takes no option, as one of macOS whose peer has reset
/// the connection: the system answers `setsockopt` with `EINVAL` there, where
/// Linux takes the option. All else is [_inner]'s.
final class OptionsRefused extends StreamView<RawSocketEvent>
    implements RawSocket {
  OptionsRefused(this._inner) : super(_inner);

  final RawSocket _inner;

  /// How many options it was given.
  int refused = 0;

  @override
  bool setOption(SocketOption option, bool enabled) {
    refused++;
    throw invalidArgument;
  }

  @override
  void setRawOption(RawSocketOption option) {
    refused++;
    throw invalidArgument;
  }

  @override
  Uint8List getRawOption(RawSocketOption option) => throw invalidArgument;

  @override
  bool get readEventsEnabled => _inner.readEventsEnabled;
  @override
  set readEventsEnabled(bool value) => _inner.readEventsEnabled = value;
  @override
  bool get writeEventsEnabled => _inner.writeEventsEnabled;
  @override
  set writeEventsEnabled(bool value) => _inner.writeEventsEnabled = value;
  @override
  int available() => _inner.available();
  @override
  Uint8List? read([int? len]) => _inner.read(len);
  @override
  SocketMessage? readMessage([int? count]) => _inner.readMessage(count);
  @override
  int write(List<int> buffer, [int offset = 0, int? count]) =>
      _inner.write(buffer, offset, count);
  @override
  int sendMessage(
    List<SocketControlMessage> controlMessages,
    List<int> data, [
    int offset = 0,
    int? count,
  ]) => _inner.sendMessage(controlMessages, data, offset, count);
  @override
  void shutdown(SocketDirection direction) => _inner.shutdown(direction);
  @override
  Future<RawSocket> close() async {
    await _inner.close();
    return this;
  }

  @override
  int get port => _inner.port;
  @override
  int get remotePort => _inner.remotePort;
  @override
  InternetAddress get address => _inner.address;
  @override
  InternetAddress get remoteAddress => _inner.remoteAddress;
}

/// The same for a [Socket].
final class SocketOptionsRefused extends StreamView<Uint8List>
    implements Socket {
  SocketOptionsRefused(this._inner) : super(_inner);

  final Socket _inner;

  /// Runs [bind], whose listeners accept sockets of this kind.
  static Future<T> acceptedBy<T>(Future<T> Function() bind) =>
      IOOverrides.runZoned(
        bind,
        serverSocketBind:
            (
              address,
              port, {
              backlog = 0,
              v6Only = false,
              shared = false,
            }) async => _Accepting(
              await Zone.root.run(
                () => ServerSocket.bind(
                  address,
                  port,
                  backlog: backlog,
                  v6Only: v6Only,
                  shared: shared,
                ),
              ),
            ),
      );

  @override
  bool setOption(SocketOption option, bool enabled) => throw invalidArgument;
  @override
  void setRawOption(RawSocketOption option) => throw invalidArgument;
  @override
  Uint8List getRawOption(RawSocketOption option) => throw invalidArgument;

  @override
  Encoding get encoding => _inner.encoding;
  @override
  set encoding(Encoding value) => _inner.encoding = value;
  @override
  void add(List<int> data) => _inner.add(data);
  @override
  void addError(Object error, [StackTrace? stackTrace]) =>
      _inner.addError(error, stackTrace);
  @override
  Future<void> addStream(Stream<List<int>> stream) => _inner.addStream(stream);
  @override
  void write(Object? object) => _inner.write(object);
  @override
  void writeAll(Iterable<Object?> objects, [String separator = '']) =>
      _inner.writeAll(objects, separator);
  @override
  void writeCharCode(int charCode) => _inner.writeCharCode(charCode);
  @override
  void writeln([Object? object = '']) => _inner.writeln(object);
  @override
  Future<void> flush() async => _inner.flush();
  @override
  Future<void> close() async => _inner.close();
  @override
  Future<void> get done async => _inner.done;
  @override
  void destroy() => _inner.destroy();
  @override
  int get port => _inner.port;
  @override
  int get remotePort => _inner.remotePort;
  @override
  InternetAddress get address => _inner.address;
  @override
  InternetAddress get remoteAddress => _inner.remoteAddress;
}

final class _Accepting extends StreamView<Socket> implements ServerSocket {
  _Accepting(this._inner) : super(_inner.map(SocketOptionsRefused.new));

  final ServerSocket _inner;

  @override
  InternetAddress get address => _inner.address;
  @override
  int get port => _inner.port;
  @override
  Future<ServerSocket> close() => _inner.close();
}
