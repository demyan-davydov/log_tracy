# Screenshots of the Site

## When

The user asks to retake the pictures of the project's web page. Two of them:

| File | Shows |
|---|---|
| `site/screenshot.png`, the same file as `docs/images/screenshot.png` (README) | three tabs (two DLT, one text), a search of chips with `&`, its highlights, anchors in both tables, a selected record |
| `site/screenshot-mcp.png` | the MCP Server page: an investigation with five findings and its programs, the record of the root cause selected |

Both are 2592×1972: a window of 1184×874 with its title bar and the macOS shadow, on a 2x
display. macOS only. A push of `site/` to `master` publishes the page (`.github/workflows/pages.yml`):
commit and push only when the user says.

Other `docs/images/screenshot-*.png` in the working copy are the user's: leave them.

## Rules

- A copy of the app of its own (`scripts/utils/app.mjs`), never the developer's running one; its
  MCP port is 47299.
- The desktop's mouse and keyboard are not used. `app.mjs key` and `type` were refused by the
  permission check of the agent: drive the window by `eval` and DOM events.
- Look at every picture before it replaces one of the site: tab names and log lines get published.
  The main shot is of a real log, and its lines name the customer (`daimler.HU_…`): the user
  has published them; say so again in the report. The MCP shot is of a made-up log only. Its
  program shows the absolute path of the repository.
- Anchors are to be seen in the upper table, not only in the results.
- No fixed long sleeps: look at the window (`shot`) and go on. The scroll after `reveal` is a
  glide: take the next picture a few seconds later.

## Prepare

The log of the main shot is `The-big-bad-15GB.dlt` (15 GB, 84 504 731 records, on the user's
machine, next to the repository). The records below are of that log; with another one, change the
anchors and the query in `prepare.mjs` and the records here.

```sh
node scripts/utils/site-shots/prepare.mjs ../The-big-bad-15GB.dlt
node scripts/utils/app.mjs start --release --settings build/demo/shot/settings.json --open build/demo/headunit-media.dlt --open build/demo/shot/cluster-kernel.log --open ../The-big-bad-15GB.dlt
```

`--open` sets the order of the tabs and shows the last one. Indexing the big log takes about a
minute: `Total:` at the right of the header stops growing.

## The Main Shot

Every command is `node scripts/utils/app.mjs eval '<code>'`.

1. The big log's tab first (its id is the third):

   ```js
   Window.this.xcall("reorderTab",3,0); onDocumentOpened(3); 1
   ```

2. Open the history of searches (it opens on `mousedown`):

   ```js
   document.$$(".btn-chip-history").filter(e=>e.state.box("width")>0)[0].dispatchEvent(new Event("mousedown",{bubbles:true})); 1
   ```

3. Take the query (`el.click()` does not reach these handlers, a dispatched event does):

   ```js
   document.$$(".btn-chip-history").filter(e=>e.state.box("width")>0)[0].$(".history-item .history-chips").dispatchEvent(new Event("click",{bubbles:true})); 1
   ```

4. Search, then wait until the count at the right reads `7 789 600`:

   ```js
   document.$$(".btn-chip-search").filter(e=>e.state.box("width")>0)[0].click(); 1
   ```

5. Scroll both tables to the anchors, select record 70304269 and give the upper table the focus
   (its selection is blue then):

   ```js
   const shown=s=>document.$$(".log-table-view").filter(e=>e.getAttribute("search")==s && e.state.box("width")>0)[0]; const [m,f]=[shown("0"),shown("1")].map(e=>(n,...a)=>Window.this.xcall("logTableCall",Number(e.getAttribute("table")),n,...a)); m("reveal",70304275,1); m("pickRow",70304269); f("reveal",f("rowOf",70304269,0)+6,1); shown("0").state.focus=true; 1
   ```

6. After the glide, fine-tune: the upper table starts with the wrapped row of 70304265, the lower
   one too. `pan` moves by pixels, positive goes down the log:

   ```js
   const shown=s=>document.$$(".log-table-view").filter(e=>e.getAttribute("search")==s && e.state.box("width")>0)[0]; for (const [s,dy] of [["0",89],["1",-58]]) { const t=Number(shown(s).getAttribute("table")); Window.this.xcall("logTableCall",t,"pan",dy,0); Window.this.xcall("logTableCall",t,"panEnd"); } 1
   ```

## The MCP Shot

```sh
node scripts/utils/app.mjs start --release --no-build --settings build/demo/shot/settings-mcp.json --open build/demo/shot/cluster-kernel.log --open build/demo/headunit-media.dlt
node scripts/utils/site-shots/mcp-demo.mjs
```

The script makes a closed investigation and "USB music stopped" with its programs and findings,
as the client `claude-code`. Set its version there to the current `claude --version`. Run it once:
a second run, or a failed call, stays in the list of calls, so start the copy anew.

1. Show the page:

   ```js
   document.$$(".bottom-tab[data-page=mcp]").filter(e=>e.state.box("width")>0)[0].dispatchEvent(new Event("click",{bubbles:true})); 1
   ```

2. Select the root cause, record 694479 (a click on its link did not scroll the table):

   ```js
   const e=document.$$(".log-table-view").filter(e=>e.getAttribute("search")=="0" && e.state.box("width")>0)[0]; const c=(n,...a)=>Window.this.xcall("logTableCall",Number(e.getAttribute("table")),n,...a); c("reveal",694479,1); c("pickRow",694479); e.state.focus=true; 1
   ```

3. After the glide, so that 694478 is the first row:

   ```js
   const t=Number(document.$$(".log-table-view").filter(e=>e.getAttribute("search")=="0" && e.state.box("width")>0)[0].getAttribute("table")); Window.this.xcall("logTableCall",t,"pan",99,0); Window.this.xcall("logTableCall",t,"panEnd"); 1
   ```

## Capture

`app.mjs shot` renders the content only. The window with its title bar and shadow is captured by
the system (the terminal needs the Screen Recording permission); it has to be the active one, or
its buttons are gray. `build/tools/window-list` is compiled by the first run of
`scripts/utils/screenshot.mjs`.

```sh
node scripts/utils/app.mjs eval 'Window.this.activate(true); 1'
build/tools/window-list $(node -p 'require("./build/app/state.json").pid')
screencapture -x -l<id> build/demo/shot/main.png
```

`<id>` is of the window with `"onscreen": true` and the width 1184; do not add `-o` (it drops
the shadow). Check the size with `sips -g pixelWidth -g pixelHeight`, look at the picture, then
copy it to the files of the table above (the MCP one as `mcp.png`), stop the copy
(`node scripts/utils/app.mjs stop`). The caption and `alt` texts are in `site/index.html`: check
they still say what the pictures show.
