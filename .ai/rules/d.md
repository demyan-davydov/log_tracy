# D Rules

## Scope

Applies to all D code of the repository: the program (`source/`), the engine (`engine/`), the utilities
(`utils/`), the C API of Sciter (`sciter-capi/`) and the scripts (`scripts/`).

## Build

- Build and test with ldc2. Keep the `-preview=in/dip1000/dtorfields` flags of `dub.sdl`
  when compiling by hand.

## Structure

- A package imports only the packages to its left (the order and what each package holds:
  `.ai/knowledge/architecture.md`, Packages). Unittests may import more.
- UI command logic that needs testing goes into Sciter-free modules (`ui/app_session`,
  `ui/filter_commands`), not into `MainWindow`: a new xcall is a method of the session, the
  window only reads its parameters and answers.
- Use camelCase.
- A class has one responsibility. A type that keeps state and behaviour together as one whole has ideally
  no more than seven fields: more is a smell, a reason to stop and look (Many Fields, Many Parameters
  below), not a ban (user, 2026-12-23). A struct that only carries data (a context, a record) has no such
  bound. A constructor of more than four parameters or a file past ~600 lines of code is a reason to look
  too. Where the look finds several classes in one, take out the state that goes together with
  its rules (the columns, a press of the mouse, the selection, the copy) into a unit of its own that is
  tested alone, and give the host's objects to a constructor as one struct (`TablePorts`). A new
  responsibility is not added to a big class: it gets a unit, and the big class only calls it.

## Many Fields, Many Parameters

A code smell, not a limit: it tells where to look closer, it proves nothing and asks for no
cut by itself.

- What counts is behaviour, not the keyword: a class or a struct with methods that keep state
  (in D many structs do the work of classes) is watched; a struct that is a plain slice of
  data (a record, a header, a line of a format, options, settings) is not.
- When to look: a change adds a field to such a type that already has 7 of its own
  state, or creates one with more than 7; a change adds a parameter to a function that already
  has about 5. Types that are already big are not reviewed again on every touch.
- What to look at: how its methods use the fields. Fields every method needs are fine.
  Smells to look for:
  - methods split into groups that touch different fields: several types in one
    (Large Class);
  - some fields always go together: a clump worth a name (Data Clumps);
  - several bools are one state: an enum;
  - a group serves only one feature or one phase of the object's life: an object of its own,
    absent when unused (Temporary Field);
  - for a function: it does two things, some parameters always travel together
    (Long Parameter List, a struct), a bool switches its behaviour (Flag Argument, two
    functions).
- A coordinator may hold many collaborators by nature; look at its own state besides them.
- What to do: if the new field joins a smell, say so in the review or before writing it, and
  propose the shape. Don't refactor the existing type in the middle of a feature unless the
  user agrees; otherwise note it in `docs/backlog.md`.
- The look may end in nothing; that's fine. 8, 10, even 20 fields are possible when they
  really are one responsibility, but the more there are, the less likely that is.
- A quick test: the `//!` comment states the responsibility in one sentence without "and".

## Red Flag: `out LogMessage`

Pass a `LogMessage` by `ref`, never `out`: `out` resets it to `.init` without its destructor
and leaks the buffer on every decode.

## Red Flag: Allocation or Mutable State in Decoding

Decoding a record allocates nothing (one reused buffer per `LogMessage`; a format that joins the
parts of a record may lay their bytes out in `LogMessage.scratch`, a second buffer allocated once).
A format instance is immutable after creation: the UI thread and the indexing threads call it concurrently.

## Red Flag: Matching User-Facing Text

Never match, parse or compare text meant for the user (error messages, labels). A text for the
user made by the backend is a `trText` template thrown in a `TrTextException`; carry what
logic needs in types.

## Red Flag: A Value of JS or Sciter in the Memory of D's Collector

A value of QuickJS (`quickjs_ng`'s `Value`, its atoms and strings) or of Sciter (`SciterValue`) counts the references
of its engine in a copy constructor and a destructor. Never keep one in a growing array of D (`~=`, `.dup`, `new
Value[]`), an associative array or a field of a class: an array that grows moves its values without their copy
constructor, and the collector later runs the destructors of the old block, freeing them a second time, or after the
runtime is gone. The compiler doesn't see it and the crash comes later, in the engine (a segfault in QuickJS: the
crashes of the MCP server in the journal of the experiment mcp-assist, 2026-12-18). Keep them in an array of the engine
(`context.newArray()`), in locals, or in a fixed array on the stack; read each one where it is.

## Known Traps

- A field of a class initialized by `new` (`private X _x = new X;`) is made once, at compile time:
  every object of the class shares that one object. Make it in the constructor.
- `std.datetime`'s `valid!"days"` halts the process on a month outside 1..12, even in release
  builds: check the month first.
- UFCS accessors (e.g. `formats/dlt/fields`) don't work through a pointer.
- Phobos auto-decodes narrow strings: `canFind` on `wchar[]` decodes to `dchar`. On hot paths
  compare code units.
- Never change a format's `id`: settings refer to it.
- ldc for Windows (`check-windows`) aborts with "Broken module found" on a `synchronized`
  block inside `scope (exit)` / `scope (failure)`: lock there with a `nothrow` helper
  (`lock_nothrow`, `unlock_nothrow`), as `mcp/running_calls` does (`countOut`).
- On Windows shutting a socket down doesn't return a `receive` that waits on it (POSIX does): the thread that
  reads waits in `select` on the socket and on the `WakeSignal` its stop fires (`log_core/tcp_transport`).
- `scanRecords` must keep resuming and leaving an incomplete last record for a later call. What of it can be read meanwhile
  a format tells apart (`UnfinishedRecordFormat.shownEnd`): only a part whose time, level and fields are those of the whole
  record, whatever comes after.
- `scanRecords` may get a window of the file, not the whole data (`domain/index/scan_window`): a `from`
  within the first bytes of its data (0, or below the size of a file header) is the start of the file, and
  nothing before `from - ScanWindow.lead` is seen. Decide about a record by the bytes after it, as a file
  that grows gives them (`final_` false): the end of a window is no end of the file. The corpus test of
  `scan_window` cuts the logs of a format the same through windows of any size: add a log of a new format to it.
- A pointer `in` gives into a map (built-in AA or `ptable/memory` `HashMap`) is not valid after anything adds to the map:
  it may grow and move its slots. Copy the value out first (`RowCache.entry`: a segfault on a long drag up, 2026-11-18).
