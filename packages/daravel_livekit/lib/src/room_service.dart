import 'dart:convert';
import 'dart:math';

import 'package:daravel/daravel.dart';

import 'grants.dart';
import 'models.dart';
import 'token.dart';

/// The LiveKit server refused a call (a Twirp error): [code] is Twirp's
/// (`not_found`, `permission_denied`, `invalid_argument`, ...).
final class LivekitException extends DaravelException {
  /// A LiveKit API error with [status] and [code].
  const LivekitException(super.message, {required this.status, this.code});

  /// The HTTP status.
  final int status;

  /// LiveKit's error code.
  final String? code;
}

/// LiveKit's room service over Twirp (JSON): rooms, participants and data
/// messages, each call signed with a 10-minute admin token carrying only
/// the grant it needs, as LiveKit's server SDKs do.
///
/// Inside an application it sends through the application's HTTP client
/// (so `Http.fake()` stubs it); elsewhere through one of its own.
final class RoomServiceClient {
  /// A client of the RoomService API, signing each call with [apiKey].
  RoomServiceClient(
    String url, {
    required this.apiKey,
    required this.apiSecret,
    this._http,
    this.timeout = const Duration(seconds: 10),
    this.retries = 2,
    this.retryDelay = const Duration(milliseconds: 200),
  }) : url = httpUrl(url);

  /// The server, as `http(s)://` (a `ws(s)://` URL is turned into one).
  final String url;

  /// The API key.
  final String apiKey;

  /// The API secret.
  final String apiSecret;

  /// How long a call may take.
  final Duration timeout;

  /// How many more times a call is sent after the connection failed
  /// (refused, reset, a DNS miss: the request never reached LiveKit) or
  /// LiveKit answered 502 or 503 (a node restarting; not processed; a 504 is a proxy that gave up while the call may have run).
  /// Any other answer, and a timeout, is final: the call may have been
  /// processed, and `SendData` sent twice is two messages.
  final int retries;

  /// The longest wait before the first retry, doubled each time up to 5
  /// seconds. Each wait is a random time between half of it and all of it
  /// (equal jitter), so workers that failed together do not retry together.
  final Duration retryDelay;

  final HttpClientFactory? _http;
  HttpClientFactory? _own;

  static const Duration _maxBackoff = Duration(seconds: 5);

  /// The wait before retry number [attempt] (from 0).
  Duration backoff(int attempt) {
    // Past 2^30 the base is above the cap anyway; shifting further would
    // overflow.
    final base =
        retryDelay.inMicroseconds * (1 << (attempt < 30 ? attempt : 30));
    final capped = base < _maxBackoff.inMicroseconds
        ? base
        : _maxBackoff.inMicroseconds;
    final half = capped ~/ 2;
    return Duration(microseconds: half + _random.nextInt(half + 1));
  }

  /// 502 and 503 come from a proxy or node that did not reach the
  /// service; a 504 is a proxy that gave up waiting while LiveKit may have
  /// completed the call, so it is final like a timeout.
  static bool _notProcessed(ClientResponse response) =>
      response.status == 502 || response.status == 503;

  static final Random _random = Random.secure();

  /// [url] with `ws` and `wss` as `http` and `https`, without a trailing
  /// slash.
  static String httpUrl(String url) {
    var result = url.trim();
    if (result.startsWith('wss://')) {
      result = 'https://${result.substring(6)}';
    } else if (result.startsWith('ws://')) {
      result = 'http://${result.substring(5)}';
    }
    while (result.endsWith('/')) {
      result = result.substring(0, result.length - 1);
    }
    return result;
  }

  HttpClientFactory get _factory {
    if (_http case final HttpClientFactory http) {
      return http;
    }
    try {
      return Container.current.make<HttpClientFactory>();
    } on Object {
      return _own ??= HttpClientFactory();
    }
  }

  Future<Map<String, Object?>> _call(
    String method,
    Map<String, Object?> body,
    VideoGrant grant,
  ) async {
    final token = await LivekitToken(
      apiKey: apiKey,
      apiSecret: apiSecret,
      ttl: const Duration(minutes: 10),
      video: grant,
    ).toJwt();
    ClientResponse response;
    for (var attempt = 0; ; attempt++) {
      try {
        response = await _factory
            .request()
            .withToken(token)
            .acceptJson()
            .timeout(timeout)
            .post('$url/twirp/livekit.RoomService/$method', json: body);
        if (attempt >= retries || !_notProcessed(response)) {
          break;
        }
      } on ConnectionException catch (error) {
        // Tried again only when the call cannot have reached the server:
        // a Twirp call is a POST, which a second send can run twice.
        if (attempt >= retries || error.isTimeout || error.mayHaveBeenSent) {
          rethrow;
        }
      }
      await Future<void>.delayed(backoff(attempt));
    }
    if (!response.successful) {
      Object? error;
      try {
        error = jsonDecode(response.body);
      } on FormatException {
        error = null;
      }
      final details = error is Map<String, Object?>
          ? error
          : const <String, Object?>{};
      throw LivekitException(
        '$method: ${details['msg'] ?? response.body}',
        status: response.status,
        code: switch (details['code']) {
          final String code => code,
          _ => null,
        },
      );
    }
    return response.body.trim().isEmpty ? const {} : response.jsonMap();
  }

  /// Creates [name] (or returns it when it exists).
  Future<LivekitRoom> createRoom(
    String name, {
    Duration? emptyTimeout,
    Duration? departureTimeout,
    int? maxParticipants,
    String? metadata,
    String? nodeId,
  }) async => LivekitRoom(
    await _call('CreateRoom', {
      'name': name,
      if (emptyTimeout != null) 'empty_timeout': emptyTimeout.inSeconds,
      if (departureTimeout != null)
        'departure_timeout': departureTimeout.inSeconds,
      'max_participants': ?maxParticipants,
      'metadata': ?metadata,
      'node_id': ?nodeId,
    }, const VideoGrant(roomCreate: true)),
  );

  /// The active rooms, or those among [names].
  Future<List<LivekitRoom>> listRooms([List<String> names = const []]) async {
    final reply = await _call('ListRooms', {
      if (names.isNotEmpty) 'names': names,
    }, const VideoGrant(roomList: true));
    return [
      for (final room in _list(reply, 'rooms'))
        if (room is Map<String, Object?>) LivekitRoom(room),
    ];
  }

  /// Closes [room] and disconnects its participants.
  Future<void> deleteRoom(String room) async {
    await _call('DeleteRoom', {
      'room': room,
    }, const VideoGrant(roomCreate: true));
  }

  /// Sets the metadata of [room].
  Future<LivekitRoom> updateRoomMetadata(String room, String metadata) async =>
      LivekitRoom(
        await _call('UpdateRoomMetadata', {
          'room': room,
          'metadata': metadata,
        }, VideoGrant(room: room, roomAdmin: true)),
      );

  /// The participants of [room].
  Future<List<LivekitParticipant>> listParticipants(String room) async {
    final reply = await _call('ListParticipants', {
      'room': room,
    }, VideoGrant(room: room, roomAdmin: true));
    return [
      for (final p in _list(reply, 'participants'))
        if (p is Map<String, Object?>) _participant('ListParticipants', p),
    ];
  }

  /// A participant of [method]'s answer, its fields checked now (as a
  /// webhook's are): a [LivekitParticipant] read later must not throw.
  LivekitParticipant _participant(String method, Map<String, Object?> json) {
    final participant = LivekitParticipant(json);
    try {
      participant.tracks;
    } on FormatException {
      throw LivekitException(
        '$method: the participant tracks field is not a list.',
        status: 502,
      );
    }
    return participant;
  }

  List<Object?> _list(Map<String, Object?> reply, String name) =>
      switch (field(reply, name)) {
        null => const [],
        final List<Object?> values => values,
        _ => throw LivekitException(
          '$name: response field is not a list.',
          status: 502,
        ),
      };

  /// One participant of a room.
  Future<LivekitParticipant> getParticipant(
    String room,
    String identity,
  ) async => _participant(
    'GetParticipant',
    await _call('GetParticipant', {
      'room': room,
      'identity': identity,
    }, VideoGrant(room: room, roomAdmin: true)),
  );

  /// Disconnects [identity] from [room].
  Future<void> removeParticipant(String room, String identity) async {
    await _call('RemoveParticipant', {
      'room': room,
      'identity': identity,
    }, VideoGrant(room: room, roomAdmin: true));
  }

  /// Changes [identity]'s metadata, name, attributes or permission.
  Future<LivekitParticipant> updateParticipant(
    String room,
    String identity, {
    String? metadata,
    String? name,
    Map<String, String>? attributes,
    ParticipantPermission? permission,
  }) async => _participant(
    'UpdateParticipant',
    await _call('UpdateParticipant', {
      'room': room,
      'identity': identity,
      'metadata': ?metadata,
      'name': ?name,
      'attributes': ?attributes,
      if (permission != null) 'permission': permission.toJson(),
    }, VideoGrant(room: room, roomAdmin: true)),
  );

  /// Mutes or unmutes one of [identity]'s tracks.
  Future<void> mutePublishedTrack(
    String room,
    String identity,
    String trackSid, {
    required bool muted,
  }) async {
    await _call('MutePublishedTrack', {
      'room': room,
      'identity': identity,
      'track_sid': trackSid,
      'muted': muted,
    }, VideoGrant(room: room, roomAdmin: true));
  }

  /// Sends [data] to everyone in [room], or to [destinationIdentities], on
  /// [topic] (`lk-chat` is LiveKit's chat).
  Future<void> sendData(
    String room,
    List<int> data, {
    DataPacketKind kind = DataPacketKind.reliable,
    List<String> destinationIdentities = const [],
    String? topic,
  }) async {
    await _call('SendData', {
      'room': room,
      'data': base64.encode(data),
      'kind': kind.index,
      if (destinationIdentities.isNotEmpty)
        'destination_identities': destinationIdentities,
      'topic': ?topic,
      'nonce': base64.encode([
        for (var i = 0; i < 16; i++) _random.nextInt(256),
      ]),
    }, VideoGrant(room: room, roomAdmin: true));
  }
}
