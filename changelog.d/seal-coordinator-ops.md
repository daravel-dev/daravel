### Changed

- The built-in coordinator services (the process cache and its locks, the Pusher server's channels, broadcast and worker reports) and their clients now name each operation once, as a sealed type answered by an exhaustive switch, instead of operation strings and argument maps spelled at every call (#446). Nothing changes on the wire: the same operation names and argument maps cross to the coordinator, so channels and services of other packages, and `DatabaseChannelState`, keep working as before.
