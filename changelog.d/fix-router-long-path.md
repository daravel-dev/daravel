### Fixed

- A long path no longer costs its length once for each route it is compared with, when many routes at one place name their parameters differently (`/tree/{a}/{rest*}`, `/tree/{b}/{rest*}`) and a constraint refuses them. The path is decoded, and the rest for a wildcard joined, once per lookup: with 1,000 such routes, a path of 16,000 characters (about the longest the server accepts by default) held the isolate for 0.3 to 0.5 s per lookup, and a 404 makes several. It takes under 1 ms now. Which route answers, and its parameters, stay the same.
