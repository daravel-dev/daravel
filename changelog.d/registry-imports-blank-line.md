### Fixed

- `dartisan make:*` leaves a registry (`bootstrap/models.dart`, `bootstrap/migrations.dart` and the others) as `dart format` lays it out: it keeps the blank line the formatter wants between the last import and `// </dartisan:imports>`, which it removed, so that `dart format --set-exit-if-changed` failed after every generator run (#569). The registries `dartisan new` writes, and a registry file `make:*` creates, start formatted too, with a blank line before `// <dartisan:imports>`.
