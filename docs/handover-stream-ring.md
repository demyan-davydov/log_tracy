# Stream ring (branch `stream-ring`): hand-over for the next session

Written at the end of the session of 2026-11-27, kept in the repository so that it travels with the branch. Everything a new
session (on any account) needs is here or in the files named here. **Reply to the owner in Russian**, even after English tool
output.

## State

- Branch `stream-ring`, made from `source-state` (the owner asked for a branch of its own for this task). Main checkout
  `/Users/demiandavidov/prj/log_tracy`. Nothing pushed, nothing merged.
- Commits of the task, on top of `source-state` (`ecbabdae`):
  - `41342d6d` step 1, bytes;
  - `69b18375` step 2, indexes;
  - `331428b6`, `a680b2e6` step 3, the trim of the indexes.
- Step 4 (the `LogDocument` policy) is written in the working tree, not committed: tests green on
  macOS, Windows and Linux type-checked. Reviewed (story, "Ревью шага 4").
- Tests green on macOS: `node scripts/test.mjs --brief`. Linux and Windows only type-checked:
  `ldc2 -mtriple=x86_64-pc-windows-msvc -o- -unittest -i -preview=in -preview=dip1000 -preview=dtorfields -Isource <modules>`, the
  same with `x86_64-linux-gnu`. Nothing ran on those systems.
- `source-state` itself is the unmerged branch of streams (TCP, UART, UDP as documents). It was rebased onto `master` at the start
  of this session. The owner brings `master` into a feature branch by **rebase, not merge**, and merges nothing until told.
- With step 4 a stream's document trims its log between passes and `RecordStore.trim` releases
  the bytes (`domain/ring_trim`). The table doesn't know of trims until step 5: blank rows on top,
  no crash. Don't merge step 4 without step 5.

## The task

A stream (`log_core/stream_source`: `StreamSource`, `SpoolWriter`, an anonymous spool file) grows on disk without a limit. The
ring keeps about the last 1 GiB of it: the head of the log goes away.

**The plan, the decisions and every review are in `docs/stories/stream-ring.md` (Russian). Read it first, whole.** Its steps:

1. bytes (done);
2. indexes (done);
3. `RecordStore` / `ViewIndexes` / `LogIndex` `trim`;
4. `LogDocument` policy;
5. the table and the script;
6. UI marks (discuss the UX first);
7. documentation.

## Decisions of the owner (don't reopen)

- **Holes in one sparse spool file**, not a wraparound file. Offsets never move; the head is punched out (`AnonFile.release`).
- **The writer thread punches the holes**, between its writes and once more as it ends (`SpoolHoles`). A head released after it ended
  keeps its disk till close.
- **Hard-coded limit 1 GiB** (`StreamSource.spoolLimit`), not changeable while a stream runs; a setting later.
- **The limit is soft**: the cut only at a record boundary, never past what the index hasn't parsed or an open join.
- **Absolute record/row numbers**: they don't change when the head goes.
- **The life limits of a stream end it hard** (`stopTaking`, `Link.disconnected`, ended, the bytes stay readable): 2^32 records, or
  the end of the address reserve (`spoolRoom` 1 TiB, with a fallback to the usual room). The same goes for every array with
  absolute numbering (step 3).
- **The ring is for streams only**, never for files.
- **No warning in the UI** when the file system makes no holes (FAT, HFS+): the spool grows, one line in the app log.
- **A DLT file transfer whose start was dropped** leaves the catalog whole (open ones too); its later packets open a new
  incomplete transfer without a name, as for a log begun mid-transfer. Its attachment id changes.
- **"Reopen as" (another format) over a trimmed capture** drops the anchors, starts at `head` and numbers its records from 0.

Trial values, **not decisions** (never write them down as decided):

- the trim portion: trim once the spool reaches limit + 64 MiB, back to the limit;
- `growStep` 64 MiB (`utils/mapped_file`).

## Done

**Step 1, bytes (`41342d6d`):**
- `AnonFile.release`: holes, made by `F_PUNCHHOLE` on macOS, `fallocate(PUNCH_HOLE)` on Linux, a sparse file plus
  `FSCTL_SET_ZERO_DATA` on Windows.
- `MappedFile`:
  - grows a 64 MiB step past EOF on Posix, every file, with a fallback to the file's end;
  - `of(handle, room)` with a fallback;
  - `dropHead` on Windows only, decommitting private memory.
- `ByteSource.State.head`.
- The `RingSource` interface (`limit`, `release`, `stopTaking`) on `StreamSource` and `SharedSource`.
- A used-up mapping ends the stream instead of making it `unreadable`.

**Step 2, indexes (`69b18375`):**
- `ChunkedArray.first` / `releaseBefore(n)`: whole chunks, absolute numbers. Call it only while nobody else reads the array.
- `CompactOffsets.releaseBefore`: the far offsets are kept.
- `BaseIndex.releaseBefore(position)`, and `lowerBound` from first.
- `nearestOf(position, first, count)`.

**Not yet verified:**
- the Windows test of `dropHead`;
- the fallback of the step mapping;
- hole punching cost on ext4 and NTFS fragmentation.

## Step 4: written, reviewed, not committed

Its plan, after the review of the architecture lens, is in the story (step 4, "Ревью плана шага 4"). The owner's
decisions of it: `TrimmedRows.head` / `StoreTrim.head` removed; anchors dropped on every reopen but Retry, files too, as
a separate change on `master` (session "Drop anchors on reopen (except Retry)"), which this branch takes by rebase.
One addition to the plan: `Document.stopTaking()`, which `AppSession.reopenWanted` calls when the reopen failed (the
document can't tell that itself). The formats were checked: none reads below the offset it is given. Its reviews and
the fixes are in the story ("Ревью шага 4"). Next: the owner's word on a commit, then step 5.

## Step 3 plan (as it was)

Its plan is in the story, step 3, with the review additions. In short:

- **`trim` in `RecordStore`, `ViewIndexes` and `LogIndex`.** The cut goes at most to `RecordStore.length()`.
  - `Records.first`.
  - The stages' `scanned` raised to the first live record; `MatchStage.restart` from it.
  - The unfiltered main view gets the first live record (`mainNearestOf`).
- **Joins** (`_joins`, `_fragments`): the bound is a binary search of the fragments by the offset of the first live record (their
  offsets grow). `Records.joinOf` searches from the first join.
- **Transfers** (`_transfers`, `_packets`): a transfer opened below the cut leaves the catalog whole, open ones too; its later
  packets open a new transfer as for a log begun mid-transfer (owner's decision, after the plan review).
- **Row entry points also check the start:** `fetchMainViewItem`, `fetchSearchViewItem`, `mainRecordAt`, `searchRecordAt`. In
  release a row below it reads through a null chunk pointer.
- **An overflow of any absolutely numbered array ends the stream.** Today it fails the pass: "too many records" in `log_index.d`.
- **`farCount`:** a bound instead of a measurement (none below 1 GiB by construction), see the story.
- The plan of step 3 was reviewed (architecture, performance); its final form is in the story, step 3.

**Hard rule:** don't wire `release` (step 4) before every reader stops at the head (steps 2–3, and the format detection readers
`FirstBytes`, `DetectedStreamFormat`, `choiceFor`/`createFormat`/`detectFormat` named in the story). On Windows a read below the
head is an uncaught fault.

## How the owner works (follow it)

- **Plan before code.** Show the plan of a step, have it reviewed if the owner asks, wait for a yes; again after a reviewer's
  report.
- **After each step:** a review by lenses (`/review`: rules, architecture, performance), plus `/code-review`. Join the reports, say
  what you would fix and decline with reasons, fix only on a yes. The reviews are recorded in the story.
- **Tests first:** see the test fail for the right reason (stub the new members so it compiles).
- **Never commit unasked.** Commit subjects: `stream-ring: <lower-case imperative>`, ending with the `Co-Authored-By` line of
  your model.
- **No app runs, screenshots or mouse clicks unasked**: edit and let the owner look.
- **No time guesses in the core.**
- **Values set "to try" are trials**, not decisions.
- **Keep the knowledge true:** `.ai/knowledge/architecture.md` was updated for step 1. The rest of the contracts are step 7.

## Files to read

- `AGENTS.md`, `.ai/INDEX.md`, `.ai/rules/INDEX.md`.
- `docs/stories/stream-ring.md`.
- The stream paragraphs of `.ai/knowledge/architecture.md`: "A source may grow", the spool.
- The code:
  - `source/log_core/byte_source.d`, `stream_source.d`, `shared_source.d`;
  - `source/utils/anon_file.d`, `mapped_file.d`, `chunked_array.d`;
  - `source/domain/index/record_store.d`, `views.d`, `transfers.d`, `offset_index.d`, `base_index.d`;
  - `source/domain/log_index.d`, `log_document.d`.
