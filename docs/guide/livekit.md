# LiveKit

[LiveKit](https://livekit.io) carries the video, audio and screen sharing
of a virtual classroom or a meeting over WebRTC; the browser or the Flutter
app connects to it with `livekit_client`. `daravel_livekit` is the server
side: it signs the access tokens those clients connect with, manages rooms
and participants through LiveKit's room service, and verifies LiveKit's
webhooks. It speaks the same protocol as LiveKit's PHP SDK
(`agence104/livekit-server-sdk`), so a Laravel and a Daravel application
can share one LiveKit server.

```bash
dart pub add daravel_livekit
```

```dart
// bootstrap/app.dart
import 'package:daravel_livekit/daravel_livekit.dart';

Application createApp() => Application.configure(basePath: basePath)
    .withLivekit()
    // ...
    .create();
```

```dotenv
LIVEKIT_URL=https://livekit.example.com   # or LIVEKIT_HOST, as older apps name it
LIVEKIT_API_KEY=...
LIVEKIT_API_SECRET=...                    # or LIVEKIT_SECRET_KEY
```

Boot warns while both are missing, and fails when the key is set but the
secret is not: an empty secret would sign tokens LiveKit refuses and verify
webhooks anyone could forge. `LivekitToken` and `LivekitWebhookReceiver`
throw `StateError` on an empty secret for the same reason.

## Tokens

A client joins a room with a token the server signs:

<!-- include: packages/daravel_livekit/test/guide_examples_test.dart#livekit-token -->
```dart
// routes/api.dart
void classRoutes(Router router) {
  router.post('/classes/{id}/join', (request) async {
    final user = await request.user<User>() ?? abort(401);
    final token = await Livekit.token(
      identity: user.uuid,
      name: user.name,
      ttl: 2.hours,
      video: VideoGrant(
        roomJoin: true,
        room: 'class-7a',
        roomAdmin: user.isTeacher,
      ),
    ).toJwt();
    return {'token': token, 'url': Livekit.config.url};
  });
}
```
<!-- /include -->

`request.user<User>()` is the signed-in user, or null for a guest, who
gets a 401 from `?? abort(401)`.

`VideoGrant` has LiveKit's fields (`roomJoin`, `room`, `roomAdmin`,
`canPublish`, `canSubscribe`, `canPublishData`, `canPublishSources`,
`hidden`, ...); a field left out is not sent, so LiveKit's default applies.
Joining needs an identity, and a token lives 4 hours unless `ttl` says
otherwise. `LivekitToken.verify(jwt, apiKey: ..., apiSecret: ...)` reads
one back.

## Rooms and participants

<!-- include: packages/daravel_livekit/test/guide_examples_test.dart#livekit-rooms -->
```dart
final rooms = Livekit.rooms;

if ((await rooms.listRooms(['class-7a'])).isEmpty) {
  await rooms.createRoom(
    'class-7a',
    maxParticipants: 40,
    metadata: '{"subject":"math"}',
  );
}
final present = await rooms.listParticipants('class-7a');
await rooms.updateParticipant(
  'class-7a',
  'student-9',
  metadata: '{"hand":true}',
);
await rooms.removeParticipant('class-7a', 'student-9');
await rooms.sendData(
  'class-7a',
  utf8.encode('{"type":"quiz"}'),
  topic: 'lk-chat',
);
await rooms.deleteRoom('class-7a');
```
<!-- /include -->

`updateParticipant(permission: ParticipantPermission(...))` replaces all
permissions of the participant: a field left out is `false` at LiveKit, so
`ParticipantPermission(canPublish: false)` alone also ends what they see and
hear. Name each one they keep, such as `canSubscribe: true`.

Each call is signed with a 10-minute token carrying only the grant it needs
(`roomCreate`, `roomList`, or `roomAdmin` on that room), as LiveKit's SDKs
do. A refusal is a `LivekitException` with Twirp's `code` (`not_found`,
`permission_denied`) and the HTTP status. A call whose connection failed
before anything was sent (refused, reset), or that LiveKit answered 502
or 503 (a node restarting), is sent again up to `retries` (2) more
times. The longest wait is `retryDelay` (200 ms), doubled each time up to 5
seconds, and each wait is a random time between half of it and all of it:
100 to 200 ms, then 200 to 400 ms. A timeout
or any other answer is final, since the call may have been processed and
`sendData` twice is two messages. The client sends through the
application's HTTP client, so `Http.fake()` stubs it in tests.

## Webhooks

LiveKit posts events (`room_started`, `room_finished`,
`participant_joined`, `participant_left`, `track_published`,
`egress_ended`, ...) signed with the API secret:

<!-- include: packages/daravel_livekit/test/guide_examples_test.dart#livekit-webhook -->
```dart
// routes/api.dart
void webhookRoutes(Router router) {
  router.post('/livekit/webhook', (request) async {
    final event = await Livekit.webhook(request);
    final room = event.room;
    if (event.event == 'room_finished' && room != null) {
      await Meeting.where(Meeting.cols.livekitRoomName.eq(room.name))
          .update({'status': 'FINISHED'});
    }
    return Response.noContent();
  });
}
```
<!-- /include -->

`Livekit.webhook` checks the `Authorization` token (signature, an `exp` that
has not passed, issued under the API key) and that its `sha256` claim is the
base64 SHA-256 of the exact body, as LiveKit's SDKs do, and, beyond them, that
the event has an id and a `created_at` within `maxAge` (five minutes, 30 s of
skew either way), since a captured webhook could otherwise be sent again for
as long as its token lives, and that the event's id was not received already
(each id is kept for as long as an event is accepted, six minutes); anything
else is a 401 `LivekitWebhookException`. An empty `LIVEKIT_API_KEY` or
`LIVEKIT_API_SECRET` is a configuration error (500), and a token's identity
may not hold control characters. There is no switch to skip that check: a
webhook route that accepts unsigned events lets anyone mark a meeting as
finished. The id is remembered when your route has answered. LiveKit sends an
event again that it got a 5xx or no answer for: after an error (400 or more)
your handler sees it again, so it should do no harm twice, and while the first
is being worked on, for 30 seconds at most, the second is a 503 with
`Retry-After`, after which LiveKit comes back.
The ids are kept in the default cache store, or in the `process`
store when each isolate has the default one for itself (`memory`); several
servers need a store they share, such as Redis.

## With Laravel

`bench/interop/livekit.sh` runs LiveKit's PHP SDK and Daravel against each
other: each verifies the other's tokens, and each accepts the other's
signed webhooks and refuses a tampered body. The tests run against a
LiveKit server in development mode, which accepts Daravel's join tokens.
Egress and ingress, and SIP grants, are not covered yet.
