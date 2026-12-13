// Model registry (explicit, AOT-friendly): read by `dartisan model:show`
// and `dartisan mcp:serve`.
import 'package:daravel/daravel.dart';

// <dartisan:imports>
import 'package:chirper/app/models/author.dart';
import 'package:chirper/app/models/chirp.dart';

// </dartisan:imports>

/// Maintained by `dartisan make:model`; entries may also be added by hand.
final List<ModelDefinition<Model>> models = <ModelDefinition<Model>>[
  // <dartisan:entries>
  Author.definition,
  Chirp.definition,
  // </dartisan:entries>
];
