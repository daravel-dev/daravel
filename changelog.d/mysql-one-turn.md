### Fixed

- daravel_mysql: a statement without bindings keeps its place among the statements called around it, also the first time a connection sees its text. It is prepared first then, and a `ROLLBACK` (of a transaction past its timeout) or a `SAVEPOINT` called meanwhile ran before it: a write stayed after the transaction had failed, or was undone with another nested transaction.
