# The Project's Web Page

## When

The user asks to change the web page (`site/`), to retake its pictures and films, or to retake the picture of the README.

| File | What it is | Made by |
|---|---|---|
| `site/index.html`, `site/de.html` | the page in English and in German: the same markup, each with its own texts | by hand |
| `site/style.css`, `site/page.js` | shared by the pages; the script plays the films in view and grows the gallery in the margin | by hand |
| `site/story/` | the detective story behind the page: `engine.js` draws (WebGL2, a woodcut), `actors.js` has the figures, `cases.js` the bugs of the last wall, `acts.js` the seven acts, `rings.js` what is written in the rings and on the slips, `story.js` ties them to the scroll, `follow.js` evens out its jumps | by hand |
| `site/media/act-*.webp`, `site/media/card.jpg`, `site/media/card-de.jpg` | a still of each act for a page that doesn't play it (`-tall` for an upright screen), the card of a link for each language | `stills.mjs` |
| `site/media/<scene>.mp4`, `.webp` | the films of the program with their posters, `main.webp` the picture | `film.mjs`, `cut.mjs` |
| `site/fonts/tracy-cut.woff2` | the display face: capitals (small letters are capitals too), Ä Ö Ü ß, digits, `. , : ! ? ' & / - + %`, no brackets, quotes or dashes | `scripts/utils/site-font/make.mjs` |

The scripts are in `scripts/utils/site-shots/`. A push of `site/` to `master` publishes the page (`.github/workflows/pages.yml`):
commit and push only when the user says.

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

## Languages

- A change of the English page is made in `site/de.html` in the same change. `tests/js/site-pages.test.mjs` compares the markup,
  the links, the code quoted, the scripts of the head and what the pages tell search engines (the words of it only by their
  number); it doesn't see that a sentence was reworded in one of them only.
- The texts are written anew in the language, not word for word; the reader is "du". The headline is a pun of its own: "Im Log
  ist der Wurm drin" (something is wrong with it, literally the worm is in it), so the bug is "er".
- The program has no German: its controls are named as it shows them (Find Similar, Settings), its pictures and films stay
  English. So do the slips on the last wall: German programmers say these words too, and each slip is cut to its word.
- A caption longer than the English one may cover the next: look at every act, wide and upright.
- Every page names itself as `canonical` and all of them as `hreflang`. A new language: its page, its `hreflang` and `og:locale:alternate`
  in every other page, its card in `stills.mjs`, its letters in `scripts/utils/site-font/make.mjs`, its entry in the test. With
  a third one think of building the pages from one markup (`docs/backlog.md`).
- No page links to the other yet and none is chosen by the language of the browser (the user, 2026-12-25).

## Films and Pictures

Needs ffmpeg, Chrome and a release build with the debug channel (`node scripts/build.mjs --release --debug-channel`).

```sh
node scripts/utils/site-shots/make-demo-log.mjs build/demo/headunit-media.dlt   # once: the log, its marks, ticket-4711.zip
node scripts/utils/site-shots/film.mjs                                          # all scenes, or their names: search like anchors archive mcp main
node scripts/utils/site-shots/cut.mjs                                           # the same names; all at once
node scripts/utils/site-shots/stills.mjs                                        # after a change of site/story/; or only the pictures named: card-de.jpg
```

`film.mjs` plays a scene in the window and keeps its pictures with the script of the pointer and the camera
(`build/demo/film/<scene>/scene.json`); `cut.mjs` draws the pointer, the presses, the camera and the dialog over them and packs
the film. A change of what is drawn over needs only `cut.mjs`. The client named in the `mcp` scene and its version are in
`mcp-demo.mjs`. To look at a film as a sheet: `ffmpeg -i site/media/search.mp4 -vf "fps=1,scale=640:-1,tile=4x3" -frames:v 1 sheet.png`.

The `alt` texts and the legend under the main picture (in every page) say what the pictures show: check they still do.

## Looking at the Page

`python3 -m http.server --bind 127.0.0.1` in `site/` (modules don't load from `file:`). Check the acts at a wide window and at an
upright one (each has its own camera for `aspect < 1`), the captions against the figures, reduced motion. On an iPhone the
bars of Safari leave 390×664 of the window: the detective of the first act has to be seen above the lead there.

Safari plays a film only from a server that answers ranges, which `http.server` doesn't. The simulator of iOS 16.2 crashes by
itself on macOS 27, more often with the story: a crash there says nothing of the page until it is seen elsewhere.

## The Picture of the README

`docs/images/screenshot.png` is the main picture of the site in a drawn window with a title bar and a shadow, 2592×1972. After
the scene `main` was taken anew:

```sh
node scripts/utils/site-shots/readme.mjs
```

The `alt` text in `README.md` says what it shows. Other `docs/images/screenshot-*.png` in the working copy are the user's: leave
them.
