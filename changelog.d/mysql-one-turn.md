### Fixed

- daravel_mysql: a statement without bindings keeps its place among the statements called around it, also the first time a connection sees its text. It is prepared first then, and a `ROLLBACK` (of a transaction past its timeout) or a `SAVEPOINT` called meanwhile ran before it: a write stayed after the transaction had failed, or was undone with another nested transaction.
- daravel_mysql: a `SET`, a script (`DB.unprepared`) or another statement that can change how MySQL splits text counts for every statement called after it, also when they are called together: the texts checked before are checked again. One called before the `SET` had run could go out unchecked.
