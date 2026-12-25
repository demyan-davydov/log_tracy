# Test Rules

## Scope

Applies to every fix and feature, D and script alike.

## Tests First

- Write the test, run it and see it fail for the right reason, then change the code and show
  it passes. A test that never failed proves nothing.
- For new code start from a compiling stub so the test fails at run time, not at compile time.
- If a test can't fail before the change (a regression guard for a refactor), say so instead
  of claiming it failed.
- Report the failure before and the pass after.

## Running

- All tests: `node scripts/test.mjs` (= `build.mjs test`; D unittests, "N test(s) run, 0 failed.",
  and the JS tests). JS only: `node --test "tests/js/*.test.mjs"` (node 22 takes no folder).
- `scripts/test.mjs` runs the D unittests of every package as one program (configuration `all-tests`) in up
  to four processes, a part of the tests each: a test shares no port, no name outside `tempDir` and no order with
  another. While working: `--changed`, only the packages changed since `master` and those that depend on them;
  before a merge, all of them.
- Without the script the D unittests have three runners of unit-threaded, each of the modules of its own folder:
  the program's (`dub test`, `source/`), the engine's (`dub test log_tracy:engine`) and its
  utilities' (`dub test log_tracy:utils`). A process runs its tests in one thread: each `unittest` block is a test
  of its own, a failed one doesn't stop the ones after it. Never run two `dub` at once in one tree.
- Some D tests: `node scripts/test.mjs --filter <name>` (a module, `utils.fsm`, or a test's
  full name; repeatable): `dub test <runner> --compiler=ldc2 -- <name>` of each runner whose
  folder has the module or package the name begins with.
- One module that doesn't depend on Sciter: `node scripts/test.mjs --module <file.d>`. It runs
  druntime's runner: no filter, a module's tests stop at the first failing `unittest` block.
- An agent runs them with `--brief` (`build`, `test`, `test --filter`, `test --module`, `dist`,
  `run.mjs`): one summary line when all pass, else the compile errors and
  failed tests with their places. The whole output is in `build/brief.log`: read it when the
  brief lines don't explain a failure.
- A failed run keeps its whole output in `build/test-failed-<time>-<pid>.log`: the failed test of
  a run that passes when repeated is named there. Don't cut the output of a run with `tail`.
- `build.mjs test` also runs `scripts/utils/check-ai-context.mjs`: a name of `.ai/` the code lost
  fails it. Fix the name, or add a right one to the `allowed` list of the script.

## Windows

CI runs the tests on Windows too, and what passes on macOS may fail there. Write a test that touches files or
paths so:

- A file a document holds open (mapped): Windows refuses `std.file.write`, `append` and `remove` of it. Append with
  `File(path, "ab")`. Close the document before the file is written anew or removed: the `scope (exit)` of the
  close stands after the one of the removal, so it runs first.
- Paths are joined by `buildPath` (D) and `join` (JS), in an expected value too, never by a "/" of a string
  compared with a joined path. A path of `import.meta.url` goes through `fileURLToPath`, not `.pathname`.
- A path put into JSON by hand is escaped: its backslashes break the text.

## Names and Output

- Every D `unittest` has a name: `@("<subject>: <what it checks>")` on the line before it, the
  subject the function or type tested (`parseKeyPress: modifiers by their names, in any case
  and order`), one subject: `--filter` matches the start of the name. The runner reports a
  failed test and filters by this name; a comment or a `///` above the test is no name, and a
  test without one is `<module>.unittest_L<line>`. A JS test fails on an unnamed one
  (`scripts/utils/d-test-names.mjs`).
- A test prints nothing: no `writeln` of the test's name or of "finished", no values for a
  look. The runner names the failed test; what a failure needs to explain goes into the
  message of its `assert`.

## What Gets Tested

- No new test for a look (a color, a shadow, sizes, spacing, a small visual fix) unless the user
  asks for one: change the code, adjust the tests the change breaks, and let the user look.
  Behaviour other code relies on (geometry, hit areas, data) is tested first as usual.
- A test checks a contract, not what the code happens to do now. A contract is what a caller or
  the user relies on: a doc comment, a data format, a requirement of `ux.md`. Ask: if this
  changed, would someone who relies on it be broken? The expected value comes from the
  contract, never copied from a run.
  - A format, a protocol, JSON keys, names of calls: the exact value is the contract.
  - A look (size, pad, colour, duration, threshold, wording): the contract is a relation
    (nothing overlaps, contents fit, the hit area matches what is drawn, edges line up, order,
    different states read differently). Expected values come from the named constants or from
    comparing two measured things, never a literal worked out from them. Numbers the test
    itself feeds in are fine.
  - A value picked by eye is no contract, also when the user named it ("make the padding of a
    cell 2 pt"): any other would break nothing. It is one only when the user requires it (this
    element is 20 px high, by design): such a value is written in `ux.md` with its number, and
    a test may assert it. By default a value is picked by eye; when the user's words suggest
    more, ask.
- A relation still has to fail when it breaks: a comparison true whatever the code does (a
  thing with itself, "differs" where one side may be missing) is no test.
- Of `ux.md` test the behaviour it names: what is shown and what is hidden, what an action
  does, which state says what. Not how a thing looks (an alignment, a font, a
  colour), unless `ux.md` requires that very value.
- The painted table (`ptable`, `ptable_text`, `ui/log_table`): its geometry is a contract other code
  relies on, keep its tests strict about the relation.
- The logic lives where it can be tested: Sciter-free D modules (`ui/app_session`,
  `ui/filter_commands`, the state machines) and Sciter-free script modules under `tests/js`.
- Keep tests deterministic: control clocks, randomness and external effects.
- A test that waits for another thread waits by `waitUntil` of `utils.test_wait`: it goes on at once when what it waits
  for comes and fails at the caller's line, saying what didn't come. A loop of its own (one that checks more on the way)
  is as good while it takes `testWaitLimit` and an `assert` in it says what didn't come. Never one that goes on
  silently when its deadline passes: such a test spends its whole limit on every run and nobody sees that it waited
  for nothing. A helper that waits passes on the `file` and `line` of its caller. In a thread that isn't the test's
  (a handler of a server, a gate in a source) a throw is no failure: a bounded loop there takes `testWaitLimit`.
- An allocator a test counts with (`StatsCollector`) whose address goes to an object of the GC
  (`allocatorObject(&stats)` given to a class, or to a struct inside one) is `static`, reset at
  the start of the test: the object is finalized later, and its frees, counted in `stats`, would
  write into the stack frame of whatever test runs then. Once it gave SIGBUS and wrong values in
  other tests that came and went with the order of the tests.
- DLT records for tests: `formats/dlt/testing_utils`. Tests never depend on `test_data/`: its
  logs are local, not in the repository. A whole log for a manual check or a benchmark:
  `node scripts/build.mjs gen-log` (same file for the same options and seed).
- Performance claims are measured, not guessed (`scripts/utils/bench_rows.d`,
  `scripts/utils/bench_index.d`, results in `docs/performance.md`): a branch against `master` with
  `node scripts/build.mjs bench`.
