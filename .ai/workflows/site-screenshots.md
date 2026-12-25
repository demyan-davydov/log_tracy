# The Project's Web Page

## When

The user asks to change the web page (`site/`), to retake its pictures and films, or to retake the picture of the README.

| File | What it is | Made by |
|---|---|---|
| `site/index.html`, `site/style.css`, `site/screenshot*.png` | the present page, until the new one takes its place | by hand |
| `site/detective.html`, `site/detective.css`, `site/page.js` | the new page, on trial at `/detective.html`; the script plays the films in view and grows the gallery in the margin | by hand |
| `site/story/` | the detective story behind the page: `engine.js` draws (WebGL2, a woodcut), `actors.js` has the figures, `cases.js` the bugs of the last wall, `acts.js` the seven acts, `rings.js` what is written in the rings and on the slips, `story.js` ties them to the scroll | by hand |
| `site/media/act-*.webp`, `site/media/card.jpg` | a still of each act for a page that doesn't play it (`-tall` for an upright screen), the card of a link | `stills.mjs` |
| `site/media/<scene>.mp4`, `.webp` | the films of the program with their posters, `main.webp` the picture | `film.mjs`, `cut.mjs` |
| `site/fonts/tracy-cut.woff2` | the display face: capitals (small letters are capitals too), digits, `. , : ! ? ' & / - + %`, no brackets, quotes or dashes | `scripts/utils/site-font/make.mjs` |

The scripts are in `scripts/utils/site-shots/`. A push of `site/` to `master` publishes the page (`.github/workflows/pages.yml`):
commit and push only when the user says.

To put the new page in the place of the present one: `detective.html` and `detective.css` become `index.html` and `style.css`
(the link to the style too), the `robots` line gives way to `<link rel="canonical" href="https://demyan-davydov.github.io/log_tracy/">`,
`screenshot.png` and `screenshot-mcp.png` are deleted, and so are this paragraph and the first row of the table.

## Rules

- A copy of the app of its own (`scripts/utils/app.mjs`), never the developer's running one; its MCP port is 47299.
- The desktop's mouse and keyboard are not used, nor its screen: the window draws itself into a picture (`stage.mjs`), so it
  may stand behind others.
- The logs of the page are made up (`make-demo-log.mjs`). Look at every picture before it is published: no folder of this
  machine, no name of a customer. `film.mjs` writes `~/tickets/` over the folders of the New Tab and of the archive's dialog.
- One theme, the light one (the user, 2026-12-25). The acts are dark by themselves.
- An act is a function of how far it is scrolled and of the time, nothing else: scrolling back plays it backwards.
- The page has to be read without the story: with reduced motion, without WebGL, without scripts and in Safari before 16.4
  (no `OffscreenCanvas`) the acts are stills, and a film is its poster with a link.
- The outcome in the alley is not shown.

## Films and Pictures

Needs ffmpeg, Chrome and a release build with the debug channel (`node scripts/build.mjs --release --debug-channel`).

```sh
node scripts/utils/site-shots/make-demo-log.mjs build/demo/headunit-media.dlt   # once: the log, its marks, ticket-4711.zip
node scripts/utils/site-shots/film.mjs                                          # all scenes, or their names: search like anchors archive mcp main
node scripts/utils/site-shots/cut.mjs                                           # the same names; all at once
node scripts/utils/site-shots/stills.mjs                                        # after a change of site/story/
```

`film.mjs` plays a scene in the window and keeps its pictures with the script of the pointer and the camera
(`build/demo/film/<scene>/scene.json`); `cut.mjs` draws the pointer, the presses, the camera and the dialog over them and packs
the film. A change of what is drawn over needs only `cut.mjs`. The client named in the `mcp` scene and its version are in
`mcp-demo.mjs`. To look at a film as a sheet: `ffmpeg -i site/media/search.mp4 -vf "fps=1,scale=640:-1,tile=4x3" -frames:v 1 sheet.png`.

The `alt` texts and the legend under the main picture (`site/detective.html`) say what the pictures show: check they still do.

## Looking at the Page

`python3 -m http.server --bind 127.0.0.1` in `site/` (modules don't load from `file:`). Check the acts at a wide window and at an
upright one (each has its own camera for `aspect < 1`), the captions against the figures, reduced motion. On an iPhone the
bars of Safari leave 390×664 of the window: the detective of the first act has to be seen above the lead there.

Safari plays a film only from a server that answers ranges, which `http.server` doesn't. The simulator of iOS 16.2 crashes by
itself on macOS 27, more often with the story: a crash there says nothing of the page until it is seen elsewhere.

## The Picture of the README

`docs/images/screenshot.png`: three tabs (two DLT, one text), a search of chips with `&`, its highlights, anchors in both
tables, a selected record. 2592×1972: a window of 1184×874 with its title bar and the macOS shadow, on a 2x display. macOS
only. It is of a real log, and its lines name the customer (`daimler.HU_…`): the user has published them; say so again in
the report. Other `docs/images/screenshot-*.png` in the working copy are the user's: leave them.

- Anchors are to be seen in the upper table, not only in the results.
- No fixed long sleeps: look at the window (`shot`) and go on. The scroll after `reveal` is a glide: take the next picture a
  few seconds later.

The log is `The-big-bad-15GB.dlt` (15 GB, 84 504 731 records, on the user's machine, next to the repository). The records
below are of that log; with another one, change the anchors and the query in `prepare.mjs` and the records here.

```sh
node scripts/utils/site-shots/make-demo-log.mjs build/demo/headunit-media.dlt
node scripts/utils/site-shots/prepare.mjs ../The-big-bad-15GB.dlt
node scripts/utils/app.mjs start --release --settings build/demo/shot/settings.json --open build/demo/headunit-media.dlt --open build/demo/shot/cluster-kernel.log --open ../The-big-bad-15GB.dlt
```

`--open` sets the order of the tabs and shows the last one. Indexing the big log takes about a minute: `Total:` at the right
of the header stops growing.

### The Shot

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

### Capture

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
copy it to `docs/images/screenshot.png`, stop the copy (`node scripts/utils/app.mjs stop`).
