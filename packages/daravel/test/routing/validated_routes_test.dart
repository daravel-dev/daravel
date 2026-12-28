import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

final class SaveNoteRequest extends FormRequest<SaveNoteInput> {
  const SaveNoteRequest();

  static const title = Field<String>('title');
  static const stars = Field<int?>('stars');

  @override
  bool authorize(Request request) => request.header('x-deny') == null;

  @override
  Map<String, Object> rules(Request request) => {
    title: [Rules.required(), Rules.string()],
    stars: [Rules.nullable(), Rules.integer()],
  };
}

/// A form of another input, which everybody may send.
final class SaveTagRequest extends FormRequest<ValidatedData> {
  const SaveTagRequest();

  @override
  Map<String, Object> rules(Request request) => {'tag': 'required'};
}

extension type const SaveNoteInput(ValidatedData _data)
    implements ValidatedData {
  String get title => _data.field(SaveNoteRequest.title);
  int? get stars => _data.field(SaveNoteRequest.stars);
}

/// `Router.postValidated` and its relatives (W9.5): the form request runs
/// before the handler (403, 422), the handler gets the typed input, and
/// the route carries the form for OpenAPI as `.validates` does.
void main() {
  late Application app;
  late RouteEntry posted;

  Future<Object?> echo(Request request, SaveNoteInput data) async =>
      <String, Object?>{
        'method': request.method,
        'title': data.title,
        'stars': data.stars,
      };

  setUp(() async {
    app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withRouting(
          api: (r) {
            posted = r.postValidated('/notes', const SaveNoteRequest(), echo);
            r.putValidated('/notes/1', const SaveNoteRequest(), echo);
            r.patchValidated('/notes/1', const SaveNoteRequest(), echo);
            r.deleteValidated('/notes/1', const SaveNoteRequest(), echo);
          },
        )
        .create();
    await app.boot();
  });

  tearDown(() => app.shutdown());

  Future<HttpResponseLike> send(
    String method, {
    Map<String, Object?> json = const {'title': 'Hi', 'stars': '4'},
    Map<String, String>? headers,
  }) async {
    final response = await app.handle(
      Request.fake(
        method: method,
        path: method == 'POST' ? '/api/notes' : '/api/notes/1',
        json: json,
        headers: headers,
      ),
    );
    return (status: response.status, body: await response.bodyText());
  }

  test('every verb hands the handler the typed input', () async {
    for (final method in ['POST', 'PUT', 'PATCH', 'DELETE']) {
      final ok = await send(method);
      expect(ok.status, 200, reason: method);
      expect(ok.body, '{"method":"$method","title":"Hi","stars":4}');
    }
  });

  test('the form request answers 422 and 403 before the handler', () async {
    final invalid = await send('POST', json: {'title': ''});
    expect(invalid.status, 422);
    expect(invalid.body, contains('The title field is required.'));
    final forbidden = await send('POST', headers: {'x-deny': '1'});
    expect(forbidden.status, 403);
  });

  test('the route carries its form request, as .validates does', () {
    expect(posted.formRequest, isA<SaveNoteRequest>());
  });

  // The handler reads the input of its own form, and only that one's
  // authorize() guards it.
  test('no other form request takes the place of the one it was given', () {
    final router = Router();
    Future<Object?> handler(Request request, SaveNoteInput data) async => null;
    const form = SaveNoteRequest();
    for (final (method, route) in [
      ('POST', router.postValidated('/notes', form, handler)),
      ('PUT', router.putValidated('/notes', form, handler)),
      ('PATCH', router.patchValidated('/notes', form, handler)),
      ('DELETE', router.deleteValidated('/notes', form, handler)),
    ]) {
      expect(
        () => route.validates(const SaveTagRequest()),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            allOf(
              contains('$method /notes'),
              contains('SaveNoteRequest'),
              contains('SaveTagRequest'),
            ),
          ),
        ),
      );
      expect(route.formRequest, same(form));
      expect(route.validates(form), same(route), reason: 'the same one');
      // Another object of the same class has the same input.
      final again = _saveNote();
      expect(route.validates(again).formRequest, same(again));
    }
    // Of a route that reads request.validated() the last one counts.
    final plain = router.post('/tags', (request) => null).validates(form);
    expect(
      plain.validates(const SaveTagRequest()).formRequest,
      isA<SaveTagRequest>(),
    );
  });
}

SaveNoteRequest _saveNote() => SaveNoteRequest();

typedef HttpResponseLike = ({int status, String body});
