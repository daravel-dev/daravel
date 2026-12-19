// Model registry (explicit, AOT-friendly): read by `dartisan model:show`
// and `dartisan mcp:serve`.
import 'package:daravel/daravel.dart';
// <dartisan:imports>
import 'package:mcp_demo/app/models/note.dart';
import 'package:mcp_demo/app/models/user.dart';

// </dartisan:imports>

final List<ModelDefinition<Model>> models = <ModelDefinition<Model>>[
  // <dartisan:entries>
  User.definition,
  Note.definition,
  // </dartisan:entries>
];
