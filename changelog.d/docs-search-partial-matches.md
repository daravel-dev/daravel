### Changed

- The MCP tool `docs_search` no longer answers with nothing because of one word (#512). When no section of the guide has every word of the query, it returns the sections that have the most telling ones, each with the words it lacks in a new key `missing`; a word tells more the fewer sections have it, so a common word does not bring in unrelated sections. A query with no word in the guide still returns an empty list, and an answer in which a section has every word is the same sections in the same order as before, without `missing`.
- `docs_search` cuts a section longer than 4 000 characters where the query matches: when the word of the query that the section has least often first stands beyond the excerpt, the excerpt starts at that word's line, after a line `[...]`, instead of at the top of the section. A row far down a table of the parity page (`makeVisible`) was cut off before.

### Upgrade notes

- A client of the MCP tool `docs_search` that reads an empty list as "the guide has nothing on any of these words" now gets sections for a query of which some words are found: read `missing` in a hit as the words that were not found. The text of a hit can start with the line `[...]`.
