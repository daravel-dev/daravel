### Fixed

- daravel_mysql: a `SET`, a script (`DB.unprepared`) or another statement that can change how MySQL splits text counts for every statement called after it, also when they are called together: the texts checked before are checked again. One called before the `SET` had run could go out unchecked.
