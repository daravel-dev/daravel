// The code of the "Laravel ↔ Daravel at a glance" table of README.md and
// README.id.md. The regions marked `#region showcase-*` compile and run
// here, and the last test fails when a code block of the table differs
// from its region, so the first code a reader sees is code that works.
// The code tabs of daravel.dev show the same regions (tool/docs/landing.dart
// reads them when it builds the site).
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:markdown/markdown.dart' as md;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

// -- Models, with some of the members `dartisan model:sync` writes: typed
// -- columns, relation tokens and `createWith` ------------------------------

final class User extends Model with AuthenticatableModel {
  static final ModelDefinition<User> definition = ModelDefinition<User>(
    table: 'users',
    factory: User.new,
    fillable: ['name', 'email', 'active'],
    casts: {'active': Cast.boolean},
    relations: {
      'posts': () =>
          HasMany<Post>(() => Post.definition, foreignKey: 'user_id'),
      'roles': () => BelongsToMany<Role>(
        () => Role.definition,
        pivotTable: 'role_user',
        foreignPivotKey: 'user_id',
        relatedPivotKey: 'role_id',
      ),
    },
  );

  @override
  ModelDefinition<User> get modelDefinition => User.definition;

  static ModelQuery<User> query() => definition.query();

  static const cols = (
    id: ModelColumn<User, int>('id'),
    name: ModelColumn<User, String>('name'),
    email: ModelColumn<User, String>('email'),
    active: ModelColumn<User, bool>('active'),
  );

  static const rels = (
    posts: RelationToken<User, Post>('posts'),
    roles: RelationToken<User, Role>('roles'),
  );

  int get id => getAttr('id');

  static Future<User> createWith({
    required String name,
    required String email,
    bool? active,
  }) => definition.query().create(<String, Object?>{
    'name': name,
    'email': email,
    'active': ?active,
  });
}

final class Role extends Model {
  static final ModelDefinition<Role> definition = ModelDefinition<Role>(
    table: 'roles',
    factory: Role.new,
    fillable: ['name'],
    timestamps: false,
  );

  @override
  ModelDefinition<Role> get modelDefinition => Role.definition;

  static Future<Role> createWith({required String name}) =>
      definition.query().create(<String, Object?>{'name': name});
}

final class Post extends Model {
  static final ModelDefinition<Post> definition = ModelDefinition<Post>(
    table: 'posts',
    factory: Post.new,
    fillable: ['user_id', 'title', 'body'],
    relations: {
      'comments': () =>
          HasMany<Comment>(() => Comment.definition, foreignKey: 'post_id'),
    },
    observers: [const PostObserver()],
  );

  @override
  ModelDefinition<Post> get modelDefinition => Post.definition;

  static const rels = (comments: RelationToken<Post, Comment>('comments'));

  int get id => getAttr('id');
  String get title => getAttr('title');
  String get body => getAttr('body');

  static Future<Post> createWith({
    required String title,
    required String body,
    int? userId,
  }) => definition.query().create(<String, Object?>{
    'title': title,
    'body': body,
    'user_id': ?userId,
  });
}

/// The relations of [Post] after any relation path that ends at one: the
/// path, then `comments` (as `dartisan model:sync` writes it).
extension PostRelationPath<Root extends Model> on RelationToken<Root, Post> {
  /// The path, then `comments`: `<path>.comments`.
  RelationToken<Root, Comment> get comments => nested(Post.rels.comments);
}

final class Comment extends Model {
  static final ModelDefinition<Comment> definition = ModelDefinition<Comment>(
    table: 'comments',
    factory: Comment.new,
    fillable: ['post_id', 'body'],
  );

  @override
  ModelDefinition<Comment> get modelDefinition => Comment.definition;

  static Future<Comment> createWith({
    required int postId,
    required String body,
  }) => definition.query().create(<String, Object?>{
    'post_id': postId,
    'body': body,
  });
}

final class Order extends Model {
  static final ModelDefinition<Order> definition = ModelDefinition<Order>(
    table: 'orders',
    factory: Order.new,
    fillable: ['user_id', 'total'],
    observers: [const OrderObserver()],
  );

  @override
  ModelDefinition<Order> get modelDefinition => Order.definition;

  int get id => getAttr('id');

  static Future<Order> createWith({required int total, required int userId}) =>
      definition.query().create(<String, Object?>{
        'total': total,
        'user_id': userId,
      });
}

/// An order without a total fails, after its row is written: what is left
/// of it then is the business of the transaction around it.
final class OrderObserver extends ModelObserver<Order> {
  const OrderObserver();

  @override
  Future<bool?> created(Order model) async {
    if (model.getAttr<int>('total') <= 0) {
      throw StateError('An order needs a total.');
    }
    return null;
  }
}

/// A new post is published by a queued job.
final class PostObserver extends ModelObserver<Post> {
  const PostObserver();

  @override
  Future<bool?> created(Post model) async {
    await Queue.dispatch(PublishPost(model.id));
    return null;
  }
}

final class CreateShowcaseTables extends Migration {
  const CreateShowcaseTables();

  @override
  String get name => '2026_01_01_000000_create_showcase_tables';

  @override
  Future<void> up(SchemaBuilder schema) async {
    await schema.create('users', (table) {
      table.id();
      table.string('name');
      table.string('email').unique();
      table.boolean('active').defaultTo(true);
      table.timestamps();
    });
    await schema.create('roles', (table) {
      table.id();
      table.string('name');
    });
    await schema.create('role_user', (table) {
      table.integer('user_id');
      table.integer('role_id');
    });
    await schema.create('posts', (table) {
      table.id();
      table.integer('user_id').nullable();
      table.string('title');
      table.text('body');
      table.timestamps();
    });
    await schema.create('comments', (table) {
      table.id();
      table.integer('post_id');
      table.text('body');
      table.timestamps();
    });
    await schema.create('orders', (table) {
      table.id();
      table.integer('user_id');
      table.integer('total');
      table.timestamps();
    });
  }

  @override
  Future<void> down(SchemaBuilder schema) async {
    for (final table in const [
      'orders',
      'comments',
      'posts',
      'role_user',
      'roles',
      'users',
    ]) {
      await schema.dropIfExists(table);
    }
  }
}

// -- The typed form request; the getters of its input are the ones
// -- `dartisan request:sync` writes ----------------------------------------

final class StorePostRequest extends FormRequest<StorePostInput> {
  const StorePostRequest();

  static const title = Field<String>('title');
  static const body = Field<String>('body');

  @override
  Map<String, Object> rules(Request request) => {
    title: [Rules.required(), Rules.string(), Rules.max(120)],
    body: [Rules.required(), Rules.string()],
  };
}

extension type const StorePostInput(ValidatedData _data)
    implements ValidatedData {
  String get title => _data.field(StorePostRequest.title);
  String get body => _data.field(StorePostRequest.body);
}

final class PostResource extends JsonResource<Post> {
  PostResource(super.resource);

  static const Map<String, Object?> schema = {
    'type': 'object',
    'properties': {
      'id': {'type': 'integer'},
      'title': {'type': 'string'},
      'body': {'type': 'string'},
    },
  };

  @override
  Map<String, Object?> toArray(Request? request) => {
    'id': resource.id,
    'title': resource.title,
    'body': resource.body,
  };
}

final class PostController {
  const PostController();

  // #region showcase-routes-handler
  Future<Object?> store(Request request, StorePostInput data) async {
    final post = await Post.createWith(title: data.title, body: data.body);

    return PostResource(post); // 201 Created
  }

  // #endregion showcase-routes-handler
}

final class SearchController {
  const SearchController();

  Future<Object?> index(Request request) async => {
    'query': request.queryInput['q'],
  };
}

final class PublishPost extends Job {
  const PublishPost(this.postId);

  final int postId;

  @override
  String get jobName => 'publish-post';

  @override
  Map<String, Object?> toJson() => {'post_id': postId};

  @override
  Future<void> handle(JobContext ctx) async {}
}

final class SendReceipt extends Job {
  const SendReceipt(this.orderId);

  final int orderId;

  @override
  String get jobName => 'send-receipt';

  @override
  Map<String, Object?> toJson() => {'order_id': orderId};

  /// The orders whose receipt was sent, in order.
  static final List<int> sent = <int>[];

  @override
  Future<void> handle(JobContext ctx) async => sent.add(orderId);
}

// #region showcase-job
final class SendWelcomeEmail extends Job {
  const SendWelcomeEmail(this.userId);

  final int userId;

  @override
  String get jobName => 'send-welcome-email';

  @override
  int get tries => 3;

  @override
  List<Duration> get backoff => [10.seconds, 60.seconds];

  @override
  Map<String, Object?> toJson() => {'user_id': userId};

  @override
  Future<void> handle(JobContext ctx) async {
    // ...
  }
}
// #endregion showcase-job

final class PruneTokens extends Job {
  const PruneTokens();

  @override
  String get jobName => 'prune-tokens';

  @override
  Map<String, Object?> toJson() => {};

  @override
  Future<void> handle(JobContext ctx) async {}
}

abstract final class Stats {
  static int computed = 0;

  static Future<Map<String, int>> compute() async {
    computed++;
    return {'posts': await Post.definition.query().count()};
  }
}

abstract final class Report {
  static int built = 0;

  /// Whether another caller could take the `report` lock during a build.
  static bool? lockWasFree;

  static Future<void> build() async {
    built++;
    final other = Cache.lock('report');
    final free = await other.acquire();
    if (free) {
      await other.release();
    }
    lockWasFree = free;
  }
}

Future<void> placeOrder(User user, ({int total}) data) async {
  // #region showcase-transactions
  await DB.transaction(() async {
    final order = await Order.createWith(total: data.total, userId: user.id);

    // Dispatched after the outer commit.
    await Queue.dispatch(SendReceipt(order.id)).onQueue('emails');
  });
  // #endregion showcase-transactions
}

void apiRoutes(Router router) {
  const posts = PostController();
  const search = SearchController();
  // #region showcase-routes
  router
      .postValidated('/posts', const StorePostRequest(), posts.store)
      .middleware([Mw.auth(), Mw.throttle('posts')])
      .returns(PostResource.schema, name: 'Post');
  // #endregion showcase-routes

  // #region showcase-throttle
  router.get('/search', search.index).middleware([
    Mw.throttleLimit(maxAttempts: 60),
  ]);
  // #endregion showcase-throttle
}

// #region showcase-bootstrap
// bootstrap/app.dart
Application createApp() =>
    Application.configure(basePath: '.')
        .withRouting(api: apiRoutes, health: '/up')
        .withMiddleware((m) => m.use(const [RequestIdMiddleware()]))
        .withSchedule((s) => s.job(const PruneTokens()).daily())
        .create();
// #endregion showcase-bootstrap

/// The application of the tests: the routes of the table, in memory.
Application createTestApp() =>
    Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withMigrations(const [
          CreateShowcaseTables(),
          CreatePersonalAccessTokensTable(),
        ])
        .withJobs([
          JobDefinition(
            'publish-post',
            (json) => PublishPost(json['post_id']! as int),
          ),
          JobDefinition(
            'send-receipt',
            (json) => SendReceipt(json['order_id']! as int),
          ),
        ])
        .withAuth(
          (auth) => auth.token<User>(
            'token',
            ModelUserProvider<User>(User.definition),
          ),
        )
        .withRateLimits((limiter) {
          limiter.define(
            'posts',
            (request) => Limit.perMinute(30).by(request.ip),
          );
        })
        .withRouting(api: apiRoutes, apiPrefix: '/api')
        .create();

/// The Dart code blocks of the section [heading] of [readme], in order, as
/// a Markdown renderer shows them.
///
/// The README is parsed (CommonMark with GitHub's extensions), and the
/// section is held to one shape, so that nothing in it can show code the
/// comparison does not see:
///
/// - the heading is there once, at the top level of the document;
/// - then paragraphs of plain words, with emphasis, links and code spans;
/// - then the comparison table: its HTML frame and, a row, one `php` and
///   one `dart` code block;
/// - then the next heading (or the end of the file): ASCII with a letter
///   or a digit in it; emphasis, a link and a code span are fine in it.
///
/// HTML comments are left out before anything is looked at. On lines of
/// their own and inside the frame of the table that is everything from
/// `<!--` to the first `-->`. Inside a line of a sentence (not at its
/// start, where a comment opens an HTML block) and on the two heading
/// lines it is a comment as GitHub reads one there, with what stands in
/// it: a lone `<!-- x --->`, whose text ends with a hyphen, is not one;
/// GitHub shows it as text, and here it is not left out either, so the
/// check fails. This follows GitHub for the comments people write. It is
/// not GitHub's parser: a form made to differ (`<!-->x-->` on a line of
/// its own is left out whole here, GitHub shows `x-->`) is not looked for.
/// Anything else in the section fails: a list, a quote, a note, an image, a
/// subsection, other HTML, a code block outside a row. Three things fail
/// anywhere in the README, because this parser and GitHub's renderer read
/// the lines around them differently: white space that is no space, tab or
/// line feed, the seven characters nobody sees that are listed below, and
/// a line that starts as a footnote definition does.
///
/// This is a guard against drift: an edit of the README or of the tested
/// code that leaves the other behind. It is not a proof against an author
/// who means to deceive, who could also edit this test. What it does not
/// see: code in other sections, which the README does not say is run; a
/// README whose author hides this section (in a collapsed element before
/// it, say) and shows a copy under another heading; and text written so
/// that this parser and GitHub's take it for different things in a way
/// the three rules above do not catch.
List<String> tableCells(String readme, String name, String heading) {
  // All that Dart takes for white space other than a space, a tab and a
  // line feed (the caller reads CRLF as a line feed), and seven characters
  // nobody sees, built from code points: a parser may end a line, a fence
  // or a heading at one where GitHub's does not.
  final unseen = String.fromCharCodes(const [
    0x85, 0x3164, 0x200b, 0x200c, 0x200d, 0x200e, 0x200f, //
  ]);
  final odd = RegExp('${r'[^\S \t\n]'}|[$unseen]');
  if (odd.firstMatch(readme) case final found?) {
    final before = readme.substring(0, found.start);
    final line = '\n'.allMatches(before).length + 1;
    final column = found.start - before.lastIndexOf('\n');
    final code = found.group(0)!.codeUnitAt(0).toRadixString(16).toUpperCase();
    fail(
      '$name, line $line, column $column, holds the character '
      'U+${code.padLeft(4, '0')}, which is no space, tab or line feed (a '
      'no-break space, a zero-width character, a carriage return on its '
      'own, a byte order mark): a renderer may read the lines around it '
      'differently from this check. Replace it by a plain space or remove '
      'it.',
    );
  }
  // The parser drops a footnote definition nothing refers to, with every
  // line it took into it, before this check sees the document.
  final footnote = RegExp(r'^ {0,3}\[\^', multiLine: true);
  if (footnote.firstMatch(readme) case final found?) {
    final line = '\n'.allMatches(readme.substring(0, found.start)).length + 1;
    fail(
      '$name, line $line, starts with `[^`, as a footnote definition does: '
      'this check cannot see what a renderer shows of one. Write the note '
      'as a sentence, or indent the line if it is code.',
    );
  }
  final nodes = md.Document(
    extensionSet: md.ExtensionSet.gitHubWeb,
    encodeHtml: false,
  ).parse(readme);
  final tag = RegExp('<[A-Za-z/!?]');
  // An HTML comment in an HTML block: from `<!--` to the first `-->`.
  final comment = RegExp(r'<!--[\s\S]*?-->');
  // What GitHub takes for a comment inside a line of text (the rule of
  // cmark's scanner): `<!-->`, `<!--->`, or `<!--`, then any number of: a
  // character that is no hyphen, a hyphen and a character that is no
  // hyphen, or two hyphens and a character that is not `>`; then `-->`.
  // In `<!-- x --->` the three hyphens are taken together and `>` is
  // left over: no comment.
  final inlineComment = RegExp(r'<!--(?:>|->|(?:[^-]|-[^-]|--[^>])*-->)');
  // Inside such a stretch a browser ends the comment at the first `-->` or
  // `--!>` and shows the rest.
  final browserComment = RegExp(r'<!--[\s\S]*?--!?>');
  const inline = {'code', 'em', 'strong', 'del', 'a'};
  // While comments are looked for, three things stand as one character of
  // the private use area each, so that they are not searched as text: a
  // code span (its text is not read as Markdown or HTML), anything that
  // is neither words, emphasis nor a link (an image, a line break), and
  // the two ends of an emphasis or a link (`a<*b*` shows a `<` and a
  // slanted b: no tag).
  const marks = 0x800;
  String codeMark(int index) => String.fromCharCode(0xE000 + index);
  String otherMark(int index) => String.fromCharCode(0xE000 + marks + index);
  final edge = String.fromCharCode(0xF8FF);
  final privateUse = RegExp(
    '[${String.fromCharCode(0xE000)}-${String.fromCharCode(0xF8FF)}]',
  );
  // The text of a paragraph or a heading in one piece. The parser makes
  // several nodes of a comment it does not take for one (it takes none
  // that holds `--`) when Markdown stands in it, so a comment is looked
  // for across the nodes.
  String flat(
    Iterable<md.Node> nodes,
    List<String> codes,
    List<String> others,
  ) {
    final text = StringBuffer();
    for (final node in nodes) {
      switch (node) {
        case md.Element(tag: 'code'):
          text.write(codeMark(codes.length));
          codes.add(node.textContent);
        case md.Element() when inline.contains(node.tag):
          text
            ..write(edge)
            ..write(flat(node.children ?? const [], codes, others))
            ..write(edge);
        case md.Element():
          text.write(otherMark(others.length));
          others.add(node.tag);
        default:
          text.write(node.textContent);
      }
      if (codes.length >= marks || others.length >= marks) {
        fail(
          'A paragraph or a heading of $name holds $marks code spans, or '
          'as many images and line breaks: more than this check reads.',
        );
      }
    }
    return text.toString();
  }

  // [text] without the comments GitHub hides inside a line.
  String shown(String text) => text.replaceAllMapped(inlineComment, (match) {
    final found = match[0]!;
    return found == '<!-->' || found == '<!--->'
        ? ''
        : found.replaceAll(browserComment, '');
  });
  // The tag of the first thing in [text] that is neither words, emphasis
  // nor a link, or null.
  String? other(String text, List<String> others) {
    for (final (index, tag) in others.indexed) {
      if (text.contains(otherMark(index))) {
        return tag;
      }
    }
    return null;
  }

  // [text] as a reader sees it: its code spans back in place (between
  // [tick]s), the other marks gone.
  String plainText(String text, List<String> codes, {String tick = ''}) {
    var whole = text;
    for (final (index, code) in codes.indexed) {
      whole = whole.replaceAll(codeMark(index), '$tick$code$tick');
    }
    return whole.replaceAll(privateUse, '');
  }

  // What a heading shows, and whether it is words alone (emphasis, a link
  // and a code span are words).
  ({String text, bool plain}) headingText(md.Element heading) {
    if (privateUse.hasMatch(heading.textContent)) {
      // A character this check uses as a mark: not read.
      return (text: heading.textContent, plain: false);
    }
    final codes = <String>[];
    final others = <String>[];
    final text = shown(flat(heading.children ?? const [], codes, others));
    return (
      text: plainText(text, codes).replaceAll(RegExp(' +'), ' ').trim(),
      plain: other(text, others) == null && !tag.hasMatch(text),
    );
  }

  final title = heading.replaceFirst(RegExp('^#+ '), '');
  final starts = [
    for (final (at, node) in nodes.indexed)
      if (node is md.Element &&
          node.tag == 'h2' &&
          headingText(node).text == title)
        at,
  ];
  if (starts.length != 1) {
    fail(
      '$name must show the section "$heading" once, as a heading with '
      'these words alone (a comment GitHub hides may stand on its line); '
      'this check finds such a heading ${starts.length} times.',
    );
  }
  var end = starts.single + 1;
  while (end < nodes.length &&
      !(nodes[end] is md.Element &&
          const {'h1', 'h2'}.contains((nodes[end] as md.Element).tag))) {
    end++;
  }
  if (end < nodes.length) {
    // A heading nobody can see would let more code follow the table.
    final (:text, :plain) = headingText(nodes[end] as md.Element);
    if (!plain) {
      fail(
        'The heading after the section "$heading" of $name ("$text") holds '
        'something else than words: HTML, an image, a line break, a '
        'character of the private use area, or a "<" a renderer may take '
        'for HTML. It must be words (emphasis, a link and a code span are '
        'fine), so that a reader sees where this section ends.',
      );
    }
    if (!RegExp(r'^[\x20-\x7E]*[A-Za-z0-9][\x20-\x7E]*$').hasMatch(text)) {
      fail(
        'The heading after the section "$heading" of $name is "$text". It '
        'must be one line of ASCII with a letter or a digit in it, so that '
        'a reader sees where this section ends.',
      );
    }
  }

  // The frame of the table: what the HTML of the section is made of.
  final frame = RegExp(
    r'</?(?:table|tr|td)>|<th width="50%">(?:Laravel \(PHP\)|Daravel \(Dart\))</th>',
  );
  Never refuse(String what) => fail(
    'The section "$heading" of $name holds $what. Besides paragraphs of '
    'plain words it holds the comparison table alone, so that every code '
    'block in it is compared with what runs.',
  );
  // What a person typed, for the element the parser made of it.
  String typed(String element) => switch (element) {
    'br' =>
      'a hard line break (two spaces or a backslash at the end of a line)',
    'img' => 'an image',
    'ul' || 'ol' => 'a list',
    'blockquote' => 'a quote (a line that starts with ">")',
    'div' => 'a note (`> [!NOTE]` and the like)',
    'hr' => 'a horizontal rule',
    'table' => 'a Markdown table',
    'h1' || 'h2' || 'h3' || 'h4' || 'h5' || 'h6' => 'a subsection heading',
    'sup' => 'a footnote reference',
    _ => '<$element>',
  };
  void words(md.Element paragraph) {
    if (privateUse.hasMatch(paragraph.textContent)) {
      refuse(
        'a character of the private use area (U+E000 to U+F8FF) in a '
        'paragraph',
      );
    }
    final codes = <String>[];
    final others = <String>[];
    final text = shown(flat(paragraph.children ?? const [], codes, others));
    if (other(text, others) case final element?) {
      refuse('${typed(element)} in a paragraph');
    }
    final at = tag.firstMatch(text)?.start;
    if (at != null) {
      final from = at < 60 ? 0 : at - 60;
      final to = at + 60 > text.length ? text.length : at + 60;
      final near = plainText(text.substring(from, to), codes, tick: '`').trim();
      refuse(
        'a "<" a renderer may take for HTML (near "$near"); write such '
        'text in a code span',
      );
    }
  }

  // The section as a line of kinds: p, html (the frame) and pre.
  final kinds = StringBuffer();
  final html = StringBuffer();
  final blocks = <(String, String)>[];
  for (final node in nodes.sublist(starts.single + 1, end)) {
    switch (node) {
      case md.Element(tag: 'p'):
        words(node);
        kinds.write('p');
      case md.Element(tag: 'pre'):
        final code = node.children?.whereType<md.Element>().firstOrNull;
        final language = (code?.attributes['class'] ?? '').replaceFirst(
          'language-',
          '',
        );
        final text = node.textContent;
        blocks.add((
          language,
          text.endsWith('\n') ? text.substring(0, text.length - 1) : text,
        ));
        kinds.write(language == 'php' ? 'P' : (language == 'dart' ? 'D' : '?'));
      case md.Text() when node.text.replaceAll(comment, '').trim().isEmpty:
        break; // Blank, or HTML comments only.
      case md.Text()
          when node.text
              .replaceAll(comment, '')
              .replaceAll(frame, '')
              .trim()
              .isEmpty:
        html.write(node.text.replaceAll(comment, ''));
        kinds.write('h');
      case md.Text():
        final other = node.text
            .replaceAll(comment, '')
            .replaceAll(frame, '')
            .trim()
            .replaceAll(RegExp(r'\s*\n\s*'), ' ');
        refuse(
          'HTML that is not the frame of the comparison table, or text a '
          'renderer reads as part of an HTML block '
          '("${other.length > 120 ? other.substring(0, 120) : other}"). If '
          'this is text or a code block on the line right after a table '
          'tag or after a comment, put a blank line between them',
        );
      case md.Element():
        refuse(typed(node.tag));
      default:
        refuse('${node.runtimeType}');
    }
  }
  // Paragraphs, then the table: frame, php, frame, dart for each row, and
  // the frame that closes it. Nothing after it. A blank line inside the
  // frame splits it into two pieces of HTML and changes nothing a reader
  // sees, so each frame is one piece or more.
  if (!RegExp(r'^p*(?:h+Ph+D)+h+$').hasMatch('$kinds')) {
    final order = '$kinds'
        .replaceAll(RegExp('h+'), 'h')
        .split('')
        .map(
          (kind) => switch (kind) {
            'p' => 'paragraph',
            'h' => 'table HTML',
            'P' => 'php block',
            'D' => 'dart block',
            _ => 'code block in another language',
          },
        );
    refuse(
      'its parts in an order that is not: paragraphs, then the table with '
      'one `php` and one `dart` code block a row, and nothing after the '
      'table. A paragraph or a code block after `</table>`, a code block '
      'before the table, or a block that is not `php` or `dart` gives '
      'this. The order found: ${order.join(', ')}',
    );
  }
  final frames = frame.allMatches('$html').map((m) => m.group(0)!).join();
  const row = '<tr><td></td><td></td></tr>';
  final expected =
      '<table><tr><th width="50%">Laravel (PHP)</th>'
      '<th width="50%">Daravel (Dart)</th></tr>'
      '${row * (blocks.length ~/ 2)}</table>';
  if (frames != expected) {
    refuse('a table whose frame is not a header and one row a pair of cells');
  }
  return [
    for (final (at, (_, code)) in blocks.indexed)
      if (at.isOdd) code,
  ];
}

/// Where the cell [shown] in a README and the [code] the suite runs first
/// differ, with white space made visible: a trailing space and a tab look
/// like nothing in a plain print of the two.
String firstDifference(String shown, String code) {
  String visible(String? line) => line == null
      ? '(no such line)'
      : '"${line.replaceAll(' ', '·').replaceAll('\t', '→')}"';
  final left = shown.split('\n');
  final right = code.split('\n');
  for (var at = 0; at < left.length || at < right.length; at++) {
    final readme = at < left.length ? left[at] : null;
    final tested = at < right.length ? right[at] : null;
    if (readme != tested) {
      return 'They first differ at line ${at + 1} of the cell (· is a '
          'space, → a tab):\n'
          '  README: ${visible(readme)}\n'
          '  tested: ${visible(tested)}';
    }
  }
  return 'They do not differ.';
}

/// The lines of [region] in [source], without their common indentation and
/// without blank lines at either end.
String regionOf(String source, String region, String path) {
  final lines = source.split('\n').map((l) => l.trimRight()).toList();
  final start = lines.indexOf(
    lines.firstWhere(
      (l) => l.trim() == '// #region $region',
      orElse: () => fail('No region [$region] in $path.'),
    ),
  );
  final end = lines.indexWhere((l) => l.trim() == '// #endregion $region');
  if (end <= start) {
    fail(
      'Region [$region] in $path has no `// #endregion $region` after its '
      '`// #region $region`.',
    );
  }
  var body = lines.sublist(start + 1, end);
  while (body.isNotEmpty && body.first.isEmpty) {
    body = body.sublist(1);
  }
  while (body.isNotEmpty && body.last.isEmpty) {
    body = body.sublist(0, body.length - 1);
  }
  if (body.isEmpty) {
    fail('Region [$region] in $path is empty.');
  }
  final indent = body
      .where((l) => l.isNotEmpty)
      .map((l) => l.length - l.trimLeft().length)
      .reduce((a, b) => a < b ? a : b);
  return body.map((l) => l.isEmpty ? l : l.substring(indent)).join('\n');
}

void main() {
  late Application app;
  late TestClient client;

  setUp(() async {
    Stats.computed = 0;
    Report.built = 0;
    Report.lockWasFree = null;
    SendReceipt.sent.clear();
    app = createTestApp();
    await app.boot();
    await app.run(() => App.make<Migrator>().run());
    client = TestClient(app);
  });
  tearDown(() => app.shutdown());

  test('routes and validation: a typed input, 201, 422 and 401', () async {
    final user = await app.run(
      () => User.createWith(name: 'Ana', email: 'ana@example.com'),
    );
    await app.run(() async => Queue.fake());

    (await client.post(
      '/api/posts',
      json: {'title': 'Hello', 'body': 'World'},
    )).assertUnauthorized();

    (await client.actingAs(user).post('/api/posts', json: {'title': 'Hello'}))
        .assertStatus(422)
        .assertJsonPath('errors.body.0', 'The body field is required.');

    (await client
            .actingAs(user)
            .post('/api/posts', json: {'title': 'x' * 121, 'body': 'World'}))
        .assertStatus(422)
        .assertJsonPath(
          'errors.title.0',
          'The title field must not be greater than 120 characters.',
        );

    (await client
            .actingAs(user)
            .post('/api/posts', json: {'title': 'Hello', 'body': 'World'}))
        .assertCreated()
        .assertJsonPath('data.title', 'Hello')
        .assertJsonPath('data.body', 'World');
  });

  test('routes: the limiter `posts` and the documented response', () async {
    final user = await app.run(
      () => User.createWith(name: 'Ana', email: 'ana@example.com'),
    );
    await app.run(() async => Queue.fake());
    Future<TestResponse> store() => client
        .actingAs(user)
        .post('/api/posts', json: {'title': 'Hello', 'body': 'World'});

    // `Mw.throttle('posts')`: the limiter of that name, 30 a minute.
    for (var i = 0; i < 30; i++) {
      (await store()).assertCreated();
    }
    (await store()).assertStatus(429);

    final route = await app.run(
      () async => App.make<Router>().routes.singleWhere(
        (route) => route.path.endsWith('/posts'),
      ),
    );
    expect(route.declaredResponse?.schema, PostResource.schema);
    expect(route.declaredResponse?.name, 'Post');
  });

  test('models and relations: typed columns, relation paths, sync', () async {
    await app.run(() async {
      final user = await User.createWith(name: 'Ana', email: 'ana@example.com');
      final other = await User.createWith(
        name: 'Cici',
        email: 'cici@example.com',
      );
      await User.createWith(
        name: 'Budi',
        email: 'budi@example.com',
        active: false,
      );
      for (final name in const ['reader', 'author', 'editor']) {
        await Role.createWith(name: name);
      }
      Queue.fake();
      final post = await Post.createWith(
        title: 'Hello',
        body: 'World',
        userId: user.id,
      );
      await Comment.createWith(postId: post.id, body: 'First');
      await Comment.createWith(postId: post.id, body: 'Second');
      for (final title in const ['One', 'Two']) {
        await Post.createWith(title: title, body: 'Text', userId: other.id);
      }
      // The roles held before the sync: it detaches 1, from this user only.
      for (final (userId, roleId) in [
        (user.id, 1),
        (user.id, 2),
        (other.id, 1),
      ]) {
        await DB.table('role_user').insert({
          'user_id': userId,
          'role_id': roleId,
        });
      }

      // #region showcase-models
      final users = await User.query()
          .with_([User.rels.posts.comments])
          .withCount(User.rels.posts)
          .where(User.cols.active.eq(true))
          .paginate();

      await user.sync('roles', [2, 3]);
      // #endregion showcase-models

      // The active users only, each with the count of its own posts.
      expect(users.total, 2);
      final byId = {for (final loaded in users.items) loaded.id: loaded};
      expect(byId.keys, unorderedEquals([user.id, other.id]));
      expect(byId[user.id]!.getAttr<int>('posts_count'), 1);
      expect(byId[other.id]!.getAttr<int>('posts_count'), 2);

      // `posts.comments`: both levels are loaded.
      expect(User.rels.posts.comments, 'posts.comments');
      final posts = byId[user.id]!.related<List<Post>>('posts');
      expect(posts.single.relationLoaded('comments'), isTrue);
      expect(posts.single.related<List<Comment>>('comments'), hasLength(2));

      // `sync`: 3 attached, 1 detached, 2 kept, the other user untouched.
      final pivots = await DB
          .table('role_user')
          .orderBy('user_id')
          .orderBy('role_id')
          .get();
      expect(
        [for (final row in pivots) (row['user_id'], row['role_id'])],
        [(user.id, 2), (user.id, 3), (other.id, 1)],
      );
    });
  });

  test('transactions and queues: the job waits for the outer commit', () async {
    await app.run(() async {
      // A user before this one, so that no order has the id of its user.
      await User.createWith(name: 'Zed', email: 'zed@example.com');
      final user = await User.createWith(name: 'Ana', email: 'ana@example.com');
      const data = (total: 125000);

      // The queue of the test is `sync`, the real one: the job ran, once.
      await placeOrder(user, data);
      final first = await DB.table('orders').value<int>('id');
      expect(first, isNot(user.id));
      expect(SendReceipt.sent, [first]);
      expect(await DB.table('orders').value<int>('total'), 125000);
      expect(await DB.table('orders').value<int>('user_id'), user.id);

      // The transaction of the region itself: what fails after the insert
      // takes the order with it, and no job is pushed.
      await expectLater(placeOrder(user, (total: 0)), throwsStateError);
      expect(await DB.table('orders').count(), 1);
      expect(SendReceipt.sent, [first]);

      // Inside another transaction the one of the region is a savepoint:
      // its release pushes nothing, the outer commit does.
      await DB.transaction(() async {
        await placeOrder(user, data);
        expect(await DB.table('orders').count(), 2);
        expect(SendReceipt.sent, [first], reason: 'not before the commit');
      });
      expect(SendReceipt.sent, hasLength(2));

      // Rolled back by the outer one: no order and no job.
      await expectLater(
        DB.transaction(() async {
          await placeOrder(user, data);
          throw StateError('rolled back');
        }),
        throwsStateError,
      );
      expect(await DB.table('orders').count(), 2);
      expect(SendReceipt.sent, hasLength(2), reason: 'dropped on rollback');

      // The queue the job goes to (a fake records at the dispatch).
      final queue = Queue.fake();
      await placeOrder(user, data);
      queue.assertPushedOn<SendReceipt>('emails');
    });
  });

  test('cache, locks and limits: a minute, a held lock, 60 then 429', () async {
    freezeTime();
    await app.run(() async {
      // #region showcase-cache
      final stats = await Cache.remember('stats', 60.seconds, Stats.compute);

      await Cache.lock('report').block(5.seconds, Report.build);
      // #endregion showcase-cache

      expect(stats, {'posts': 0});
      expect(Report.built, 1);
      expect(Report.lockWasFree, isFalse, reason: 'built under the lock');
      expect(await Cache.lock('report').get(), isTrue, reason: 'released');

      // Remembered for the minute, and not longer.
      travel(59.seconds);
      await Cache.remember('stats', 60.seconds, Stats.compute);
      expect(Stats.computed, 1);
      travel(2.seconds);
      await Cache.remember('stats', 60.seconds, Stats.compute);
      expect(Stats.computed, 2);
    });

    for (var i = 0; i < 60; i++) {
      (await client.get('/api/search?q=tea')).assertOk();
    }
    (await client.get('/api/search?q=tea')).assertStatus(429);

    // The window is one minute.
    travel(61.seconds);
    (await client.get('/api/search?q=tea')).assertOk();
  });

  test(
    'bootstrap: the routes, a health route, middleware, a schedule',
    () async {
      final bootstrapped = createApp();
      addTearDown(bootstrapped.shutdown);
      await bootstrapped.boot();

      (await TestClient(bootstrapped).get('/up'))
          .assertOk()
          .assertHeader('x-request-id');
      final tasks = await bootstrapped.run(
        () async => App.make<Schedule>().tasks,
      );
      expect(tasks.single.action, isA<JobAction>());
      expect((tasks.single.action as JobAction).job, isA<PruneTokens>());
      expect('${tasks.single.cron}', '0 0 * * *');
    },
  );

  test('a job: three tries, a backoff, the queue it is pushed on', () async {
    await app.run(() async {
      final user = await User.createWith(name: 'Ana', email: 'ana@example.com');
      final queue = Queue.fake();

      // #region showcase-job-dispatch
      await Queue.dispatch(SendWelcomeEmail(user.id)).onQueue('emails');
      // #endregion showcase-job-dispatch

      queue.assertPushedOn<SendWelcomeEmail>('emails');
      final job = queue.pushedJobs<SendWelcomeEmail>().single;
      expect(job.toJson(), {'user_id': user.id});
      expect(job.tries, 3);
      expect(job.backoff, [10.seconds, 60.seconds]);
    });
  });

  test('testing: the kernel in memory, a queue fake', () async {
    final user = await app.run(
      () => User.createWith(name: 'Ana', email: 'ana@example.com'),
    );

    // #region showcase-testing
    final queue = Queue.fake();

    (await client
            .actingAs(user)
            .post('/api/posts', json: {'title': 'Hello', 'body': 'World'}))
        .assertCreated()
        .assertJsonPath('data.title', 'Hello');

    queue.assertPushed<PublishPost>();
    // #endregion showcase-testing
  });

  test('README.md and README.id.md show the code of these regions', () {
    // From packages/daravel, where the tests run.
    final root = p.normalize(p.join(Directory.current.path, '..', '..'));
    String read(String path) =>
        File(p.join(root, path)).readAsStringSync().replaceAll('\r\n', '\n');
    const own = 'packages/daravel/test/docs/showcase_examples_test.dart';
    const mcp = 'packages/daravel_mcp/test/guide_examples_test.dart';
    String region(String path, String name) => regionOf(read(path), name, path);
    // The cells, by their place among the `dart` blocks of the table.
    final cells = <int, String>{
      0: region(own, 'showcase-bootstrap'),
      1:
          '${region(own, 'showcase-routes')}\n\n'
          '${region(own, 'showcase-routes-handler')}',
      2: region(own, 'showcase-models'),
      3: region(own, 'showcase-transactions'),
      4:
          '${region(own, 'showcase-job')}\n\n'
          '${region(own, 'showcase-job-dispatch')}',
      5:
          '${region(own, 'showcase-cache')}\n\n'
          '${region(own, 'showcase-throttle')}',
      6: region(own, 'showcase-testing'),
      7: region(mcp, 'mcp-tool'),
    };
    const headings = {
      'README.md': '## Laravel ↔ Daravel at a glance',
      'README.id.md': '## Laravel ↔ Daravel sekilas',
    };
    for (final MapEntry(key: readme, value: heading) in headings.entries) {
      final shown = tableCells(read(readme), readme, heading);
      if (shown.length != 8) {
        fail(
          'The table of $readme has ${shown.length} rows, and this test '
          'knows 8. For a new row, mark its Dart code as a region in a '
          'test that runs it and add it to `cells` here, at its place in '
          'the table (or leave it out of `cells` and say in the README '
          'that it is not run); for a removed row, take it out of `cells` '
          'and move the places after it.',
        );
      }
      for (final MapEntry(key: at, value: code) in cells.entries) {
        // Not `equals(code)` on the whole list: one failure, one cell.
        expect(
          shown[at] == code,
          isTrue,
          reason:
              'Dart cell ${at + 1} of the table of $readme is not the code '
              'the suite runs. ${firstDifference(shown[at], code)}\n\n'
              'The cell in $readme:\n${shown[at]}\n\n'
              'The code the suite runs:\n$code',
        );
      }
    }
  });
}
