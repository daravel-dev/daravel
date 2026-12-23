### Fixed

- Scout on PostgreSQL: the order by relevance reads the query in the `language` of `fullTextOptions`, as the condition does and as Scout 11. It used the database's default language, so in another one the matches often ranked alike.
