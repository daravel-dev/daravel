import 'dart:convert';

import 'package:daravel/daravel.dart';

import 'protocol.dart';

/// One block of content in a tool result or a prompt message: text, an
/// image, audio, an embedded resource or a link to one.
sealed class McpContent {
  const McpContent({this.annotations});

  /// Text.
  const factory McpContent.text(String text, {McpAnnotations? annotations}) =
      McpTextContent;

  /// An image: [bytes], sent base64, of [mimeType] (`image/png`).
  factory McpContent.image(
    List<int> bytes, {
    required String mimeType,
    McpAnnotations? annotations,
  }) => McpImageContent(
    base64Encode(bytes),
    mimeType: mimeType,
    annotations: annotations,
  );

  /// Audio: [bytes], sent base64, of [mimeType] (`audio/wav`).
  factory McpContent.audio(
    List<int> bytes, {
    required String mimeType,
    McpAnnotations? annotations,
  }) => McpAudioContent(
    base64Encode(bytes),
    mimeType: mimeType,
    annotations: annotations,
  );

  /// A resource embedded whole.
  const factory McpContent.resource(
    McpResourceContents resource, {
    McpAnnotations? annotations,
  }) = McpEmbeddedResource;

  /// A link to a resource the client can read (`resource_link`, since
  /// 2025-06-18; older clients receive it as text).
  const factory McpContent.resourceLink(
    String uri, {
    required String name,
    String? title,
    String? description,
    String? mimeType,
    McpAnnotations? annotations,
  }) = McpResourceLink;

  /// Hints for the client: who it is for and how much it matters.
  final McpAnnotations? annotations;

  /// The content as [protocolVersion] describes it.
  Map<String, Object?> toJson(String protocolVersion);

  Map<String, Object?> _withAnnotations(
    Map<String, Object?> json,
    String protocolVersion,
  ) {
    final hints = annotations;
    if (hints != null && mcpProtocolAtLeast(protocolVersion, '2025-03-26')) {
      json['annotations'] = hints.toJson();
    }
    return json;
  }
}

/// [McpContent.text].
final class McpTextContent extends McpContent {
  /// Text content.
  const McpTextContent(this.text, {super.annotations});

  /// The text.
  final String text;

  @override
  Map<String, Object?> toJson(String protocolVersion) => _withAnnotations(
    <String, Object?>{'type': 'text', 'text': text},
    protocolVersion,
  );
}

/// [McpContent.image].
final class McpImageContent extends McpContent {
  /// An image of base64 [data].
  const McpImageContent(this.data, {required this.mimeType, super.annotations});

  /// The image, base64.
  final String data;

  /// Its media type.
  final String mimeType;

  @override
  Map<String, Object?> toJson(String protocolVersion) => _withAnnotations(
    <String, Object?>{'type': 'image', 'data': data, 'mimeType': mimeType},
    protocolVersion,
  );
}

/// [McpContent.audio] (since 2025-03-26; older clients receive a text note).
final class McpAudioContent extends McpContent {
  /// Audio of base64 [data].
  const McpAudioContent(this.data, {required this.mimeType, super.annotations});

  /// The audio, base64.
  final String data;

  /// Its media type.
  final String mimeType;

  @override
  Map<String, Object?> toJson(String protocolVersion) {
    if (!mcpProtocolAtLeast(protocolVersion, '2025-03-26')) {
      return <String, Object?>{
        'type': 'text',
        'text': '[audio content ($mimeType) needs MCP 2025-03-26 or later]',
      };
    }
    return _withAnnotations(<String, Object?>{
      'type': 'audio',
      'data': data,
      'mimeType': mimeType,
    }, protocolVersion);
  }
}

/// [McpContent.resource].
final class McpEmbeddedResource extends McpContent {
  /// [resource], embedded.
  const McpEmbeddedResource(this.resource, {super.annotations});

  /// The embedded resource.
  final McpResourceContents resource;

  @override
  Map<String, Object?> toJson(String protocolVersion) => _withAnnotations(
    <String, Object?>{'type': 'resource', 'resource': resource.toJson()},
    protocolVersion,
  );
}

/// [McpContent.resourceLink].
final class McpResourceLink extends McpContent {
  /// A link to [uri].
  const McpResourceLink(
    this.uri, {
    required this.name,
    this.title,
    this.description,
    this.mimeType,
    super.annotations,
  });

  /// The resource's URI.
  final String uri;

  /// Its name.
  final String name;

  /// A name for people.
  final String? title;

  /// What it holds.
  final String? description;

  /// Its media type.
  final String? mimeType;

  @override
  Map<String, Object?> toJson(String protocolVersion) {
    if (!mcpProtocolAtLeast(protocolVersion, '2025-06-18')) {
      return <String, Object?>{'type': 'text', 'text': 'Resource: $uri'};
    }
    return _withAnnotations(<String, Object?>{
      'type': 'resource_link',
      'uri': uri,
      'name': name,
      'title': ?title,
      'description': ?description,
      'mimeType': ?mimeType,
    }, protocolVersion);
  }
}

/// Who a piece of content is for.
enum McpRole {
  /// The person using the client.
  user,

  /// The model.
  assistant,
}

/// Client hints on content and resources.
final class McpAnnotations {
  /// Hints: [audience], [priority] from 0 (optional) to 1 (required) and
  /// when the content was [lastModified].
  const McpAnnotations({this.audience, this.priority, this.lastModified})
    : assert(
        priority == null || (priority >= 0 && priority <= 1),
        'priority is between 0 and 1',
      );

  /// Who the content is for.
  final List<McpRole>? audience;

  /// How important it is, 0 to 1.
  final double? priority;

  /// When it last changed.
  final DateTime? lastModified;

  /// The annotations object.
  Map<String, Object?> toJson() => <String, Object?>{
    if (audience case final roles?) 'audience': [for (final r in roles) r.name],
    'priority': ?priority,
    if (lastModified case final time?)
      'lastModified': time.toUtc().toIso8601String(),
  };
}

/// What `resources/read` returns for one URI: text or binary.
final class McpResourceContents {
  /// Text contents of [uri].
  const McpResourceContents.text(
    this.uri,
    String this.text, {
    this.mimeType = 'text/plain',
  }) : blob = null;

  /// Binary contents of [uri], sent base64.
  McpResourceContents.blob(
    this.uri,
    List<int> bytes, {
    this.mimeType = 'application/octet-stream',
  }) : text = null,
       blob = base64Encode(bytes);

  /// [value] encoded as JSON text (`application/json`).
  factory McpResourceContents.json(String uri, Object? value) =>
      McpResourceContents.text(
        uri,
        Response.encodeJson(value),
        mimeType: 'application/json',
      );

  /// The URI these contents belong to.
  final String uri;

  /// Their media type.
  final String? mimeType;

  /// The text, for text contents.
  final String? text;

  /// The bytes, base64, for binary contents.
  final String? blob;

  /// The contents object.
  Map<String, Object?> toJson() => <String, Object?>{
    'uri': uri,
    'mimeType': ?mimeType,
    'text': ?text,
    'blob': ?blob,
  };
}

/// The answer of a tool call: [content] for the model, optionally
/// [structured] data (`structuredContent`, since 2025-06-18) and whether it
/// is an error the model should see and correct ([isError]).
final class McpToolResult {
  /// A result of [content].
  const McpToolResult(this.content, {this.structured, this.isError = false});

  /// A result of one text block.
  McpToolResult.text(String text) : this(<McpContent>[McpContent.text(text)]);

  /// [data] as structured content, with its JSON as text for clients older
  /// than 2025-06-18 (and models that read text only). A tool with an
  /// `outputSchema` returns this.
  McpToolResult.structured(Map<String, Object?> data, {String? text})
    : this(<McpContent>[
        McpContent.text(text ?? Response.encodeJson(data)),
      ], structured: data);

  /// A failure the model sees ([message]) and may correct, such as an
  /// order that cannot be placed; not a protocol error.
  McpToolResult.error(String message, {Map<String, Object?>? structured})
    : this(
        <McpContent>[McpContent.text(message)],
        structured: structured,
        isError: true,
      );

  /// The blocks the model reads.
  final List<McpContent> content;

  /// `structuredContent`: a JSON object.
  final Map<String, Object?>? structured;

  /// Whether the tool failed.
  final bool isError;

  /// What a tool handler returned, as a result: an [McpToolResult] as it
  /// is, [McpContent] or a list of it as content, a string as text, a map
  /// as [McpToolResult.structured], `null` as an empty result, and any
  /// other JSON value as its JSON text.
  static McpToolResult from(Object? value) => switch (value) {
    final McpToolResult result => result,
    final McpContent content => McpToolResult(<McpContent>[content]),
    final List<McpContent> contents => McpToolResult(contents),
    null => const McpToolResult(<McpContent>[]),
    final String text => McpToolResult.text(text),
    final Map<String, Object?> map => McpToolResult.structured(map),
    final other => McpToolResult.text(Response.encodeJson(other)),
  };

  /// The `CallToolResult` for [protocolVersion].
  Map<String, Object?> toJson(String protocolVersion) => <String, Object?>{
    'content': [for (final block in content) block.toJson(protocolVersion)],
    if (structured case final data?
        when mcpProtocolAtLeast(protocolVersion, '2025-06-18'))
      'structuredContent': data,
    'isError': isError,
  };
}

/// One message of a prompt (`prompts/get`).
final class McpPromptMessage {
  /// A message of [role] holding [content].
  const McpPromptMessage(this.role, this.content);

  /// A text message from the user.
  McpPromptMessage.user(String text)
    : this(McpRole.user, McpContent.text(text));

  /// A text message from the assistant.
  McpPromptMessage.assistant(String text)
    : this(McpRole.assistant, McpContent.text(text));

  /// Who says it.
  final McpRole role;

  /// What is said.
  final McpContent content;

  /// The message object.
  Map<String, Object?> toJson(String protocolVersion) => <String, Object?>{
    'role': role.name,
    'content': content.toJson(protocolVersion),
  };
}

/// What `prompts/get` returns: [messages] and an optional [description].
final class McpPromptResult {
  /// A prompt of [messages].
  const McpPromptResult(this.messages, {this.description});

  /// What a prompt handler returned, as a result: an [McpPromptResult] as
  /// it is, one [McpPromptMessage] or a list of them, or a string as one
  /// user message.
  static McpPromptResult from(Object? value) => switch (value) {
    final McpPromptResult result => result,
    final McpPromptMessage message => McpPromptResult(<McpPromptMessage>[
      message,
    ]),
    final List<McpPromptMessage> messages => McpPromptResult(messages),
    final String text => McpPromptResult(<McpPromptMessage>[
      McpPromptMessage.user(text),
    ]),
    _ => throw StateError(
      'A prompt returns a String, an McpPromptMessage, a list of them or an '
      'McpPromptResult, not ${value.runtimeType}.',
    ),
  };

  /// The messages.
  final List<McpPromptMessage> messages;

  /// A description of this rendering of the prompt.
  final String? description;

  /// The `GetPromptResult`.
  Map<String, Object?> toJson(String protocolVersion) => <String, Object?>{
    'description': ?description,
    'messages': [for (final m in messages) m.toJson(protocolVersion)],
  };
}
