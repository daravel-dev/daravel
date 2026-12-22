<!-- source: README.md -->
<!-- sha256:cdac7c71a3b1 -->
<img src="https://raw.githubusercontent.com/daravel-dev/daravel/main/docs/brand/png/daravel-icon-128.png" alt="Daravel" width="64" align="right">

# daravel_google

[English](https://github.com/daravel-dev/daravel/blob/main/packages/daravel_google/README.md) · Bahasa Indonesia

Google untuk [Daravel](https://pub.dev/packages/daravel): token user OAuth
2.0 yang me-refresh dirinya sendiri, service account (JWT RS256, RFC 7523),
dan Google Calendar v3 dengan tamu serta link Google Meet. Token disimpan
dalam JSON google/apiclient, sehingga aplikasi Laravel dan aplikasi Daravel
bisa memakainya bersama.

```bash
dart pub add daravel_google
```

`Application.configure(...).withGoogle()` membaca `GOOGLE_CLIENT_ID`,
`GOOGLE_CLIENT_SECRET`, dan lainnya. Kalender user, dengan token yang
disimpan saat login dan di-refresh bila perlu:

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

Event dengan tamu dan link Google Meet baru:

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

- `GoogleOAuth`: URL persetujuan (akses offline), pertukaran code, refresh,
  dan revoke; refresh yang bersamaan berbagi satu.
- `GoogleServiceAccount`: file kunci, assertion RS256 (dicek byte demi byte
  dengan OpenSSL), domain-wide delegation lewat `subject`.
- `GoogleCalendar`: create, get, list (semua halaman), patch, replace, dan
  delete event; `GoogleException` membawa `status` dan `reason` dari Google.

Dokumentasi: <https://github.com/daravel-dev/daravel/blob/main/docs/guide/id/google.md>.

## Lisensi dan merek dagang
<!-- sha256:63cab1d75554 -->

MIT. "Laravel" adalah merek dagang Laravel Holdings Inc.; "Dart", "Google",
"Google Calendar", dan "Google Meet" adalah merek dagang Google LLC. Daravel
adalah proyek independen, tidak berafiliasi dengan atau didukung oleh
mereka.
