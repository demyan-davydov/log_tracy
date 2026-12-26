# Performance baseline

Reference numbers of `master` to compare a change against. Measure the change and `master` on
the same machine and log, one right after the other: the absolute numbers depend on both.

## How to measure

`node scripts/build.mjs bench <log> failed value` does all of the below for a branch against
`master` in one command (`docs/building.md`, "Measuring"); by hand:

`scripts/utils/bench_rows.d` loads a log, then fetches every row of the main view the way the table does
when it scrolls. It does this without a search and with each search given on the command line,
and it also fetches the rows of the search view. After each step it prints the memory of the
process. It builds against older checkouts too, so the same file measures `master` (copy it into
a `master` worktree) and a branch:

```sh
ldc2 -O3 -release -enable-inlining -i -preview=in -preview=dip1000 -preview=dtorfields -Isource \
    scripts/utils/bench_rows.d -of=/tmp/bench_rows
/tmp/bench_rows <log> failed value
```

- Each fetch figure is the best of 5 passes over all the rows, in ns per row. The first load reads
  the file from disk; later runs find it in the page cache. Run the benchmark three times and
  take the steady numbers.
- **Footprint** is what Activity Monitor shows: the memory of the process itself, without the
  clean pages of the mapped log. **Resident** includes those pages: about the size of the file
  once every row was read.
- The script and Sciter are not measured: this is the backend's part of a row only.
- `scripts/utils/bench_index.d` measures how the indexes build (offset, filter, search) in more detail.

## master at 86a26ac (2026-11-09)

- **Machine:** Apple M1 Pro, 10 cores, 32 GB, macOS; LDC 1.43.0, release build.
- **Log:** a DLT recording of a RichOS ECU, 481 745 787 bytes, 2 315 001 records (SHA-256
  starts with `5d040061a51877cd`). It is not in the repository; any log of a similar size and
  kind will do, as long as both sides are measured on the same one.
- **Searches:** `failed` matches 106 442 records (4.6 %); `value` matches 183 462 records
  (7.9 %).

| Step | Time | Footprint | Resident |
|---|---|---|---|
| start | | 1.3 MB | 2.7 MB |
| load (offset index) | 577 ms cold, 72 ms cached | 19.3 MB | 480 MB |
| search `failed` | 83–87 ms | 23.2 MB | 484 MB |
| search `value` (after `failed`) | 81–85 ms | 27.0 MB | 488 MB |

| Rows fetched | ns per row |
|---|---|
| main view, no search | 183 |
| main view, search `failed` | 183–184 |
| main view, search `value` | 183–184 |
| search view of `failed`, with the fragments of the chips | 132–133 |
| search view of `value`, with the fragments of the chips | 305–307 |

The footprint stays the same after the rows are fetched: fetching allocates nothing that stays. The
fragments of the chips are allocated by the GC, which reuses that memory.

## Indexes built by passes: `live-results` against master at 8947570 (2026-11-10)

`LogIndex` builds its indexes by passes over ranges since `live-results`
(`docs/stories/live-results.md`). A stage that runs alone (a filter or a search over a loaded
file) is still one scan, and costs the same:

```sh
node scripts/build.mjs bench --bench index --against master
```

- **Machine:** Apple M1 Pro, 10 cores, macOS; LDC 1.43.0, release build.
- **Log:** the one the generator writes (DLT, 256 MB, seed 1), query `error`; median (spread)
  of 3 runs a side, by turns, each number the best of its rounds.

| Step | master | `live-results` | Difference |
|---|---|---|---|
| offset index | 41.7 ms (40.3–50.3) | 41.8 ms (41.6–51.9) | +0.2 %, noise |
| filter | 61.8 ms (59–66.1) | 60.8 ms (60.7–61.1) | −1.6 %, noise |
| search | 61.5 ms (60.8–61.9) | 60.2 ms (60–61.3) | −2.1 %, noise |

Not measured by a benchmark: stages that follow each other (a filter or a search running with
the load, a search with a filter), where a stage takes `LogIndex.followRecords` records at a
time. In the app (debug build, the 1 GB log of the generator, 8.9 M records): a search after
the load ~1.5 s (~1.6 s before), a filter ~1.15 s (~1.25 s before), a search started at a third
of the load ends with it, ~2.3 s after it was asked for. See `docs/backlog.md` for what is
left to measure.

## Joined parts of DLT messages: `joined-parts` against master at 7063709 (2026-11-11)

The offset index asks every record of a DLT log whether it is a numbered part of a message
(`docs/stories/joined-parts.md`). A log without parts pays for the question only:

```sh
node scripts/build.mjs bench <log> --bench index --against master
```

- **Machine:** Apple M1 Pro, 10 cores, macOS; LDC 1.43.0, release build.
- **Logs:** written by the generator, 256 MB, seed 1, no parts; query `error`; median (spread)
  of 3 runs a side, by turns, each number the best of its rounds.

| Log | Step | master | `joined-parts` | Difference |
|---|---|---|---|---|
| `dlt` (2 235 643 records) | offset index | 41.8 ms (41.7–42.4) | 60.3 ms (59.6–62.9) | +44 %, ~8 ns a record |
| `dlt-v2` (2 017 236 records) | offset index | 46.8 ms (46.5–54.2) | 64.5 ms (64.4–64.9) | +38 %, ~9 ns a record |

The filter and the search don't change (within the noise). On a log of 1 GB the load takes
about 80 ms more.

## Frames of the painted table: `row-paint-d` before and after one pass a frame (2026-11-20)

`scripts/utils/bench_ptable.d` (`node scripts/test.mjs --module scripts/utils/bench_ptable.d`): a table of
1200×900 over a synthetic log of 200 000 rows, the log's columns, a measurer that walks the text
(no Sciter: the drawing of the text is not in it), 30 rows on the screen. A unittest build, not
optimized: only the comparison means something. The third round of 400 frames.

- **Machine:** Apple M1 Pro, macOS; LDC 1.43.0.

| Frame | before | after |
|---|---|---|
| a jump and a frame | 347 us | 347 us |
| the wheel's glide (`wheel`, `tick`, `paint`) | 240 us, 51 rows read | 229 us, 30 rows read |
| a scroll by pixels (`queueScroll`, `paint`) | 254 us, 31 rows read | 253 us, 31 rows read |
| the same rows drawn again (`repaint`, `paint`: a hover) | — | 155 us |
| two tables of one column host, A scrolled: a frame of A | 382 us, B reads 30 rows | 268 us, B reads none |

Before, every `prepare` of a frame began a pass, so a tick and the paint after it read the rows
twice, and the table that stood read and measured its rows on every frame of the other. A pass is
a frame now, and a table whose window did not move gives the column host what it measured last.

## Counts of an AI agent: `mcp` step 5 (2026-11-12)

The counts of `count_by` and `top_messages` (tools gone since 2026-12-11, with their module: a program's
`groupBy` and `topMessages` count now; a fold of the records into tables of groups, `utils/group_table`) on the pool of the agent (half the cores), and the window's
filter and search on the shared pool while such a count runs again and again:

```sh
ldc2 -O3 -release -enable-inlining -i -preview=in -preview=dip1000 -preview=dtorfields -Isource \
    scripts/bench_index.d -of=/tmp/bench_index
node scripts/build.mjs gen-log /tmp/big.dlt --format dlt --size 1G
/tmp/bench_index /tmp/big.dlt error --search-only --fold=app
/tmp/bench_index /tmp/big.dlt error --rounds=5 --agent-fold=app --agent-priority=low
```

- **Machine:** Apple M1 Pro, 10 cores (8 performance, 2 efficiency), macOS; LDC 1.43.0,
  release build.
- **Log:** `dlt` written by the generator, 1 GB, 8 942 422 records, seed 1; median of the
  rounds.

| Count | Time | Groups | Memory beyond the mapped log |
|---|---|---|---|
| by `app` (`count_by`) | 229 ms | 5 | none to speak of |
| by template (`top_messages`) | 104 ms to the limit of 1 000 000 groups: an error | 1 000 000 | ~160 MB while it counts |

The generator writes texts of random words: 7.8 M different templates of 8.9 M records, so a
count of templates of this log stops at its limit. A real log repeats its messages.

| The window, while an agent counts | filter | search |
|---|---|---|
| no agent | 231 ms | 230 ms |
| agent by `app`, usual priority | 327 ms (×1.42) | 331 ms (×1.44) |
| agent by template, usual priority | 371 ms (×1.61) | 378 ms (×1.64) |
| agent by `app`, lowest priority | 233 ms | 232 ms |
| agent by template, lowest priority | 231 ms | 232 ms |

A count of the lowest priority alone takes as long (230 ms by `app`). So the pool of the agent
runs at the lowest priority (`AgentScans`): the window doesn't slow down, the agent waits for
it. Linux gives a thread no lower priority without privileges: there it doesn't change.

## A compact offset index: `compact-index` against master at 7ad63f9 (2026-11-23)

The offset index keeps 4 bytes a record instead of 8 (`CompactOffsets`, `domain/index/offset_index`):
a block of 4096 records keeps its first offset once, a record its distance from it.

```sh
node scripts/build.mjs bench --bench index --against master
node scripts/build.mjs bench --against master
```

- **Machine:** Apple M1 Pro, 10 cores, macOS; LDC 1.43.0, release build.
- **Log:** written by the generator, DLT, 256 MB, seed 1 (about 2.2 M records); median (spread)
  of 3 runs a side, by turns.

| Step | master | `compact-index` | Difference |
|---|---|---|---|
| offset index | 72 ms (62–73.2) | 64.4 ms (63.2–75.6) | noise |
| filter `error` | 58.4 ms (58.2–59.5) | 59.2 ms (58.4–59.8) | noise |
| search `error` | 59.4 ms (59.4–60) | 59.3 ms (59–59.4) | noise |
| main view, no search | 127.1 ns a row | 127.1 ns a row | noise |
| search `failed`, main view, rows only | 164.1 ns a row | 163.2 ns a row | -0.5 % |
| footprint after loading | 18.7 MB | 10.2 MB | -45.5 % |
| footprint after search `failed` | 23.2 MB | 14.7 MB | -36.6 % |

The extra read of a block's start costs nothing measurable. On a log of 85 M records the offset
index takes about 340 MB instead of about 680 MB (by the arithmetic: not measured on such a log).

The same on the real RichOS log of the first section (481 745 787 bytes, 2 315 001 records;
`bench <log> --bench index` and `bench <log>`, against master at 7ad63f9, 3 runs a side):

| Step | master | `compact-index` | Difference |
|---|---|---|---|
| offset index | 94.6 ms (94.5–95.8) | 96.3 ms (95.6–103.4) | noise |
| records loaded | 91.3 ms (91.2–104.3) | 93.7 ms (93.5–105.3) | noise |
| filter `error` | 113.1 ms (112–113.9) | 111.8 ms (111.6–114.5) | noise |
| search `error` | 112.1 ms (112–114.6) | 112.1 ms (112.1–113.8) | noise |
| main view, no search | 200.5 ns a row | 201.6 ns a row | noise |
| search `failed`, main view, rows only | 224.9 ns a row | 225.1 ns a row | noise |
| search view of `failed`, with fragments | 104.1 ns a row | 104.0 ns a row | noise |
| footprint after loading | 20.1 MB | 11.4 MB | -43.3 % |
| footprint after search `failed` | 23.1 MB | 14.5 MB | -37.2 % |
| footprint after search `value` | 23.5 MB | 14.8 MB | -37.0 % |
| resident after loading | 481.2 MB | 472.5 MB | -1.8 % |

8.7 MB less for 2.3 M records: 4 bytes a record, as expected. The resident memory holds the
pages of the mapped log, as big as the file, which the OS drops for free; the footprint is the
memory it can't.

## The time summary of the records: `record-sets` stage 6 against master at f3e49fe (2026-11-23)

The summary was then made a stage of its own, built on request (the last subsection); since `time-sort` it is built
with the load again, as the last stage of each round of the pass ("The time summary in the load" below). What follows
first measured it inside the pass of offsets, which led to the stage of its own.

The pass of offsets also read the time of each record (`TimedFormat.timeOf`, by the headers or
the first line, no decoding) and keeps the times by blocks of 4096 records (`TimeSummary`,
`domain/index/time_summary`): the least, the most, the first and the last, how many have one,
whether they go in order. 4096 is a trial value: the size of a block is not measured yet.

```sh
node scripts/build.mjs bench build/bench/1g.dlt --bench index --against master
node scripts/build.mjs gen-log build/bench/1g.log --format text --size 1G
node scripts/build.mjs bench build/bench/1g.log --bench index --against master
```

- **Machine:** Apple M1 Pro, 10 cores, macOS; LDC 1.43.0, release build.
- **Logs:** written by the generator: DLT, 1 GB, 8 942 422 records; plain text, 1 GB, 15 412 127
  records (no time: no summary). Median (spread) of 3 runs a side, by turns, the log in the page
  cache.

| Step | master | stage 6 | Difference |
|---|---|---|---|
| DLT: offset index | 245.6 ms (241.6–279.7) | 302.3 ms (301.1–313.5) | +23.1 % |
| DLT: filter `error` | 231 ms (224.5–234.4) | 227 ms (226.5–228) | noise |
| DLT: search `error` | 225.6 ms (225.5–226.3) | 228.6 ms (226–230.7) | noise |
| text: offset index | 376.8 ms (375.2–396.3) | 381.3 ms (378.5–390.1) | noise |
| text: filter `error` | 312.7 ms (312.3–313) | 317.3 ms (317.2–317.6) | +1.5 % |
| text: search `error` | 315.3 ms (314.7–321.4) | 317.9 ms (317–319.1) | noise |

The text figures were taken before the last two changes below, which a log without a summary
doesn't run; its filter, which the summary doesn't touch, is likely the machine.

Where the DLT summary costs, on one thread (a `RecordStore` fed by hand, the best of 7; a
`sample` profile of 30 passes):

- the pass without the summary 233 ms, with it 289 ms: +56 ms;
- `dltTimeOf` (the storage header and the headers of the time) about 22 ms; the call through
  `TimedFormat` about 10 ms; `addTimes` and the loop of `findRecords` the rest.

Two costs were removed on the way: `DltFormat.timeOf` called `recordAt`, which looked for the next
storage header in all of the payload of every record (58 ms of the 75 ms of `timeOf`; the scan
already found the record sound), and `TimeSummary.add` divided by the length of a block on every
record. The pass was +42.9 % (350.8 ms), then +31.9 % (319.9 ms) before them.

Memory: 40 bytes a block, about 2 200 blocks for this log, taken by chunks of 1024 blocks: about
120 KB (by the arithmetic: not measured), against about 36 MB of the offset index.

### The summary as a stage of its own, on request (until `time-sort`)

The load reads no time again; the summary is built by a pass of its own once asked for
(`LogIndex.wantTimes`), in parallel (`domain/index/time_scan`), after the load, the filter and
the search have nothing left. Same machine; a logcat log of 512 MB (threadtime, 5 182 146
records) added, where reading the time in the load had made it 3.6–4 times slower (a whole
line parsed per record).

| Step | master | stage 6 | Difference |
|---|---|---|---|
| DLT 1 GB: offset index | 247.6 ms (245.9–264.9) | 256.4 ms (245.8–309.2) | noise |
| DLT 1 GB: filter `error` | 245.2 ms (236.9–255.3) | 226.2 ms (222.9–233.3) | -7.7 % (the machine: this code is the same) |
| DLT 1 GB: search `error` | 225.6 ms (224.8–237.5) | 233.3 ms (233–243) | noise |
| logcat 512 MB: offset index | 140.3 ms (139.1–153.6) | 137.9 ms (137.9–150.1) | noise |
| logcat 512 MB: filter `error` | 126.8 ms (126.3–127) | 129.6 ms (129.3–133.3) | +2.2 % (likewise) |
| logcat 512 MB: search `error` | 130.5 ms (128–133.9) | 129.7 ms (129.1–131.4) | noise |

The pass of the summary itself (a store loaded, then `foldTimeBlocks` of all its full blocks on
the shared pool, the best of 5): DLT 1 GB, 2 183 blocks, 13 ms; logcat 512 MB, 1 265 blocks,
55 ms. Paid once a reader by time asks (then the MCP tool time_range, now the record sets of a program), then by the new blocks only.

Stage 7 of the record sets folds the blocks through `foldTimes` (`domain/index/time_scan`), the
fold of the times of records it shares with the reads by time of the engine: two calls through
delegates a record (`recordAt`, `fold`) where `block.add` was inlined. The pass of the summary
alone, the same stand, the best of 9, three runs a side in turn: DLT 1 GB 12.5–12.7 ms before,
13.2–13.6 ms after (+6 %, +0.8 ms); logcat 512 MB 54.3–54.8 ms against 54.4–54.7 ms, noise.
Kept (the user's decision): under a millisecond once a summary is asked for, against a second
fold of the same shape. If it ever matters: `recordAt` and `fold` as template parameters.

The rows of the table after the review of the stage (`Records` carries its format as
`FormatFacets` and the blocks of the summary; `decode` reads the entry of a record once):
`node scripts/build.mjs bench --against master`, the generator's DLT of 256 MB, 3 runs a side.
Main view, no search: 126.8 ns a row (126–126.9) on master, 127.4 (127.2–129.2) here, +0.5 %;
the rows of a search, with or without fragments, and the memory: noise (±0.7 %).

## Rows of the views as bitmaps: `view-bitmaps` against master at 8c86b78 (2026-12-14)

The filter and search indexes keep a bucket of 65 536 records as a sorted array of 16-bit numbers
(up to 4096) or a bitmap of 8 KB (`utils/sorted_numbers`), instead of 4 bytes a record found. The
details, the commands and the intermediate results: `docs/experiments/2026-12-14-view-bitmaps.md`.

- **Machine:** Apple M1 Pro, 10 cores, macOS; LDC 1.43.0, release build.
- **Log:** written by the generator, DLT, 256 MB, seed 1 (2 235 643 records); median (spread) of
  3 runs a side, by turns.

| Step | master | `view-bitmaps` | Difference |
|---|---|---|---|
| filter `e` (2 217 522 shown) | 55.6 ms (54.5–56.3) | 56.0 ms (55.9–57.3) | noise |
| its rows | 8.5 MB | 0.3 MB | -96.7 % |
| filter `id=1234` (230 shown) | 60.3 ms (59.7–62) | 59.5 ms (58.3–60.6) | noise |
| its rows | 0.25 MB (a chunk) | 2 KB | -100 % |
| search `error` over the view filtered by `e` | 60.5 ms (56.4–61.9) | 59.1 ms (56.4–61.3) | noise |
| rows, with a cursor of the view (after `/code-review`, its own runs): | | | |
| main view, no search | 134.3 ns a row | 133.0 ns a row | noise |
| main view filtered by `e` (`bench_rows --view-filter=e`) | 133.9 ns a row | 135.0 ns a row | +0.8 % |
| search `e`, main view, rows only | 191.1 ns a row | 151.2 ns a row | -20.9 % |
| search view of `e`, with fragments | 380.2 ns a row | 381.8 ns a row | noise |
| search `id=1234`, main view, rows only | 150.9 ns a row | 147.9 ns a row | -2.0 % |
| footprint after search `e` | 22.1 MB | 13.9 MB | -37 % |

A row read by its position alone costs a search of the bucket and of the bit (about 46 ns more a
row in the table: 180.5 against 134.2 for the view filtered by `e`, 442.4 against 391.1 for the
search view of `e`); each view keeps where its rows were read last (`SortedNumbers.Cursor`), so
the next row is a step and the rows cost as on master. The found mark of the main view is a bit
now, not a binary search of the whole index. On a log of 85 M records a filter
that shows almost every record takes about 11 MB instead of about 340 MB (by the arithmetic).

## The sort by time: `time-sort` stage 2a, no comparison (2026-12-15)

The order of a log's records by time (`domain/index/record_order`, `domain/index/time_sort`), not wired into
the index yet: `master` has no such code to compare with, `bench --bench time-sort --against` only works
against a commit of the branch. The details: `docs/experiments/2026-12-15-time-sort.md`.

- **Machine:** Apple M1 Pro, 10 cores, macOS; LDC 1.43.0, `-O3 -release`.
- **Logs:** written by the generator, DLT, 1 GB, seed 1, `--time-order` of each line (8.94 M records); the best
  of 3; the peak is of malloc, sampled every 256 records.

| Log | Sort | Spans | Order | Peak | Rank to record in a row | Record to rank |
|---|---|---|---|---|---|---|
| in-order | 0 ms | identity | 0 | 0 | 0.14 ns | 0.6 ns |
| jitter | 682 ms | 6.50 M | 74 MB | 129 MB | 2.7 ns | 52 ns |
| jumps (9 runs over the same time) | 388 ms | 8.41 M | 96 MB | 128 MB | 1.6 ns | 62 ns |
| shuffled | 6 279 ms | 8.94 M | 102 MB | 245 MB | 1.2 ns | 151 ns |

The index of a filter of every 10th record goes to ranks in 9–88 ms and back in 9–18 ms.


## The time summary in the load: `time-sort` against master (2026-12-16)

The summary is the last stage of each round of the pass of the views (`LogIndex.runPass`): the load goes in parts of
`followRecords` while it follows, and the summary of a part reads its records while their pages are in the cache; it
has no pass of its own any more. The times come from short readers behind `TimedFormat.timeOf` (`dltTimeOf` reads a
storage header of version 1 in place; logcat threadtime reads the time of the usual line by its fixed places), and
`Records.timeOf` finds the time column once (`FormatFacets.timeKind`). Measured by the stand of
`docs/experiments/2026-12-16-time-in-load.md` and by `bench --bench index --against master` (master 9ce6dfc: the load,
then `wantTimes` and the pass of the summary; this tree: the load with the summary), the median of 3, M1 Pro, a hot
page cache, the machine busy:

| Step | master | this tree | Difference |
|---|---|---|---|
| DLT 1 GB: offset index | 249.9 ms | 261 ms (with the summary) | +4.4 % |
| DLT 1 GB: offset index and the time summary | 269.2 ms | 261 ms | -3.0 % (noise) |
| logcat 512 MB: offset index | 132.4 ms | 177.6 ms (with the summary) | +34.1 % |
| logcat 512 MB: offset index and the time summary | 191.2 ms | 177.7 ms | -7.1 % |

Measured again on master 70867262 (read-window: the offset stage reads the file in blocks, not through its mapping),
the same way, the DLT median of 3, logcat of 5:

| Step | master | this tree | Difference |
|---|---|---|---|
| DLT 1 GB: offset index | 263.6 ms | 308.6 ms (with the summary) | +17.1 % |
| DLT 1 GB: offset index and the time summary | 300.2 ms | 308.7 ms | +2.8 % (noise) |
| logcat 512 MB: offset index | 144.7 ms | 197.8 ms (with the summary) | +36.7 % |
| logcat 512 MB: offset index and the time summary | 204.7 ms | 197.9 ms | -3.3 % (noise) |

On read-window the gain of DLT is gone: the summary reads the times through the mapping of the file, which the load
doesn't touch any more, so the pages of a part are in the page cache but not mapped yet, as for a pass of its own
after the load (suspected, not profiled). The summary is ready about as soon as before, the end of the load is told
later. The stand `bench --bench load-times` reads the mapping in its load and shows no such change.

The load of a file is told before the summary of its last part, which follows in the same pass; the summaries of the
parts before it come before the end of the load, so its end is told later (logcat: about 90 ms a GB on this
machine). Work is added to every file of a format with times: master built the summary only when asked (the File
Info page, an agent's lease), this tree for every file as it loads it (the user's decision, so that the sort and
the File Info have it at once). The summary of a file never asked for is the price; one asked for is ready sooner.

It also reads every page of the mapping of the file, which both sides map, so they all become resident: `bench --bench rows --against master` (DLT 256 MB, the
median of 3) tells the resident memory after the load at 16.5 MB on master 70867262 and 272.6 MB on this tree, the
footprint 14.3 and 15.0 MB. The pages are clean pages of the file, which the OS takes back for free; after the
first search both sides hold them (275 MB). A file larger than the memory was not measured. A file read cold (one
that doesn't fit the page cache) was not measured: there the summary in the load saves a second read of the file.

## A floating point number as text: `utils/fixed_decimal` against `snprintf` (2026-12-23)

A float of a verbose DLT record is written with 8 digits after the point. `snprintf("%.8f")` of macOS takes a lock of
the whole process for every number, so the blocks of a scan waited for each other.

- **Machine:** Apple silicon, 10 cores, macOS 27.2; LDC 1.43.0, `-O3 -release`.
- **How:** a loop of 3 million numbers (`i * 0.37f + 1.5f`), on one thread, then the same loop on 10 threads at once.
  The time of a number on its thread. The formatting alone: a filter over a log with floats wasn't measured.

| | 1 thread | 10 threads at once | speedup |
|---|---|---|---|
| `snprintf("%.8f")` | 187 ns | 1690 ns | ×1.1 |
| `fixedDecimal` | 22 ns | 26 ns | ×8.6 |

Splitting text into records after the change of the longest line with CRLF (`TextFormat.scanRecords`, a million lines of
70 bytes, best of 15): 10.1 → 11.2 ns a record, of a multiline format 14.5 → 16 ns.

## Scans that read ahead and decode no payload: `value-summary` (2026-12-26)

The filter, the search and the count for the statistics of File Info read their blocks ahead (`domain/index/read_ahead`): on a log of 15.6 GB, larger
than the cache, about three times faster. On a log in the cache the copy costs about 12 %: a filter that needs no payload wins it back with
room to spare, a search and rules on the payload pay it. The tables and the conditions: `docs/experiments/2026-12-26-quick-filter-time.md`; the
count by the values of the columns: `docs/experiments/2026-12-26-value-summary.md`.
