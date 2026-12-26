/// A database server for the performance gate that answers from a recording.
///
/// The gate counts what the PostgreSQL and MySQL clients cost, so the server
/// has to give the same bytes in the same pieces each time, on a machine that
/// has no database. [RecordedServer] speaks as much of the protocol as a
/// client needs (login without a password, prepared statements) and takes
/// what a statement gives from a [Recording]; [Recorder] makes one, between
/// the client and a real server:
///
/// ```bash
/// cd bench && dart run bin/perf_gate.dart --part=pgsql \
///     --record=postgres://postgres:secret@127.0.0.1:5432/perf_gate
/// ```
///
/// An answer belongs to the text of its statement and not to the values of
/// its parameters: the workload sends each text with the same values always.
/// A statement that is not in the recording is answered with an error that
/// names it.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// What a real server answered, by what it was asked.
final class Recording {
  Recording(this.server, this.answers);

  factory Recording.read(File file) {
    final json = jsonDecode(file.readAsStringSync()) as Map;
    return Recording(json['server'] as String, {
      for (final MapEntry(:key, :value) in (json['answers'] as Map).entries)
        key as String: base64.decode((value as List).join()),
    });
  }

  /// The version of the server that was asked.
  final String server;

  /// The bytes of each answer by its question: the kind of the message, a
  /// space and the text of the statement.
  final Map<String, Uint8List> answers;

  /// In lines of 100 characters, so that a change of it can be read as one.
  void write(File file) {
    final json = {
      'server': server,
      'answers': {
        for (final key in answers.keys.toList()..sort())
          key: [
            for (final line in RegExp(
              '.{1,100}',
            ).allMatches(base64.encode(answers[key]!)))
              line[0],
          ],
      },
    };
    file.writeAsStringSync(
      '${const JsonEncoder.withIndent(' ').convert(json)}\n',
    );
  }
}

/// Splits what comes on a socket into the messages of a protocol.
final class _Splitter {
  /// [_length] gives the length of the message at the start of the bytes, or
  /// null while it is not known.
  _Splitter(this._length);

  final int? Function(Uint8List bytes) _length;
  Uint8List _rest = Uint8List(0);

  Iterable<Uint8List> add(Uint8List chunk) sync* {
    _rest = Uint8List.fromList([..._rest, ...chunk]);
    while (true) {
      final length = _length(_rest);
      if (length == null || _rest.length < length) {
        return;
      }
      final message = Uint8List.sublistView(_rest, 0, length);
      _rest = Uint8List.sublistView(_rest, length);
      yield message;
    }
  }
}

int _int32(Uint8List bytes, int at) => ByteData.sublistView(bytes).getInt32(at);

/// The length of a message of PostgreSQL with its type before it.
int? _pgLength(Uint8List bytes) =>
    bytes.length < 5 ? null : 1 + _int32(bytes, 1);

/// The length of a packet of MySQL.
int? _myLength(Uint8List bytes) =>
    bytes.length < 4 ? null : 4 + (bytes[0] | bytes[1] << 8 | bytes[2] << 16);

/// The texts up to their 0 at the start of a message's body.
List<String> _texts(Uint8List message, int count, {int from = 5}) {
  final texts = <String>[];
  var at = from;
  for (var i = 0; i < count; i++) {
    final end = message.indexOf(0, at);
    texts.add(utf8.decode(Uint8List.sublistView(message, at, end)));
    at = end + 1;
  }
  return texts;
}

/// The formats a Bind message asks its result in, as part of a question: the
/// rows of a recording are in one of them.
String _resultFormats(Uint8List bind) {
  final data = ByteData.sublistView(bind);
  var at = bind.indexOf(0, bind.indexOf(0, 5) + 1) + 1;
  at += 2 + 2 * data.getInt16(at);
  final values = data.getInt16(at);
  at += 2;
  for (var i = 0; i < values; i++) {
    final length = data.getInt32(at);
    at += 4 + (length < 0 ? 0 : length);
  }
  return [
    for (var i = 0; i < data.getInt16(at); i++) data.getInt16(at + 2 + 2 * i),
  ].join(',');
}

/// Serves [recording] on a port of its own.
final class RecordedServer {
  RecordedServer._(this.recording, this._pause, this._server);

  /// Every answer waits for [pause].
  static Future<RecordedServer> start(
    String protocol,
    Recording recording, {
    Duration pause = Duration.zero,
  }) async {
    final server = RecordedServer._(
      recording,
      pause,
      await ServerSocket.bind(InternetAddress.loopbackIPv4, 0),
    );
    server._server.listen((socket) {
      socket.setOption(SocketOption.tcpNoDelay, true);
      socket.done.ignore();
      protocol == 'pgsql' ? server._postgres(socket) : server._mysql(socket);
    });
    return server;
  }

  final Recording recording;
  final Duration _pause;
  final ServerSocket _server;

  int get port => _server.port;

  /// Takes no more clients.
  Future<void> stop() => _server.close();

  void _send(Socket socket, BytesBuilder out) {
    if (out.isEmpty) {
      return;
    }
    if (_pause > Duration.zero) {
      // It has one client, which waits.
      sleep(_pause);
    }
    socket.add(out.takeBytes());
  }

  static Uint8List _message(String type, List<int> body) => Uint8List.fromList([
    type.codeUnitAt(0),
    ...(ByteData(4)..setInt32(0, body.length + 4)).buffer.asUint8List(),
    ...body,
  ]);

  static Uint8List _error(String question) => _message('E', [
    ...utf8.encode('SERROR\x00VERROR\x00CXX000\x00M${_missing(question)}'),
    0,
    0,
  ]);

  /// Said on stderr too: what the application makes of the error is a page
  /// without the statement.
  static String _missing(String question) {
    final text = 'not in the recording of the performance gate: $question';
    stderr.writeln(text);
    return text;
  }

  void _postgres(Socket socket) {
    var isOpen = false;
    final splitter = _Splitter((bytes) {
      if (isOpen) {
        return _pgLength(bytes);
      }
      return bytes.length < 4 ? null : _int32(bytes, 0);
    });
    final named = <String, String>{};
    final portals = <String, String>{};
    // After an error everything up to the next Sync is left unanswered.
    var failed = false;
    void answer(BytesBuilder out, String question) {
      final known = recording.answers[question];
      failed = known == null;
      out.add(known ?? _error(question));
    }

    socket.listen(
      (chunk) {
        // One write for all that came at once, as a server's buffer gives it.
        final out = BytesBuilder();
        for (final message in splitter.add(chunk)) {
          if (!isOpen) {
            isOpen = true;
            out
              ..add(_message('R', const [0, 0, 0, 0]))
              ..add(
                _message(
                  'S',
                  utf8.encode('server_version\x00${recording.server}\x00'),
                ),
              )
              ..add(
                _message(
                  'S',
                  utf8.encode('standard_conforming_strings\x00on\x00'),
                ),
              )
              ..add(_message('S', utf8.encode('client_encoding\x00UTF8\x00')))
              ..add(_message('S', utf8.encode('integer_datetimes\x00on\x00')))
              ..add(_message('S', utf8.encode('TimeZone\x00UTC\x00')))
              ..add(_message('K', const [0, 0, 0, 1, 0, 0, 0, 1]))
              ..add(_message('Z', const [0x49]));
            continue;
          }
          final type = String.fromCharCode(message[0]);
          if (type == 'S') {
            failed = false;
            out.add(_message('Z', const [0x49]));
            continue;
          }
          if (failed) {
            continue;
          }
          switch (type) {
            case 'P':
              final [name, sql] = _texts(message, 2);
              named[name] = sql;
              out.add(_message('1', const []));
            case 'B':
              final [portal, name] = _texts(message, 2);
              portals[portal] =
                  '${_resultFormats(message)} ${named[name] ?? 'unknown $name'}';
              out.add(_message('2', const []));
            case 'D':
              final [name] = _texts(message, 1, from: 6);
              message[5] == 0x53
                  ? answer(out, 'describe ${named[name]}')
                  : answer(out, 'columns ${portals[name]}');
            case 'E':
              answer(out, 'execute ${portals[_texts(message, 1).single]}');
            case 'C':
              out.add(_message('3', const []));
            case 'Q':
              final question = 'query ${_texts(message, 1).single}';
              answer(out, question);
              failed = false;
              out.add(_message('Z', const [0x49]));
            case 'X':
              socket.destroy();
              return;
          }
        }
        _send(socket, out);
      },
      onError: (_) {},
      onDone: socket.destroy,
    );
  }

  static Uint8List _packet(int sequence, List<int> body) => Uint8List.fromList([
    ...[body.length & 255, body.length >> 8 & 255, body.length >> 16, sequence],
    ...body,
  ]);

  void _mysql(Socket socket) {
    final splitter = _Splitter(_myLength);
    // The statements by the number they were given; the first has the 1.
    final prepared = <int, String>{};
    var isOpen = false;
    // Version 10 of the greeting with mysql_native_password, whose answer
    // nobody checks; the abilities are those of 8.4 but for TLS, sessions
    // that are tracked and the end of a result without its EOF.
    const nonce = [65, 65, 65, 65, 65, 65, 65, 65];
    socket.add(
      _packet(0, [
        ...[10, ...ascii.encode(recording.server), 0, 1, 0, 0, 0],
        ...[...nonce, 0, 0x01, 0xa2, 45, 2, 0, 0x08, 0, 21],
        ...[...List.filled(10, 0), ...nonce, 65, 65, 65, 65, 0],
        ...[...ascii.encode('mysql_native_password'), 0],
      ]),
    );
    socket.listen(
      (chunk) {
        final out = BytesBuilder();
        for (final packet in splitter.add(chunk)) {
          if (!isOpen) {
            isOpen = true;
            out.add(_packet(2, const [0, 0, 0, 2, 0, 0, 0]));
            continue;
          }
          final question = switch (packet[4]) {
            0x03 => 'query ${utf8.decode(packet.sublist(5))}',
            0x16 => 'prepare ${utf8.decode(packet.sublist(5))}',
            0x17 =>
              'execute ${prepared[ByteData.sublistView(packet).getUint32(5, Endian.little)]}',
            0x0e || 0x1f => '', // A ping, a session that is reset.
            0x19 => null, // A statement is closed: no answer.
            0x01 => null,
            final command => 'command $command',
          };
          if (packet[4] == 0x01) {
            socket.destroy();
            return;
          }
          if (question == null) {
            continue;
          }
          if (question.isEmpty) {
            out.add(_packet(1, const [0, 0, 0, 2, 0, 0, 0]));
            continue;
          }
          final answer = recording.answers[question];
          if (answer == null) {
            out.add(
              _packet(1, [
                ...[0xff, 0x51, 0x04, ...ascii.encode('#HY000')],
                ...utf8.encode(_missing(question)),
              ]),
            );
          } else if (packet[4] == 0x16) {
            final id = prepared.length + 1;
            prepared[id] = question.substring('prepare '.length);
            final bytes = Uint8List.fromList(answer);
            ByteData.sublistView(bytes).setUint32(5, id, Endian.little);
            out.add(bytes);
          } else {
            out.add(answer);
          }
        }
        _send(socket, out);
      },
      onError: (_) {},
      onDone: socket.destroy,
    );
  }
}

/// Stands between a client and the server at [host] and [port], and keeps
/// what is answered to each question in [answers].
final class Recorder {
  Recorder._(this._protocol, this._server);

  static Future<Recorder> start(String protocol, String host, int port) async {
    final recorder = Recorder._(
      protocol,
      await ServerSocket.bind(InternetAddress.loopbackIPv4, 0),
    );
    recorder._server.listen((client) async {
      final server = await Socket.connect(host, port);
      for (final socket in [client, server]) {
        socket.setOption(SocketOption.tcpNoDelay, true);
        socket.done.ignore();
      }
      final (asked, answered) = protocol == 'pgsql'
          ? recorder._postgres()
          : recorder._mysql();
      client.listen(
        (chunk) {
          asked(chunk);
          server.add(chunk);
        },
        onError: (_) {},
        onDone: server.destroy,
      );
      server.listen(
        (chunk) {
          answered(chunk);
          client.add(chunk);
        },
        onError: (_) {},
        onDone: client.destroy,
      );
    });
    return recorder;
  }

  final String _protocol;
  final ServerSocket _server;
  final Map<String, Uint8List> answers = {};

  /// The version the server names itself.
  String version = '';

  int get port => _server.port;

  /// The first answer to a [question] stays: a row as it was before a route of
  /// the workload changed it, so that the route changes it each time.
  void _keep(String question, List<Uint8List> messages) {
    answers[question] ??= Uint8List.fromList([
      for (final message in messages) ...message,
    ]);
  }

  (void Function(Uint8List), void Function(Uint8List)) _postgres() {
    var isOpen = false;
    final questions = <String>[];
    final named = <String, String>{};
    final portals = <String, String>{};
    final fromClient = _Splitter((bytes) {
      if (isOpen) {
        return _pgLength(bytes);
      }
      return bytes.length < 4 ? null : _int32(bytes, 0);
    });
    final fromServer = _Splitter(_pgLength);
    var answer = <Uint8List>[];
    var isIn = false;
    return (
      (chunk) {
        for (final message in fromClient.add(chunk)) {
          if (!isOpen) {
            isOpen = true;
            continue;
          }
          switch (String.fromCharCode(message[0])) {
            case 'P':
              final [name, sql] = _texts(message, 2);
              named[name] = sql;
              questions.add('');
            case 'B':
              final [portal, name] = _texts(message, 2);
              portals[portal] = '${_resultFormats(message)} ${named[name]}';
              questions.add('');
            case 'D':
              final [name] = _texts(message, 1, from: 6);
              questions.add(
                message[5] == 0x53
                    ? 'describe ${named[name]}'
                    : 'columns ${portals[name]}',
              );
            case 'E':
              questions.add('execute ${portals[_texts(message, 1).single]}');
            case 'C' || 'S':
              questions.add('');
            case 'Q':
              questions.add('query ${_texts(message, 1).single}');
          }
        }
      },
      (chunk) {
        for (final message in fromServer.add(chunk)) {
          final type = String.fromCharCode(message[0]);
          if (type == 'S') {
            final [name, value] = _texts(message, 2);
            if (name == 'server_version') {
              version = value;
            }
            continue;
          }
          if (!isIn) {
            // The login, up to the first ReadyForQuery.
            isIn = type == 'Z';
            continue;
          }
          if (type == 'E') {
            throw StateError(
              'The server refused ${questions.first}: '
              '${latin1.decode(message)}',
            );
          }
          final question = questions.first;
          final isQuery = question.startsWith('query ');
          if (!(isQuery && type == 'Z')) {
            answer.add(Uint8List.fromList(message));
          }
          final isWhole = switch (question.split(' ').first) {
            'query' => type == 'Z',
            'execute' => 'CIs'.contains(type),
            'describe' => 'Tn'.contains(type),
            _ => true,
          };
          if (isWhole) {
            questions.removeAt(0);
            if (question.isNotEmpty) {
              _keep(question, answer);
            }
            answer = [];
          }
        }
      },
    );
  }

  (void Function(Uint8List), void Function(Uint8List)) _mysql() {
    final fromClient = _Splitter(_myLength);
    final fromServer = _Splitter(_myLength);
    final questions = <String>[];
    final prepared = <int, String>{};
    var isOpen = false;
    var isIn = false;
    var answer = <Uint8List>[];
    // How many packets EOF ends are still to come, null before the first
    // packet of the answer said it.
    int? ends;
    void whole() {
      final question = questions.removeAt(0);
      if (question.isNotEmpty) {
        _keep(question, answer);
      }
      answer = [];
      ends = null;
    }

    return (
      (chunk) {
        for (final packet in fromClient.add(chunk)) {
          // What is sent for the login has its own numbers, from 1; each
          // command begins with 0.
          if (!isOpen) {
            isOpen = packet[3] == 0;
            if (!isOpen) {
              continue;
            }
          }
          switch (packet[4]) {
            case 0x03:
              questions.add('query ${utf8.decode(packet.sublist(5))}');
            case 0x16:
              questions.add('prepare ${utf8.decode(packet.sublist(5))}');
            case 0x17:
              final id = ByteData.sublistView(packet)
                  .getUint32(5, Endian.little);
              questions.add('execute ${prepared[id]}');
            case 0x19 || 0x01:
              break;
            case _:
              questions.add('');
          }
        }
      },
      (chunk) {
        for (final packet in fromServer.add(chunk)) {
          if (version.isEmpty) {
            version = ascii.decode(packet.sublist(5, packet.indexOf(0, 5)));
          }
          if (!isIn) {
            isIn = packet[4] == 0 && packet[3] > 0;
            continue;
          }
          if (packet[4] == 0xff) {
            // As it is: a server is asked for what only others have.
            answer.add(Uint8List.fromList(packet));
            whole();
            continue;
          }
          answer.add(Uint8List.fromList(packet));
          final isEof = packet[4] == 0xfe && packet.length < 13;
          if (ends == null) {
            if (questions.first.startsWith('prepare ')) {
              final data = ByteData.sublistView(packet);
              prepared[data.getUint32(5, Endian.little)] = questions.first
                  .substring('prepare '.length);
              ends =
                  (data.getUint16(9, Endian.little) > 0 ? 1 : 0) +
                  (data.getUint16(11, Endian.little) > 0 ? 1 : 0);
            } else {
              ends = packet[4] == 0 ? 0 : 2;
            }
          } else if (isEof) {
            ends = ends! - 1;
          }
          if (ends == 0) {
            whole();
          }
        }
      },
    );
  }

  /// Ends it and gives what was recorded.
  Future<Recording> stop() async {
    await _server.close();
    if (version.isEmpty) {
      throw StateError('No client of $_protocol came');
    }
    return Recording(version, answers);
  }
}
