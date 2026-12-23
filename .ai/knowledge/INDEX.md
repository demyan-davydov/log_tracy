# Log Tracy Knowledge Index

## Overview

Log Tracy is a desktop viewer for DLT and text logs (macOS, Linux, Windows), written in D
with the Sciter UI framework through its own minimal binding. The UI is vanilla HTML/CSS/JS in
`resources/`, not Reactor style. Files can be ~1 GB: nothing loads a whole log into memory.

Use this file to choose the next context file. Do not load every file by default.

## Repository Guardrails

- Build and test with ldc2 through `node scripts/build.mjs` (commands in `AGENTS.md`, for
  people in `docs/building.md`). `node scripts/build.mjs test` runs the D unittests, the JS
  tests and `scripts/utils/check-ai-context.mjs` (names of `.ai/` the code lost): run it before
  saying a change is done.
- The packages and what each may import: `.ai/knowledge/architecture.md` (Packages).
- The files of `resources/` are built into the executable: a JS/CSS/HTML change needs a rebuild.
- `settings.json` sits next to the executable: every build folder has its own. Only the
  distribution (`dist`, `version (Installed)`) keeps it in the user's folder.

## Primary Context

- Architecture: `.ai/knowledge/architecture.md`
  - The overview: data flow from bytes to the table, the packages, the script ↔ backend bridge,
    settings, where to look. Read before a change that crosses packages or the script/backend
    boundary, and for a design review; of the four below, only those of the areas touched.
- The log table (`ptable`, `ptable_text`, `ui/log_table`, `ui/log_table_behavior`, `ui/sciter_table`,
  `ui/table_script`, `resources/log-table-*.js`): `.ai/knowledge/architecture-table.md`
- Record sets and programs (`log_algebra`, `log_script`): `.ai/knowledge/architecture-scripts.md`
- The MCP server (`mcp`, `ui/mcp_window`, `ui/mcp_control`, `ui/mcp_json`, `ui/connect_commands`, `ui/full_speed`,
  `resources/mcp-*.js`): `.ai/knowledge/architecture-mcp.md`
- Indexing, threads, streams, reload, archives, files sent in a log (`domain`, the sources of
  `log_core`, `utils/archive`, `ui/attachment_job`, `ui/archive_listings`):
  `.ai/knowledge/architecture-indexing.md`
- Formats and records: `.ai/knowledge/formats.md`
  - Formats, detection, `LogMessage`, adding a format.
- Filters and search: `.ai/knowledge/filters.md`
  - Filter rules, filter files, rule colors, the rule editor, search filters.
- The window and the script: `.ai/knowledge/ui.md`
  - Table columns and rows, document panels, menu, state machines, script modules, and the
    "if you need X, start here" map of `resources/`.

## Targeted Context

Load only when the task targets that area.

- Sciter behaviour and traps: `.ai/knowledge/sciter.md`
  - Before writing or debugging script/CSS that does anything beyond the obvious, and before
    blaming our code for a layout or event oddity.
- Translations: `.ai/knowledge/i18n.md`
  - Any text the user sees, in the script or the backend.
- Product background: `docs/formats.md` (formats supported and planned), `docs/fibex.md`
  (FIBEX decision), `docs/performance.md` (measurements), `docs/ui-guidelines.md` (visual
  standards), `docs/stories/` (why features are as they are).
