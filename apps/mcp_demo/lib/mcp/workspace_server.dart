import 'package:daravel/daravel.dart';
import 'package:daravel_mcp/daravel_mcp.dart';

import '../app/models/note.dart';
import '../app/models/user.dart';

/// The member calling: `/mcp` sits behind `auth:token`, so there is one.
Future<User> _member() async => (await Auth.user<User>())!;

/// `list_notes`: the caller's notes, optionally filtered.
final class ListNotes extends McpServerTool {
  @override
  String get name => 'list_notes';

  @override
  String get title => 'List my notes';

  @override
  String get description =>
      "Lists the caller's notes, newest first. `search` filters by title; "
      '`archived` true lists archived ones instead.';

  @override
  Map<String, Object> get rules => {
    'search': Rules.nullable().string().max(100),
    'archived': Rules.boolean(),
  };

  @override
  McpToolAnnotations get annotations =>
      const McpToolAnnotations(readOnlyHint: true, openWorldHint: false);

  @override
  Future<Object?> handle(ValidatedData input, McpContext context) async {
    final member = await _member();
    var query = Note.where('user_id', member.id);
    query = input.maybeBoolean('archived') ?? false
        ? query.whereNotNull('archived_at')
        : query.whereNull('archived_at');
    if (input.maybeString('search') case final search? when search.isNotEmpty) {
      query = query.whereLike('title', '%$search%');
    }
    final notes = await query.orderByDesc('id').limit(50).get();
    return {
      'notes': [for (final note in notes) note.toSummary()],
    };
  }
}

/// `create_note`: validated input, written in a transaction.
final class CreateNote extends McpServerTool {
  @override
  String get name => 'create_note';

  @override
  String get title => 'Create a note';

  @override
  String get description =>
      'Creates a note for the caller and returns a link to it.';

  @override
  Map<String, Object> get rules => {
    'title': Rules.required().string().min(3).max(120),
    'body': Rules.required().string().max(5000),
  };

  @override
  McpToolAnnotations get annotations => const McpToolAnnotations(
    readOnlyHint: false,
    destructiveHint: false,
    idempotentHint: false,
    openWorldHint: false,
  );

  @override
  Future<Object?> handle(ValidatedData input, McpContext context) async {
    final member = await _member();
    final note = await DB.transaction(
      () => Note.create({
        'user_id': member.id,
        'title': input.string('title'),
        'body': input.string('body'),
      }),
    );
    Log.info('MCP note created', {'note': note.id, 'user': member.id});
    return McpToolResult([
      McpContent.text('Created note ${note.id}: ${note.title}.'),
      McpContent.resourceLink(
        'notes://${note.id}',
        name: note.title,
        mimeType: 'text/markdown',
      ),
    ], structured: note.toSummary());
  }
}

/// `archive_notes`: several notes in one transaction, each authorized by
/// the policy, with progress for the client.
final class ArchiveNotes extends McpServerTool {
  @override
  String get name => 'archive_notes';

  @override
  String get title => 'Archive notes';

  @override
  String get description =>
      'Archives the given notes of the caller (all or none), reporting '
      'progress.';

  @override
  Map<String, Object> get rules => {
    'ids': Rules.required().array().min(1).max(50),
    'ids.*': Rules.integer().distinct(),
  };

  @override
  McpToolAnnotations get annotations => const McpToolAnnotations(
    readOnlyHint: false,
    destructiveHint: false,
    idempotentHint: true,
    openWorldHint: false,
  );

  @override
  Future<Object?> handle(ValidatedData input, McpContext context) async {
    final ids = input.list<int>('ids');
    context.log(McpLogLevel.info, 'Archiving ${ids.length} notes.');
    final archived = await DB.transaction(() async {
      var done = 0;
      for (final id in ids) {
        context.throwIfCancelled();
        final note = await Note.find(id);
        if (note == null) {
          throw McpError.invalidParams('Note $id does not exist.');
        }
        // A note of another member stops the whole transaction.
        await Gate.authorize('update', [note]);
        note.archivedAt = Clock.now().toUtc();
        await note.save();
        context.progress(++done, total: ids.length, message: note.title);
      }
      return done;
    });
    return {'archived': archived};
  }
}

/// `delete_note`: destructive, so the policy decides.
final class DeleteNote extends McpServerTool {
  @override
  String get name => 'delete_note';

  @override
  String get title => 'Delete a note';

  @override
  String get description => 'Deletes one of the caller\'s notes for good.';

  @override
  Map<String, Object> get rules => {'id': Rules.required().integer()};

  @override
  McpToolAnnotations get annotations => const McpToolAnnotations(
    readOnlyHint: false,
    destructiveHint: true,
    idempotentHint: true,
    openWorldHint: false,
  );

  @override
  Future<Object?> handle(ValidatedData input, McpContext context) async {
    final note = await Note.find(input.integer('id'));
    if (note == null) {
      return McpToolResult.error('Note ${input.integer('id')} does not exist.');
    }
    await Gate.authorize('delete', [note]);
    await note.delete();
    return 'Deleted note ${note.id}.';
  }
}

/// `workspace://me`: who the caller is.
final class Profile extends McpServerResource {
  @override
  String get uri => 'workspace://me';

  @override
  String get name => 'me';

  @override
  String get title => 'My profile';

  @override
  String get mimeType => 'application/json';

  @override
  Future<Object?> read(McpContext context) async {
    final member = await _member();
    final notes = await Note.where('user_id', member.id).count();
    return {'id': member.id, 'name': member.name, 'notes': notes};
  }
}

/// `notes://{id}`: one note, as Markdown; another member's is not found.
final class NoteDocument extends McpServerResourceTemplate {
  @override
  String get uriTemplate => 'notes://{id}';

  @override
  String get name => 'note';

  @override
  String get description => 'One of my notes, in Markdown.';

  @override
  String get mimeType => 'text/markdown';

  @override
  Map<String, Object> get rules => {'id': Rules.required().integer().min(1)};

  @override
  Future<Object?> read(
    String uri,
    ValidatedData params,
    McpContext context,
  ) async {
    final note = await Note.find(params.integer('id'));
    if (note == null || !await Gate.allows('view', [note])) {
      throw McpError.resourceNotFound(uri);
    }
    return '# ${note.title}\n\n${note.body}';
  }
}

/// `weekly_review`: a prompt built from the caller's open notes.
final class WeeklyReview extends McpServerPrompt {
  @override
  String get name => 'weekly_review';

  @override
  String get title => 'Weekly review';

  @override
  String get description => 'Reviews my open notes and proposes next steps.';

  @override
  Map<String, Object> get rules => {'focus': Rules.nullable().string().max(80)};

  @override
  Map<String, String> get argumentDescriptions => const {
    'focus': 'A theme to focus on (optional).',
  };

  @override
  Future<Object?> handle(ValidatedData arguments, McpContext context) async {
    final member = await _member();
    final notes = await Note.where(
      'user_id',
      member.id,
    ).whereNull('archived_at').orderByDesc('id').limit(20).get();
    final focus = arguments.maybeString('focus');
    return [
      McpPromptMessage.user(
        [
          'Here are my open notes:',
          for (final note in notes) '- ${note.title}: ${note.body}',
          '',
          'Propose three next steps${focus == null ? '' : ' about $focus'}.',
        ].join('\n'),
      ),
    ];
  }
}

/// The authenticated server of `/mcp`: stateful sessions bound to the
/// member whose token opened them.
McpServerDefinition workspaceServer() => McpServerDefinition(
  name: 'workspace',
  version: daravelVersion,
  title: 'MCP demo workspace',
  instructions:
      'Manage the caller\'s notes. Read a note with the notes://{id} '
      'resource; archive_notes and delete_note change data.',
  tools: [ListNotes(), CreateNote(), ArchiveNotes(), DeleteNote()],
  resources: [Profile()],
  resourceTemplates: [NoteDocument()],
  prompts: [WeeklyReview()],
);
