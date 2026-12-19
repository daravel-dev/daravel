// Policy registry: model type → policy (Gate::policy).
import 'package:daravel/daravel.dart';
// <dartisan:imports>
import 'package:mcp_demo/app/models/note.dart';
import 'package:mcp_demo/app/policies/note_policy.dart';

// </dartisan:imports>

void registerPolicies(AuthorizationGate gate) {
  // <dartisan:entries>
  gate.policy<Note>(const NotePolicy());
  // </dartisan:entries>
}
