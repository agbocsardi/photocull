# CSQLite — vendored SQLite amalgamation

SQLite is in the **public domain** (<https://sqlite.org/copyright.html>). This
target ships the official single-file amalgamation unchanged so that macOS, the
Linux tests and the static `photocull-serve` Docker image all run the exact same
SQLite, with no system `libsqlite3` dependency and no `/usr/lib/libsqlite3.so.0`
at runtime (docs/ARCHITECTURE.md §2.2).

## Provenance

| | |
|---|---|
| Version | **3.55.0** (stable) |
| Download | <https://sqlite.org/2026/sqlite-amalgamation-3550000.zip> |
| SHA3-256 (sqlite.org) | `d1ae05ff834bde94ce8d795034d3727ea12fae09711b96703539ba580b824214` |
| SHA-256 | `c3408626159420e3096ff78825648787eb92e3e1250ecbae1ea096cfeb1fd782` |

The SHA3-256 above is the value published on sqlite.org/download.html and was
re-checked with `openssl dgst -sha3-256 sqlite-amalgamation-3550000.zip` after
download. Files taken from the zip, unmodified:

- `sqlite3.c`
- `sqlite3.h` → `include/sqlite3.h` (SwiftPM's header search path for this target)
- `include/module.modulemap` — ours, declares the `CSQLite` module as `[system]`

`sqlite3ext.h` is not vendored: extensions are compiled out
(`SQLITE_OMIT_LOAD_EXTENSION`).

### Updating

Download the new amalgamation, verify its SHA3-256 against sqlite.org, replace
`sqlite3.c` and `include/sqlite3.h`, update this table, and run
`scripts/test.sh` — the `SQLite` suite asserts
`SQLiteDatabase.libraryVersion` equals the version recorded here.

## Compile flags

Set in `Package.swift` (`cSettings: [.define(...)]`), so they apply to every
platform and are visible in one place:

| Define | Why |
|---|---|
| `SQLITE_THREADSAFE=1` | Serialized default: SQLite's own connection mutexes are compiled in, so a connection is safe to use from any thread. One connection is still used by one thread at a time (see below). |
| `SQLITE_DEFAULT_WAL_SYNCHRONOUS=1` | Connections that switch to WAL get `synchronous=NORMAL`, the durable-and-fast pair the WAL design in docs/ARCHITECTURE.md §2 relies on. `SQLiteDatabase.configure()` also states it per connection. |
| `SQLITE_DQS=0` | No double-quoted string literals: a typo becomes an error, not a silently different query. |
| `SQLITE_OMIT_DEPRECATED` | Drops the long-deprecated API surface we never call. |
| `SQLITE_OMIT_LOAD_EXTENSION` | Extensions cannot be loaded, so a server process cannot be made to execute arbitrary code through `load_extension()`. Also why `sqlite3ext.h` is absent. |
| `SQLITE_DEFAULT_FOREIGN_KEYS=1` | Foreign keys are on even for a connection that forgets the pragma; `configure()` still sets it explicitly. |
| `SQLITE_ENABLE_API_ARMOR` | Turns misuse (e.g. a null pointer from a bug) into `SQLITE_MISUSE` instead of a crash. |

One `unsafeFlags` entry, `-Wno-ambiguous-macro`, silences the amalgamation's
`MIN`/`MAX` notes against `sys/param.h`; otherwise it compiles warning-free.

## Linking

`pthread`, `dl` and `m` on Linux only (mirroring the image-core pattern in
`Package.swift`); on macOS the system libraries Swift already links cover them.
Nothing here links `libsqlite3`.

## Why a `CSQLite` module name

Apple's SDK provides a system `SQLite3` module. Importing it would link the OS
library — a different, older SQLite whose WAL behaviour we do not control. The
distinct name `CSQLite` makes the vendored copy the only one reachable from
Swift.

## Threading model used by the wrapper

The build is serialized-safe, but `SQLiteDatabase` opens connections with
`SQLITE_OPEN_NOMUTEX`: one connection per thread, used by one thread at a time,
so the per-statement mutex is not paid for. Concurrency between threads is
achieved with separate connections plus WAL and `busy_timeout`; never by
sharing one connection. See `Sources/PhotoCullCore/SQLiteDatabase.swift`.
