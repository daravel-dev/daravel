<img src="https://raw.githubusercontent.com/daravel-dev/daravel/main/docs/brand/png/daravel-icon-128.png" alt="Daravel" width="64" align="right">

# daravel_google

English · [Bahasa Indonesia](https://github.com/daravel-dev/daravel/blob/main/packages/daravel_google/README.id.md)

Google for [Daravel](https://pub.dev/packages/daravel): OAuth 2.0 user
tokens that refresh themselves, service accounts (RS256 JWT, RFC 7523) and
Google Calendar v3 with guests and Google Meet links. Tokens are stored in
google/apiclient's JSON, so a Laravel and a Daravel application can share
them.

```bash
dart pub add daravel_google
```

`Application.configure(...).withGoogle()` reads `GOOGLE_CLIENT_ID`,
`GOOGLE_CLIENT_SECRET` and the rest. A user's calendar, with the token
stored at sign-in, refreshed when needed:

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

An event with guests and a new Google Meet link:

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

- `GoogleOAuth`: the consent URL (offline access), the code exchange,
  refresh and revoke; concurrent refreshes share one.
- `GoogleServiceAccount`: the key file, an RS256 assertion (checked
  byte for byte against OpenSSL), domain-wide delegation with `subject`.
- `GoogleCalendar`: create, get, list (every page), patch, replace and
  delete events; `GoogleException` carries Google's `status` and `reason`.

Documentation: <https://github.com/daravel-dev/daravel/blob/main/docs/guide/google.md>.

## License and trademarks

MIT. "Laravel" is a trademark of Laravel Holdings Inc.; "Dart", "Google",
"Google Calendar" and "Google Meet" are trademarks of Google LLC. Daravel
is an independent project, not affiliated with or endorsed by any of them.
