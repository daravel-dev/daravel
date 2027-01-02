# Vendored: mysql_dart 4.0.1

This directory is the MySQL and MariaDB wire-protocol client of
[mysql_dart](https://pub.dev/packages/mysql_dart) 4.0.1, vendored into
`daravel_mysql` (#758) so fixes can ship with Daravel.

- **Origin:** the mysql_dart 4.0.1 archive on pub.dev. Its `lib/` and
  `test/` are identical to tag `v4.0.1` of
  <https://github.com/insinfo/mysql.dart> (commit `865d9cf`), which was
  also the upstream `main` when this copy was made (2026-12-14).
- **License:** MIT, Copyright (c) 2022-2025 Isaque Neves, and for the
  original work (<https://github.com/zim32/mysql.dart>) BSD, Copyright 2022
  Georgiy Uvarov. The full text is in `../../../THIRD_PARTY_NOTICES.md`
  (`packages/daravel_mysql/THIRD_PARTY_NOTICES.md`).
- **Not public API,** except the four exception classes of `exception.dart`
  (`MySQLException`, `MySQLServerException`, `MySQLClientException`,
  `MySQLProtocolException`), which `package:daravel_mysql` exports: they
  reach applications as the `previous` of a `QueryException`.

## Layout

Upstream's `lib/` is this directory, path for path
(`lib/src/mysql_client/pool.dart` is `src/mysql_client/pool.dart` here),
and upstream's `test/` is `packages/daravel_mysql/test/wire/`, so an
upstream change applies with its own paths:

```bash
# in a clone of insinfo/mysql.dart, from the Daravel worktree root
git -C <clone> diff v4.0.1 <new-ref> -- lib \
  | git apply -p2 --directory=packages/daravel_mysql/lib/src/wire
git -C <clone> diff v4.0.1 <new-ref> -- test \
  | git apply -p2 --directory=packages/daravel_mysql/test/wire
```

A hunk whose context reaches the imports (rewritten, see below) or a line
changed below does not apply: add `--reject`, and redo what the `.rej`
files hold by hand.

Not vendored: from the pub.dev archive, `example/`, `doc/`, `README.md`,
`CHANGELOG.md`, `AGENTS.md`, `CLAUDE.md`, `SECURITY.md`,
`analysis_options.yaml`, `pubspec.yaml` and `LICENSE` (its text is in
`THIRD_PARTY_NOTICES.md`); the repository's other files (`tool/`,
`scripts/`, `.github/`, `.gitignore`, `.pubignore`); and three files of
`test/` that are not tests (`mysql_client.dart`, `mysql_client_socket.dart`,
`mysql_client_tcp.dart`: an interactive script that asks on stdin before
it drops and recreates a database; upstream's `dart test` does not run
them either, since their names do not end in `_test.dart`).

## Local changes

Every change made to the upstream files, file by file, and the files
Daravel added. Nothing else differs from 4.0.1.

The library changes below are of three kinds: those that keep what the
code does (headers, imports, analyzer fixes), under "Library:
performance" those that change how the code works but not what it
returns, and, under "Changes in behaviour", fixes made in Daravel.

### Every vendored `.dart` file

- A header of seven comment lines: the origin (mysql_dart 4.0.1 and the
  upstream path), the copyright lines, where the licenses and this list
  are, and `// @dart=3.6`.
- `// @dart=3.6` keeps the language version upstream's pubspec declares
  (`sdk: ^3.6.0`), as the code had as a dependency: the same language
  semantics, and `dart format` keeps upstream's formatting (the formatter
  uses the short style below language 3.7), so upstream diffs keep
  applying. Daravel's packages are at language 3.14.
- `package:mysql_dart/...` imports and exports are relative ones in
  `lib/` (`import '../../exception.dart';`) and
  `package:daravel_mysql/src/wire/...` in `test/wire/`.

The fixtures under `test/wire/fixtures/` are JSON and have no header; they
are unchanged.

### Library (`lib/src/wire/`)

None of these changes what the code does: each cast below is the one the
compiler inserted implicitly before, and the type arguments are the ones
inference chose or a `void` the value is never read through.

| File | Change | Why |
| :-- | :-- | :-- |
| `src/mysql_client/connection.dart` | `// ignore_for_file: close_sinks` in the header | The lint's three findings are false positives: the `RawSocketAdapter` becomes the connection's socket, which `close()` and `_forceClose()` destroy, and the two result-set `StreamController`s are closed through their `_sink`, which the reading loop keeps as `sink` and closes. |
| `src/mysql_client/connection.dart` | `ResultSetRow.typedColAt`: `unrepresentableDate(value as Object)` | `strict-casts`: `value` is `dynamic` and known to be non-null there. |
| `src/mysql_client/pool.dart` | `MySQLConnectionPool({required String password, ...})` (was untyped) | `strict-inference`; the field it initialises, `_password`, is a `String`, so a non-`String` failed at run time before and fails to compile now. |
| `src/mysql_client/pool.dart` | `Future<void>.delayed(...)` in the retry loop | `strict-inference`; the result is only awaited. |
| `src/mysql_protocol/mysql_comm_packet.dart` | `_encodedDateTimeLength(param as DateTime)`, `_encodedTimeLength(param as DateTime)` | `strict-casts`: `param` is `dynamic`; the code that writes the same value casts it to `DateTime` too. |
| `src/mysql_protocol/packet/packet_initial_handshake.dart` | `final int length = max(...)` (was `int`) | `prefer_final_locals` |
| `src/utils/hex.dart` | `library;` (was `library hex;`) | `unnecessary_library_name` |
| `src/mysql_protocol/packet/packet_empty_payload.dart` | one line wrapped by `dart format` | Upstream's file is not formatted. |

### Library: performance (`lib/src/wire/`)

These change how the code works, not what it returns.

| File | Change | Why |
| :-- | :-- | :-- |
| `src/mysql_protocol/mysql_column_type.dart` | `_parseBinaryDateTime` and `_parseBinaryTime` write the text of a binary DATE, DATETIME, TIMESTAMP or TIME value as ASCII code units into a `Uint8List` with the new `_putPadded`, and make the string with `String.fromCharCodes`, instead of `padLeft`, interpolation and a `StringBuffer` (#750). Each field is padded as before, and one wider than its padding (a year above 9999, a TIME of 100 hours or more) is written whole as before: `test/wire/binary_temporal_text_test.dart` compares the text with upstream's code for edge values and 12,000 random ones. | Speed: every temporal value in the rows of a prepared statement (Daravel's queries with bindings) is read through these two functions, and upstream's code built a string for each field first. |
| `src/mysql_client/connection.dart` | One synchronous pass over the bytes of each read. `_onSocketData`, `_withPendingBytes`, `_handlePackets`, `_addLargePacketPart` and `_handlePacket` replace the `sync*` `_splitPackets`, `_processSocketData`, `_dispatchSocketPacket` and `_processCommandResponse`. `_responseCallback` takes the buffer and the bounds of the payload (the new `_PacketHandler`) and is no longer async; none of the three handlers awaited anything. A row of a buffered result is read where it lies, before the `switch`; every other packet goes through upstream's `switch` unchanged. | Speed: upstream made a view, an iterator step, an async call and a future with an error handler for every packet, a row included. |
| `src/mysql_protocol/row_reader.dart` (Daravel's file), `src/mysql_protocol/packet/packet_result_set_row.dart`, `src/mysql_protocol/packet/packet_binary_result_set_row.dart`, `src/mysql_protocol/packet/packet_column_definition.dart`, `src/mysql_protocol/column_utils.dart` | `readTextRow` and `readBinaryRow` read the values of a row from a range of a buffer; the two row packet classes and the connection call them. `readTexts` and `readLength` read the strings of a column definition without a `BigInt` for each length. Text is decoded from the buffer without a view of it. `_readNonNullLengthHeader` is `readLengthHeader`, for the new file. | Speed: a record and a view for each value. |
| `src/mysql_protocol/mysql_column_type.dart` | `_parseBinaryDateTime` writes a value whose fields all fit their places into one template (`_dateTimeText`); the padding of #750 is kept for wider ones, which no real server sends. | Speed. `binary_temporal_text_test.dart` compares both with upstream's text. |
| `src/mysql_client/connection.dart` | `execute(numbers:)` (false by default): the buffered rows hold an `int` for the integer types and YEAR and, in the binary protocol, a `double` for FLOAT and DOUBLE. TINYINT(1), an unsigned BIGINT above 2^63 - 1 and, in the text protocol, an integer of more than 18 digits, or one that is not only digits, stay text. `daravel_mysql` asks for it and reads what stays text as before. | Speed: each number became a string that the driver parsed again. |
| `src/mysql_client/connection.dart` | `ResultSet.rows` and `PreparedStmtResultSet.rows` map the rows instead of a `sync*` generator. | Speed. |
| `src/mysql_client/connection.dart` | New `ResultSetRow.values`: the list of the row's values itself. | Speed: `daravel_mysql` gives it to the models as it is, without a map or a copy. |
| `src/mysql_protocol/result_columns.dart` (Daravel's file), `src/mysql_client/connection.dart` | `execute(rows:)` and `executeWithin(rows:)`: a caller that gives back the `ResultColumns` of the last execution (`IResultSet.resultColumns`) has the column definitions compared with it, byte for byte, instead of decoded; and it may take the rows of a buffered result itself, from the bytes the socket gave (`RowCollector`, then in `IResultSet.collected`). `ColumnsReader` reads the definitions for both protocols in place of `MySQLPacket.decodeColumnDefPacket`. | Speed: six strings and a packet for each column of each execution, and a list and its values for each row. |
| `src/mysql_client/connection.dart` | `_BufferedReply` reads the status flags of an EOF packet where they stand (`_statusOf`), without a view and a packet; one too short for them goes to `MySQLPacketEOF.decode`, which says so. | Speed: two of them come with every result. |
| `src/mysql_protocol/result_columns.dart` (Daravel's file), `src/mysql_client/connection.dart` | When the definitions of all columns are in one read, and the same as the last time, they are compared as one block, headers included, and passed over together (`ColumnsReader.pass`, `_BufferedReply.passColumns`). Any other byte, or one that has not come yet, and they are read one by one as before. | Speed: the packets of the definitions were most of what a small result has. |
| `src/mysql_client/connection.dart` | The auto-prepared statements are kept by the SQL and the types of the parameters (`_StmtKey`) instead of one text joined from them. | Speed: the SQL was copied and hashed anew for every execution. |
| `src/mysql_client/connection.dart` | An auto-prepared statement that has been kept for a minute is closed and prepared again (`PreparedStmt._isOld`; `kept_statement_age_test.dart`, Daravel's own). | MySQL keeps the type of a parameter when another process changes the column, without a word: a kept `DELETE … WHERE at = ?` took a row that a new one leaves, for as long as the connection lived. |
| `src/mysql_client/time_limit.dart` (Daravel's file), `src/mysql_client/connection.dart` | The time limit of a command runs on one timer per connection (`TimeLimit`), set for the first limit and looked at again only when it fires, in place of a `Future.timeout` for each command. `closingAfter` and `executeClosingAfter` are that of the driver's client backstop: past it the socket is closed. A timer that fires late, since the isolate was busy, first lets the answer that has arrived be read. `executeWithin(more:)` is asked before a command is stopped, and may give it more time. | Speed: a timer started and stopped for every statement wakes the event thread twice. |
| `src/mysql_client/connection.dart` | A command whose result comes whole has one future, and one object that reads its reply in either protocol (`_BufferedReply`). When the connection is free and the statement prepared, it is sent at once (`_atOnce`) instead of through six async functions; anything else goes the way it did. The turn of a command (`_Turn`) has a future only when another command waits for it. `_stream` holds what is left of upstream's two response callbacks: a result whose rows are streamed. The statements to be closed go in one write with the command after them. | Speed. |
| `src/mysql_client/connection.dart`, `src/mysql_client/raw_socket_adapter.dart` | Every connection is a `RawSocket` behind `RawSocketAdapter`, not only one with TLS; a zone with `IOOverrides` still gives its own `Socket`. `RawSocketAdapter.add` writes at once when nothing waits. | Speed: a `Socket` passes each write through a stream of its own. |
| `src/mysql_client/pool.dart` | `withConnection` takes an idle connection that needs neither the `SELECT 1` of `idleTestThreshold` nor replacing before its first `await` (the new `takeReady`), so its callback is called before `withConnection` returns; `_releaseConnection` returns null when nothing is left to wait for. `daravel_mysql` takes and gives back a connection itself (`takeReady`, `lend`, `giveBack`; `LentConnection` is `_PooledConnection`), and one timer bounds all its waits. The clock is read once where it was read up to three times. | Speed. |

### Changes in behaviour (`lib/src/wire/`)

Unlike those above, these change what the client does.

| File | Change | Why |
| :-- | :-- | :-- |
| `src/mysql_client/connection.dart` | `prepare()` and the auto-prepared statements of `execute()` go through the new `_prepareMakingRoom`: when the server refuses the prepare with error 1461 (`ER_MAX_PREPARED_STMT_COUNT_REACHED`, the same code on MySQL and MariaDB) while the connection keeps auto-prepared statements, the least recently used half of them (rounded up) is closed, counted in `evictions`, and the statement is prepared once more; a second refusal is thrown. Upstream threw the first refusal. | #781: `max_prepared_stmt_count` is shared by every connection of the server, and a connection that keeps statements can give some back instead of failing the query. |
| `src/mysql_protocol/column_utils.dart`, `src/mysql_protocol/packet/packet_binary_result_set_row.dart` | `columnShouldBeBinary` is true for STRING, VAR_STRING and VARCHAR columns in the binary character set (63), as for the BLOB types, and `columnShouldBeTextual` for those types in any other character set; the binary-protocol row decoder asks it for STRING, VAR_STRING and VARCHAR instead of always decoding them as UTF-8. `BINARY(n)` and `VARBINARY(n)` (and `CAST(... AS BINARY)`, `UNHEX()`, `UUID_TO_BIN()`, `INET6_ATON()`, `CHAR()`) arrive as `Uint8List` in both protocols. Upstream decoded them as UTF-8 with malformed bytes replaced by U+FFFD. | #522: every byte that is not valid UTF-8 was lost on read (a binary UUID lost six of its sixteen), and a value that is valid UTF-8 arrived as text instead of its bytes. |
| `src/mysql_client/connection.dart` | `AutoPreparedStatementCacheStats.prepares` (optional constructor parameter, 0 by default): every COM_STMT_PREPARE the connection sent, counted in `_prepare`. | #781: `daravel_mysql` counts prepares per connection name in its metrics. |
| `src/mysql_client/connection.dart`, `src/mysql_protocol/packet/packet_column_count.dart` | A payload split over several packets that grows past 1 GiB (the largest `max_allowed_packet`), and a result set announced with more than 65535 columns (COM_STMT_PREPARE counts them in two bytes; a table has at most 4096), end the connection with a `MySQLProtocolException`. | A broken or hostile server had the client collect packets without end. |
| `src/mysql_client/caching_sha2_auth.dart` | `_validateRsaPublicKeyParameters` also refuses a modulus under 1024 bits (`_minRsaModulusBits`); upstream took any odd modulus up to 16384 bits. A key that short fails with `FormatException('Invalid RSA modulus')` before the password is encrypted with it. | #853: the same floor as the core's check of a pinned key (`DB_MYSQL_SERVER_PUBLIC_KEY`), so a key the server hands over is held to the rules of one that is configured; under 1024 bits an RSA key is too weak. |
| `src/mysql_client/connection.dart` | `close()` before `connect()` has returned (state `fresh`, or the new `_connectRunning`, which covers the charset statement too) closes the socket with `_forceClose()`, and a `connect()` under way fails with `MySQLClientException('Connection closed')`. Upstream threw `Can not close connection` and left the connect running. | #884: nothing else could end a connect whose server stopped answering, in a TLS handshake or a statement, before its timeout. |
| `src/mysql_client/connection.dart` | `executeIf(query, send)`: runs a statement without parameters as text only when `send()` answers true, asked in `_execute` after its last `await` and right before the command is written (a private `_NotSent` is thrown and caught for false); `_execute` takes the optional `send`. | #207: the `KILL CONNECTION` of an orphaned session asks whether the supervisor still runs as it is sent, with nothing awaited in between. |
| `src/mysql_client/connection.dart` | `executeWithin(query, params, limit, mayKill, {numbers})` and `prepareWithin(query, limit, mayKill)`: the time limit is asked for when the command's turn comes, and again after the prepare, which it covers too; `limit()` may throw, and the command is then not sent. Past the limit `KILL QUERY` is sent only when `mayKill` accepts the second connection, and the KILL, the reply and what the command still sends after it (a prepare tried again after error 1461) get 5 s each; otherwise the connection is closed. `_applyQueryTimeout`, `_killRunningQuery` and `_execute` take these as optional arguments: `execute` with a `queryTimeout` works as before, and `daravel_mysql` no longer uses it: it kills without asking. | #845: a statement waiting behind others of its transaction gets the time its request has left at its turn; a server that stopped answering does not keep the connection; behind a load balancer the KILL does not reach another server's session of the same number. |
| `exception.dart`, `src/mysql_client/connection.dart` | A command past its time limit throws the new `MySQLTimeoutException`, a `MySQLClientException` with the text and prefix as before. | `daravel_mysql` turns it into `StatementTimeoutException` in client mode without reading the text. `isUnanswered` says that the server did not answer the `KILL` either, so that a write may still run. |
| `src/mysql_client/pool.dart` | `close()` also closes the connections being opened (the new `_connecting`, from `connect()` until the connection is added to the pool, `SET time_zone` and `onConnectionOpen` included), closing the socket of one that `close()` refuses because a statement is running. A connection whose TCP connect began before a `close()` is closed when it comes (the new `_closes` count). What waits for them fails with `Connection closed`. The pool still opens connections after a `close()`, as upstream's does. | #884: upstream's `close()` reached only the connections already in the pool, and a connect stalled in a TLS handshake or a statement ran on, then joined the closed pool. |
| `src/mysql_client/connection.dart`, `src/mysql_client/pool.dart`, `src/mysql_protocol/packet/packet_handshake_response_41.dart`, `src/mysql_protocol/packet/packet_ssl_request.dart`, `src/mysql_protocol/mysql_packet.dart` | Connection attributes: `createConnection(connectAttributes:)` and `MySQLConnectionPool(connectAttributes:)` (a function asked once per new connection); `MySQLConnection.connectAttributes`; the new `mysqlCapFlagClientConnectAttrs` (`CLIENT_CONNECT_ATTRS`, 0x00100000). When attributes are given and the server announces the capability, the handshake response (and the TLS request before it) sets the flag, and the response ends with the attributes: their length, then each key and value as length-encoded strings. Upstream sent none. | #207: `daravel_mysql` tags each connection (`daravel_tag`) so that ending a killed worker's session checks, in `performance_schema.session_account_connect_attrs`, that the connection id still names that connection. |
| `src/mysql_client/connection.dart` | `createConnection` asks the core's `ClientSockets` who opens a connection without TLS to a TCP address: `dart:io`, or the native engine (`package:daravel_native`). | #762: with the native engine the sockets of HTTP and of the database are on one event loop. |
| `src/mysql_client/connection.dart` | A server that sends data between its greeting and the TLS handshake is refused with `MySQLProtocolException('The server sent data before the TLS handshake')`: a further packet (`_startingTls`) or the start of one, read before the upgrade. What comes later fails the handshake, as before. | Such bytes are not part of the encrypted connection. |
| `src/mysql_client/connection.dart` | In `transactional()`, error 1213, 1206 (the lock table is full) or 1020 (MariaDB, `innodb_snapshot_isolation`) is kept in the new `_transactionEndedBy`: the callback's later commands, those already waiting for their turn, and the `COMMIT` are not sent and throw a `MySQLServerException` with the same code (`_inTransactionOf`). `ROLLBACK` and closing a prepared statement are still sent. The error counts also when it answers a statement past its time limit, whose caller gets the timeout: `_applyQueryTimeout` waits for that answer before the next command's turn (`transaction_ended_late_test.dart`, Daravel's own). | The server has rolled back the whole transaction and the session is in autocommit: upstream sent what followed, and it stayed in the table. |
| `src/mysql_client/connection.dart` | `transactional(rollbackLimit:)`: past it without an answer to the `ROLLBACK`, or to a command before it, the connection is closed (`transaction_that_hangs_test.dart`, Daravel's own). | The `ROLLBACK` waits behind the running command. When the server has gone silent, the caller waited for good and the pool had one place less. |
| `src/mysql_client/connection.dart` | `transactional(limit:)`: past it without an answer to the `START TRANSACTION`, the `COMMIT` or the `DO 0` of `settleEnds()`, the connection is closed. In a transaction the time of `executeClosingAfter` counts from the turn of its command (`transaction_that_hangs_test.dart`, Daravel's own). | As for the `ROLLBACK`: the transaction waited for ever for a server that says nothing any more. |
| `src/mysql_client/connection.dart` | `transactional()`: once the callback has returned, the commands it left behind are waited for (and those of a `DB.transaction` level whose body has returned, which `TransactionLevel` of `package:daravel/database_driver.dart` tells), and the first of them that fails (`_transactionFailedAt`) ends the transaction: those behind it are not sent and throw a `MySQLClientException`, `ROLLBACK` is sent, and `transactional()` throws that error. The same for the commands that still wait when the callback throws. An error before the callback returned does not count. | Upstream sent `COMMIT` behind them: the transaction reported success, and kept the others, when one that nobody waited for had failed. |
| `exception.dart`, `src/mysql_client/connection.dart` | `transactional()`: a connection that ends after `COMMIT` was sent and before its answer throws `unknownCommit(error)`: the same message and class as before, and `UnknownCommitException` of `package:daravel/daravel.dart`. | The server may have committed. The application is told that nobody knows, and `DB.transaction(attempts:)` does not run its body again. |
| `src/mysql_protocol/mysql_comm_packet.dart` | A `String` of ASCII characters is written into the packet of an execute as it is; other text is encoded before, as it was. | Two copies and a list less for each text value. |
| `src/mysql_client/connection.dart` | New `inOneTurn(commands)`: the commands run in one turn of the queue; `_serialized` runs a command of the turn at once, and an `inOneTurn` inside the turn is part of it. | The driver prepares a text without bindings before it runs it. A `ROLLBACK` or `SAVEPOINT` called meanwhile came between the two, so the statement ran outside its transaction, or inside another savepoint. |
| `src/mysql_client/connection.dart`, `src/mysql_client/pool.dart`, `src/mysql_protocol/mysql_packet.dart` | The status flags of the answer that ends a command are kept: `MySQLConnection.transactionOpen` and `autocommit`, from the new `mysqlServerFlagInTransaction` (0x0001) and `mysqlServerFlagAutocommit` (0x0002). A connection released with a transaction open or with autocommit off is retired, unless it was opened with autocommit off (the new `openedInAutocommit`, set by the pool); `daravel_mysql` reads the same flags to fail the call. No statement is sent for it; after an error the pool's `SELECT 1` brings the flags, as an ERR packet has none. | Upstream lent it again: the next user got the open transaction with its locks, and its `BEGIN` committed what was left. |
| `src/mysql_client/connection.dart` | `MySQLConnection.transactionInDoubt`: whether a command failed while a transaction was open and no answer since has said that one is. A duplicate key (1062) of a statement that by its text ends no transaction does not count. | `CREATE`, `ALTER` and `DROP` commit. The driver opens the transaction again for a nested one, but not after an error, at which the server may have rolled back (1205 with `innodb_rollback_on_timeout`). |
| `src/mysql_client/connection.dart` | `MySQLConnection.mayHaveSaved`: whether something of the transaction of `transactional()` may be saved before its `COMMIT`. It has ended at least once, also when another one is open by now; or a statement was sent that may end it (`TransactionEffect` of `package:daravel/database_driver.dart`; `execute(isScript:)` and `executeWithin(isScript:)` say that a text may hold several), and no answer since proves that it is still the first that is open: the server's flag, in autocommit, when it has said so of this transaction before and nothing was sent that begins another. `hasEndedEarly`: whether it has ended by an answer or by the text of a statement, and not only may have by one that cannot be read, such as a call. | An answer can be lost, and an error has no flags: a client must not be told that nothing is saved when a `CREATE` or a `COMMIT` may have done its work. |
| `src/mysql_client/connection.dart`, `src/mysql_client/pool.dart` | `MySQLConnection.closeOnRelease`, false unless `daravel_mysql` sets it: the pool closes such a connection when it is released, after an error too. | A setting a transaction made for its session (`foreign_key_checks`) stayed for the next user: a rollback does not take a `SET` back. |
| `src/mysql_client/pool.dart` | `_wakeNextWaiter` takes a task out of the queue only when a connection is idle or can be opened (the new `hasRoom`), asked again for each task (`pool_order_test.dart`, Daravel's own). | A connection that closes, or fails to open, wakes twice. The second task found no room and queued again behind all the others: under steady load some never had their turn and failed with `PoolExhaustedException`. |
| `src/mysql_client/connection.dart`, `src/mysql_protocol/mysql_packet.dart`, `exception.dart` | `MySQLConnection.readTogether()` sends several prepared reads and a `COM_PING` behind them in one write (`ReadBatch`, `BatchedRead`). The results are given out only once the answer to the PING is there and nothing is behind it. An answer too many, too few, of another form or with other columns closes the connection and fails the batch with `BatchLostException` (`shared_batch_test.dart`, Daravel's own). `turn`, `turnBegan` and `stop` (a `KILL QUERY` that `mayKill` allows; false when it was sent and may still come, as its own connection ended before the answer) let the driver take out one read that holds up the others; `kills`, `killedFrom`, `tellsWhatItStops` and `mayBeCut` say which answers may be those of a read that was stopped without an error. | Short reads that wait for a connection cost one write together (`DB_MYSQL_SHARED_READS`). |
| `src/mysql_client/connection.dart` | `answersInOrder()`: whether `SELECT 1`, an unknown command and a PING in one write get their answers in that order; `isFree`: no transaction is open and autocommit is on. | ProxySQL and MaxScale do not answer in order. |
| `src/mysql_client/pool.dart` | `lend(isOver:)`: a waiter whose work was done meanwhile is passed over when its turn comes. | A read that went along with another needs no connection of its own any more. |
| `src/mysql_client/pool.dart` | `whyNone`: why the last connection could not be opened, while the pool has none at all (`late_refusal_test.dart`, Daravel's own). | A task that gave up waiting while the server was gone was told that the pool was full, or that the server was, when that was so before. |
| `src/mysql_client/time_limit.dart` | `end` compares the callback with `==`, not with `identical` alone (asked first, as it is mostly the same object). | Two tear-offs of one method are equal but not identical, so the limit of a finished command stayed armed. |
| `src/mysql_client/connection.dart` | A command past its time limit gives its result when the server has confirmed it after all with an OK, a script with nothing but OKs. Rows still count as a timeout: `SELECT SLEEP(5)` gives a row when it is killed; and so does, on MariaDB, the OK of an `UPDATE` or a `DELETE` that changed nothing, which it gives at times to one that it has stopped (`isMariaDb`; `confirmed_late_test.dart`, Daravel's own). | What the server has confirmed is done. |
| `src/mysql_client/connection.dart` | In `transactional()`, once the callback has ended the transaction with a `COMMIT` or `ROLLBACK` of its own, its later statements are not sent and throw a `MySQLClientException`, until it begins another. What commits by itself (`CREATE TABLE`) is as before (`transaction_ended_by_body_test.dart`, Daravel's own). | Such a statement is in no transaction. |
| `src/mysql_client/connection.dart` | Every execution of a prepared statement has the types of its parameters; upstream leaves them out when they are those of the last one (`parameter_types_test.dart`, Daravel's own). | A proxy may keep them for the text of a query, for all statements that have it. |
| `src/mysql_client/connection.dart`, `src/mysql_protocol/mysql_comm_packet.dart` | A `BigInt` that a `BIGINT` holds is sent as a number: as an `int`, and from 2^63 to 2^64 - 1 as an unsigned `BIGINT`, the type 0x08 with the flag 0x80, under a code of its own among the types of the parameters (`mysqlParamTypeUnsignedLongLong`). Any other is its text, as before (`parameter_types_test.dart`, Daravel's own). | A `BIT` takes a text for bytes: 5 was stored as 53, and what was read from a `BIT(64)` could not be written back ("Data too long"). |
| `src/mysql_client/connection.dart` | The status flags of every answer of a script are kept, not only of the last. | A script that fails after a `COMMIT` in it has ended the transaction. |
| `src/mysql_client/connection.dart` | `MySQLConnection.ends` (`BodyEnds` of `package:daravel/database_driver.dart`): how the callback of `transactional()` has ended the transaction, by the flags of each answer and, where these cannot say it, by the text (`_Seen`). After an error that may have ended it, `DO 0` asks for the flags: before the next statement that may end it too, and in `settleEnds()` (`transaction_body_ends_test.dart` and `odd_ends_test.dart`, Daravel's own). | An error comes without flags, and `DB.transaction` said that work was saved which a script or a procedure had rolled back. |
| `src/mysql_client/pool.dart` | When the server refuses a connection because it has none left (1040, 1203, 1226) and the pool has others, open or opening, the task waits for one of these, where it would stand had it waited from the start (`_queue`), and the pool opens none for a second (the new `_mayOpen`, `_refusedSince`; `onFull` tells the driver); then those that wait ask again (`_askAgainLater`) (`server_full_test.dart`, Daravel's own). | Upstream failed the task, and each that waited behind it, though the pool had connections that would have served them. |
| `src/mysql_client/pool.dart`, `exception.dart` | When `onConnectionOpen` throws `OpenAnotherException`, the pool opens another connection in the same place, twice at most (`_open`; `shared_reads_test.dart`, Daravel's own). | What the driver asks a new connection can end it behind a proxy, and the query that needed it failed. |
| `src/mysql_client/connection.dart` | The `SET` of the character set in `connect()` also has `@@autocommit=1` (`server_autocommit_test.dart`, Daravel's own). | Where the server opens its sessions with autocommit off, what a query wrote outside a transaction was rolled back when its connection closed, and MySQL 8.4 says in its flags that autocommit is on. |
| `src/mysql_client/pool.dart` | `SET time_zone` and `onConnectionOpen` of a new connection have `timeoutMs` as well; past it, its socket is closed (`opening_that_hangs_test.dart`, Daravel's own). | A server that stopped answering after the login kept the place in the pool for ever. |
| `src/mysql_client/pool.dart` | `closeForGood` lends nothing from its call on (`takeReady`, `_getFreeConnection`; `silent_server_ends_test.dart`, Daravel's own). | While it closed the first connections, a free one still went to a caller, and was closed under its statement. |
| `src/mysql_client/pool.dart` | A connection whose `SET time_zone` or `onConnectionOpen` throws is closed (`_open`; `opening_that_fails_test.dart`, Daravel's own). | Upstream kept its socket open, in no list: each attempt left one more session on the server. |
| `src/mysql_client/pool.dart` | The `SELECT 1` that a connection is asked after `idleTestThreshold` has `timeoutMs`, as the one after an error had (`rested_connection_hangs_test.dart`, Daravel's own). | A server that says nothing any more would keep the connection's place in the pool. |
| `src/mysql_client/connection.dart`, `src/mysql_protocol/result_columns.dart` | `isMariaDb`, and `serverLimit` for its `max_statement_time`, both set by `daravel_mysql`: behind each answer, error or batch that took that long the server is asked in the same turn for the session's `Max_statement_time_exceeded` (`_LimitCheck`, 3 s at most; meanwhile the time of the command does not end, `TimeLimit.settling`). When it has hit one more than it said, a command that may have been stopped so fails with error 1969 (`_settle`, `_mayBeCut`, `RowCollector.values`), and a `BatchedRead` has `mayBeCut`: one that took that long, and one that has found nothing once all up to it took that long, for an isolate that was busy reads several answers at once; when nobody knows (no answer, another session's, fewer than before, or the last question took that long itself), only a read, an `UPDATE` or a `DELETE` that has found nothing (`silent_limit_test.dart`, Daravel's own). `serverVersion` is that of the greeting. | MariaDB 11.8 ends some statements that it still plans without an error, as if they had found nothing. |
| `src/mysql_client/pool.dart` | The new `closeForGood()`: `close()`, after which the pool opens nothing (`shared_reads_test.dart`, Daravel's own). | A task that still waited when the pool closed was given a new connection, which nobody closed. Upstream's `close()` lets the pool be used again. |
| `src/mysql_client/pool.dart` | `close()` also closes the socket of a connection that waits for an answer, which `MySQLConnection.close()` refuses; `closeForGood()` fails the tasks that wait for a connection, and nothing is lent or kept after it (`silent_server_ends_test.dart`, Daravel's own). | The pool forgot such a connection and left it open, with its caller; when its answer came after all, it went to the next task of a pool that was closed. |
| `src/mysql_client/pool.dart` | The queue is a `LinkedList`, and `lend(waits:)` is given a `leave` that takes a task out that has given up waiting, wherever it stands; `waitingQty` is new, for the test (`silent_server_ends_test.dart`, Daravel's own). | It stayed, with its zone, until a connection was given back: while a long transaction had the last one, every request that gave up left one behind. |
| `src/mysql_client/connection.dart` | The second connection that sends a `KILL QUERY` is closed 5 s after it was opened, whatever was not answered by then; a plain `execute` with a `queryTimeout` closes its own connection when nobody knows whether the `KILL` was done (`silent_server_ends_test.dart`, Daravel's own). | Nothing limited its statements: with a server or a network that had stopped answering, each statement past its time left a connection open for good, and that `execute` waited for it for ever. |
| `src/mysql_client/pool.dart` | A pool with `retryOptions` never runs a transaction again after an `UnknownCommitException`, whatever `retryIf` says (`client_outcomes_test.dart`, Daravel's own). | The server may have committed it. By default it was run again after a reset during the `COMMIT`. `daravel_mysql` does not set `retryOptions`. |
| `src/mysql_client/connection.dart` | `execute(iterable: true)` of several statements whose first gives no rows completes once all have been answered (`client_outcomes_test.dart`, Daravel's own). | It completed with the first, and the error of a later one was told to nobody. `daravel_mysql` streams nothing. |
| `src/mysql_client/connection.dart` | `executeClosingAfter` outside a transaction has a timer of its own when it is queued behind other commands (`closingAfter(waits:)`; `client_outcomes_test.dart`, Daravel's own). | Its limit was kept on the one timer of the connection, where the next command with a limit replaced it: the write went out after its time. `daravel_mysql` never queues one so. |
| `src/mysql_client/pool.dart` | A connection that comes back with a transaction still open, or with autocommit not as it was opened, is closed, also when it was opened with autocommit off; one opened so whose transaction has ended goes on (`pooled_session_test.dart`, Daravel's own). | It went to the next caller with that transaction: what one had written was undone by the `ROLLBACK` of another, or saved by its `COMMIT`. |
| `src/mysql_client/connection.dart` | After a 1205 (lock wait timeout) in a transaction the server is asked once, with a `DO 0`, whether the transaction is still open, before anything more of it is sent; if not, all of it fails with that 1205; when the question fails, the next statement asks again (`lock_timeout_rollback_test.dart`, Daravel's own). | With `innodb_rollback_on_timeout` the server had rolled it back, and its answer does not say so: each later write of the body was saved at once, and the `COMMIT` succeeded. |
| `src/mysql_client/connection.dart` | `MySQLConnection.ofTransaction`: the connection whose `transactional()` runs the code that asks (`silent_server_ends_test.dart`, Daravel's own). | An advisory lock joins the session of a transaction that it is handed wrapped, and has to be given back on that session only. |

### Tests (`test/wire/`)

- `binary_temporal_text_test.dart` is Daravel's, not upstream's: it
  checks the binary DATE, DATETIME, TIMESTAMP and TIME text against a copy
  of upstream's `_parseBinaryDateTime` and `_parseBinaryTime` (#750).
- `time_limit_test.dart` is Daravel's, not upstream's: the one timer of a
  connection's time limits.
- `reply_splitting_test.dart` and `row_numbers_test.dart` are Daravel's,
  not upstream's: the same reply in one piece, cut at every byte and byte
  by byte gives the same result; and the numbers of `execute(numbers:)` are
  the ones the text spells.
- `coverage_types_test.dart`: "binary and varbinary keep every byte
  value" expects bytes where upstream's "binary and varbinary are decoded
  as UTF-8 text" expected text (#522).
- `binary_string_columns_test.dart` is Daravel's, not upstream's: it
  decodes BINARY, VARBINARY, BLOB, and ENUM and SET of the binary character
  set, in both protocols as bytes and CHAR, VARCHAR, ENUM, SET and TEXT as
  text (#522).
- `test_config.dart`: the server comes from Daravel's integration
  variables instead of upstream's `MYSQL_HOST`, `MYSQL_PORT`,
  `MYSQL_USER`, `MYSQL_PASSWORD`, `MYSQL_DATABASE` and `MYSQL_CA_CERT`:
  `DARAVEL_TEST_MYSQL_TLS` with the CA in `DARAVEL_TEST_MYSQL_TLS_CA` (both
  set, as in CI) over TLS with the certificate verified, otherwise
  `DARAVEL_TEST_MYSQL` without TLS (`MYSQL_SECURE=true` turns TLS on). New
  `skipWithoutServer()`; `MYSQL_RESTART_COMMAND` is read as before.
  Without TLS, `skipWithoutServer()` also registers a `setUpAll` that
  opens one connection with `allowPublicKeyRetrieval: true`: MySQL 8's
  `caching_sha2_password` accepts the tests' plain connections only once
  the server has cached the user's hash (upstream's CI runs MySQL 8 and 9
  over TLS, so its cache is always warm), and a fresh server or
  `FLUSH PRIVILEGES` has none.
- The eleven files that need a server (`concurrency`,
  `coverage_matrix`, `coverage_recovery`, `coverage_types`,
  `idle_disconnect`, `integrations`, `multi_statement`,
  `mysql_connection`, `mysql_features`, `pool`, `regression_protocol`)
  are `@Tags(['integration'])` and start `main()` with
  `if (skipWithoutServer()) return;`. `tls_security_test.dart` is tagged
  too; its last group needs the server and is skipped without TLS, as
  upstream's is; the other groups start their own servers.
- `mysql_features_test.dart`, "Auth: mysql_native_password": the current
  user is expected to contain `mysqlTestUser` (was the literal `'dart'`,
  upstream's CI user).
- `fuzz_decoders_test.dart`, `protocol_faults_test.dart`: the fixtures are
  read from `test/wire/fixtures`; the fuzz report names the first frame in
  `package:daravel_mysql/src/wire/` (was `package:mysql_dart/`); the JSON
  exchanges are read through `.cast<Map<String, dynamic>>()`
  (`avoid_dynamic_calls`).
- `regression_protocol_test.dart`, "Map, List, Set and BigInt parameters":
  2^64 - 1 comes back as a `BigInt`, since it is sent as an unsigned `BIGINT`
  (was its text); 2^64 is new there and comes back as text.
- `protocol_faults_test.dart`: once a fault dropped the connection, the call
  may also fail with the system's `SocketException` for a reset: closing a
  connection can reset it when the server had not read all the client sent.
  `connection_reset_test.dart` (Daravel's own) asks for a reset.
- `performance_regression_test.dart`: the four budgets are for the processor
  time of the isolate (Daravel's `OwnTime`), not for the time on the clock,
  which on a busy machine is that of other programs too.
- `strict-casts`, `strict-inference` and `strict-raw-types` (Daravel's
  analyzer modes): `as String` / `as String?` on `colAt`/`colByName`
  values (`dynamic`) in `concurrency`, `integrations`, `multi_statement`,
  `mysql_features`, `pool` and `test_config`; `<Object?>[]` for two empty
  expected lists in `coverage_matrix`; `<Future<dynamic>>[]` in
  `mysql_features`; `Future<void>.delayed` in `pool`.
- `prefer_final_locals`: `final` added by `dart fix` in
  `column_type_test.dart` (7) and `mysql_packet_test.dart` (24).
- `// ignore_for_file: cancel_subscriptions` in
  `coverage_recovery_test.dart` and
  `// ignore_for_file: cancel_subscriptions, close_sinks` in
  `tls_security_test.dart`: the subscriptions and sockets the lints name
  are the test's own: the sockets are destroyed by the test, and the
  subscriptions end with their stream; making the lints pass would mean
  restructuring the tests.
- `dart format`: lines of `multi_statement_test.dart` and `pool_test.dart`
  that upstream left unformatted, and, after the edits above, the lines
  they lengthened in `protocol_faults_test.dart`,
  `fuzz_decoders_test.dart`, `mysql_packet_test.dart` and
  `mysql_features_test.dart`.

## Analyzer and format

The copy is analyzed like the rest of the workspace (`dart analyze
--fatal-infos` with the root `analysis_options.yaml`): no directory is
excluded, and the only suppressions added are the `ignore_for_file` lines
above (upstream's own two `// ignore:` lines, in
`src/mysql_client/raw_socket_adapter.dart` and `mysql_features_test.dart`,
are kept).
`// @dart=3.6` keeps `dart format` on upstream's short style, which the
formatter uses for language versions below 3.7.
