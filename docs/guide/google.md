# Google

`daravel_google` connects an application to Google: users sign in to their
Google account and let the application use their calendar (OAuth 2.0), or
the application acts on its own through a service account; then it creates
Google Calendar events with guests and Google Meet links. User tokens are
stored in the JSON google/apiclient stores, so a Laravel application and a
Daravel one can keep them in the same column and refresh them in turn.

```bash
dart pub add daravel_google
```

```dart
// bootstrap/app.dart
import 'package:daravel_google/daravel_google.dart';

Application createApp() => Application.configure(basePath: basePath)
    .withGoogle()
    // ...
    .create();
```

```dotenv
# OAuth, for users' calendars (the names Socialite uses)
GOOGLE_CLIENT_ID=....apps.googleusercontent.com
GOOGLE_CLIENT_SECRET=...
GOOGLE_REDIRECT_URI=https://app.example.com/google/callback

# A service account, for the application's own calendar (Google's name)
GOOGLE_APPLICATION_CREDENTIALS=storage/app/google/service-account.json
GOOGLE_CALENDAR_ID=kelas@group.calendar.google.com      # as spatie/laravel-google-calendar
GOOGLE_CALENDAR_IMPERSONATE=admin@sekolah.sch.id         # optional, domain-wide delegation
```

Event times given as wall clock times are in `APP_TIMEZONE`. Boot warns
when `GOOGLE_APPLICATION_CREDENTIALS` names a file that does not exist.

## Users' calendars

A user gives the application access once, on Google's consent page:

<!-- include: packages/daravel_google/test/guide_examples_test.dart#google-oauth -->
```dart
// routes/web.dart
void googleRoutes(Router router) {
  router.get('/google/connect', (request) {
    final state = Str.random(40);
    // Keep `state` (in the user's record or a signed cookie) to check it
    // on return.
    return Response.redirect(
      Google.oauth
          .authorizationUrl(
            scopes: [
              GoogleScopes.openid,
              GoogleScopes.email,
              GoogleScopes.calendar,
            ],
            state: state,
          )
          .toString(),
    );
  });

  router.get('/google/callback', (request) async {
    final user = await request.user<User>() ?? abort(401);
    // Check the `state` query parameter against the one you kept first.
    final data = await request.validate({'code': Rules.required().string()});
    final token = await Google.oauth.exchangeCode(data.string('code'));
    user.googleCred = token.encode(); // google/apiclient's JSON
    await user.save();
    return Response.redirect('/meetings');
  });
}
```
<!-- /include -->

`authorizationUrl` asks for offline access with `prompt=consent`, so the
first exchange returns a refresh token. `GoogleToken` reads and writes the
token as google/apiclient does (`access_token`, `expires_in`, `created`,
`refresh_token`, `scope`). `Google.calendarFor` refreshes it a minute
before it expires and hands each new token to `onRefresh` to store:

<!-- include: packages/daravel_google/test/guide_examples_test.dart#google-calendar-for -->
```dart
/// The calendar of the signed-in user, refreshing their token when needed.
Future<GoogleCalendar> userCalendar(Request request) async {
  final user = await request.user<User>() ?? abort(401);
  final cred = user.googleCred;
  final token = cred == null ? null : GoogleToken.parse(cred);
  if (token == null || !token.hasScope(GoogleScopes.calendar)) {
    abort(409, 'Connect Google Calendar first.');
  }
  return Google.calendarFor(
    token,
    onRefresh: (fresh) async {
      user.googleCred = fresh.encode();
      await user.save();
    },
  );
}
```
<!-- /include -->

A guest gets a 401 (`?? abort(401)`), and a user who has not connected
the calendar, or whose token lacks its scope, a 409 with
`{"message": "Connect Google Calendar first."}`.

Requests of one worker isolate that need a refresh at the same time share
one, and each is given the new token in its `onRefresh`. Isolates and
servers share none: each of them may refresh the same token once, which
Google allows; the refresh token stays valid, and the last access token
saved is as good as the others. A refresh token
the user revoked fails with a `GoogleException` whose `reason` is
`invalid_grant`: ask the user to connect again. `Google.oauth.revoke(token)`
disconnects.

## Service accounts

A service account is the application's own Google identity: no user signs
in. It writes to calendars shared with its email address or, in Google
Workspace with domain-wide delegation, to a user's calendar as that user
(`GOOGLE_CALENDAR_IMPERSONATE`, or `subject:`):

```dart
final calendar = Google.serviceCalendar(); // GOOGLE_CALENDAR_ID
final asTeacher = Google.serviceCalendar(subject: 'guru@sekolah.sch.id');
```

The access token comes from a JWT signed with the key file's RSA key
(RS256, RFC 7523), fetched when first needed and again a minute before it
expires. The credentials are held per isolate, by scopes and subject
(`Google.serviceCredentials`), so every `serviceCalendar()` call shares
one token; each worker isolate fetches its own, like a PHP-FPM worker's
APCu cache. `GoogleServiceAccount.fromFile(path)` works without the facade.

## Events

<!-- include: packages/daravel_google/test/guide_examples_test.dart#google-event -->
```dart
final event = await calendar.create(
  CalendarEvent(
    summary: meeting.name,
    description: meeting.description,
    start: EventTime(DateTime(2026, 10, 28, 7, 30)), // 07:30 in APP_TIMEZONE
    end: EventTime(DateTime(2026, 10, 28, 9)),
    attendees: [
      for (final student in students)
        EventAttendee(student.email, displayName: student.name),
    ],
    meet: true, // a new Google Meet link
  ),
);
meeting.calendarEventId = event.id;
meeting.meetUrl = event.meetUrl;
```
<!-- /include -->

Google emails the guests (`sendUpdates: SendUpdates.all`, the default; also
`externalOnly` and `none`). A `DateTime` in UTC is an instant, and so is one
in a zone (`Clock.nowIn('Asia/Tokyo')`), whose zone the event gets unless you
name one (`EventTime(start, timeZone: 'Asia/Jakarta')`); any other is a wall
clock time in that `timeZone` or the calendar's (`APP_TIMEZONE`); `EventTime.date(day)` is an all-day event.
The `from:` and `to:` of `list` are read the same way, so "from now on" is
`from: Clock.nowUtc()`: `DateTime.now()` is the wall clock of the server.

| Call | Does |
| :-- | :-- |
| `create(event)` | adds the event; `meet: true` asks for a Meet link: `meetUrl` is null as long as Google has not made it |
| `get(id)` | one event |
| `list(from:, to:, query:)` | the events in a period, each occurrence of a recurring one, in order of start, every page; `max: 50` stops after 50 |
| `patch(id, changes)` | changes only the fields set; the guests and the Meet link stay unless set |
| `replace(id, event)` | replaces the whole event (PUT): what is left out is cleared |
| `delete(id)` | deletes it; one already deleted is fine |

Errors are `GoogleException`s with the HTTP `status` and Google's `reason`
(`notFound`, `insufficientPermissions`, `rateLimitExceeded`, ...).

## With Laravel

- **Tokens.** google/apiclient's `getAccessToken()` array and
  `GoogleToken.toJson()` are the same JSON, so a `google_cred` column
  written by either application is read and refreshed by the other.
- **Updates.** google/apiclient's `$calendar->events->update(...)` is a PUT:
  a Laravel action that rebuilds the event on every update and asks for a
  conference again gets a new Meet link each time. `patch` changes only
  what you set; `replace` is the PUT, for parity.
- **Settings.** `GOOGLE_CLIENT_ID`, `GOOGLE_CLIENT_SECRET` and
  `GOOGLE_REDIRECT_URI` are Socialite's names, `GOOGLE_CALENDAR_ID` and
  `GOOGLE_CALENDAR_IMPERSONATE` spatie/laravel-google-calendar's.

The RS256 signature of service account tokens is checked in the tests
against the public key, and was compared byte for byte with OpenSSL's for
the same key and input.
