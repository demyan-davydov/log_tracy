// What the page does besides the story (story/story.js): the films play while they are in view, and the bug's gallery grows
// down the margin of the sheets as they are scrolled. Without this script a film is its picture, a link to the film.
import { follow } from "./story/follow.js";

const still = matchMedia("(prefers-reduced-motion: reduce)").matches;

// ── The films ──

const { play: playLabel, pause: pauseLabel } = document.querySelector("main").dataset; // the button of a film, in the language of the page
const screens = new WeakMap(); // the screen of a film → its video
const inView = new IntersectionObserver(entries => {
  for (const { target, isIntersecting } of entries) {
    const video = screens.get(target);
    if (!isIntersecting) video.pause();
    else if (!target.classList.contains("paused")) video.play().catch(() => target.classList.add("paused"));
  }
}, { threshold: .3 });

// Its video is made only when the film comes near
const near = new IntersectionObserver(entries => {
  for (const { target, isIntersecting } of entries) if (isIntersecting) { near.unobserve(target); screenOf(target); }
}, { rootMargin: "80%" });

function screenOf(link) {
  const picture = link.querySelector("img"), screen = document.createElement("div"), video = document.createElement("video"), button = document.createElement("button");
  screen.className = "screen";
  Object.assign(video, { muted: true, loop: true, playsInline: true, preload: "metadata", poster: picture.src, src: link.href, width: picture.width, height: picture.height });
  video.setAttribute("aria-label", picture.alt);
  button.type = "button";
  const paused = off => { screen.classList.toggle("paused", off); button.setAttribute("aria-label", off ? playLabel : pauseLabel); };
  paused(still);
  screen.addEventListener("click", () => {
    paused(!screen.classList.contains("paused"));
    if (screen.classList.contains("paused")) video.pause(); else video.play();
  });
  screen.append(video, button);
  screens.set(screen, video);
  link.replaceWith(screen);
  inView.observe(screen);
}
for (const link of document.querySelectorAll(".film > a")) near.observe(link);

// ── The gallery in the margin ──

const svg = (name, attributes, ...children) => {
  const element = document.createElementNS("http://www.w3.org/2000/svg", name);
  for (const [key, value] of Object.entries(attributes)) element.setAttribute(key, value);
  element.append(...children);
  return element;
};
const wander = y => 60 + 17 * Math.sin(y / 173) + 9 * Math.sin(y / 71 + 1); // where the way is at `y`

// The way down with the short side ways of a bark beetle, as far as `height`; the beetle at its end
function gallery(sheet) {
  const main = svg("path", { class: "way", "stroke-width": 15 }), side = svg("path", { class: "way", "stroke-width": 5 });
  const legs = svg("path", { d: "M-9-6l-7-5M9-6l7-5M-10 1h-8M10 1h8M-9 8l-6 6M9 8l6 6M-3 15l-5 9M3 15l5 9", stroke: "#15110f", "stroke-width": 2.4, "stroke-linecap": "round", fill: "none" });
  const beetle = svg("g", {}, legs, svg("ellipse", { rx: 10.5, ry: 14, fill: "#22b07d", stroke: "#15110f", "stroke-width": 2.6 }),
    svg("path", { d: "M0-14V8M-6-6v6M-6 3v4M6-8v4M6 0v7", stroke: "#15110f", "stroke-width": 1.8, "stroke-linecap": "round" }),
    svg("path", { d: "M-8 9a8.5 8 0 0 0 16 0z", fill: "#15110f" }), svg("circle", { cx: -3.4, cy: 12.6, r: 2.5, fill: "#fff" }), svg("circle", { cx: 3.4, cy: 12.6, r: 2.5, fill: "#fff" }));
  const picture = svg("svg", { class: "gallery", "aria-hidden": "true" }, side, main, beetle);
  sheet.prepend(picture);
  let height = 0, crawl = null; // where the beetle is and its speed; null until it is put on the sheet as it is now
  return {
    sheet,
    cut() {
      height = sheet.clientHeight;
      crawl = null;
      let way = `M${wander(0)} -20`, twigs = "";
      for (let y = 0; y < height; y += 12) way += `L${wander(y).toFixed(1)} ${y}`;
      for (let y = 30, i = 0; y < height - 40; y += 19, ++i) {
        const x = wander(y), out = (i % 2 ? 1 : -1) * (22 + 17 * Math.abs(Math.sin(i * 2.7)));
        twigs += `M${x.toFixed(1)} ${y}q${(out * .6).toFixed(1)} 0 ${out.toFixed(1)} ${(9 + 5 * Math.sin(i)).toFixed(1)}`;
      }
      main.setAttribute("d", way);
      side.setAttribute("d", twigs);
    },
    // The beetle crawls after the scroll, `passed` ms further; on a sheet out of view it is at once where it should be.
    // True while it is still on its way
    grow(passed) {
      const { top, bottom } = sheet.getBoundingClientRect(), goal = Math.min(height + 40, Math.max(-40, innerHeight * .62 - top));
      crawl = crawl && bottom > 0 && top < innerHeight ? follow(crawl, goal, passed) : { at: goal, speed: 0 };
      const there = Math.abs(crawl.at - goal) < .1 && Math.abs(crawl.speed) < .001, y = crawl.at;
      const turn = Math.atan2(wander(y + 6) - wander(y - 6), 12) * -57.3 + Math.sin(y / 7) * 5;
      for (const path of [main, side]) path.style.clipPath = `inset(-30px -40px ${Math.max(0, height - y)}px)`;
      beetle.setAttribute("transform", `translate(${wander(y).toFixed(1)} ${y.toFixed(1)}) rotate(${turn.toFixed(1)}) scale(1.15)`);
      return !there;
    },
  };
}

const wideEnough = matchMedia("(min-width: 90.01rem)");
if (!still) {
  const galleries = [...document.querySelectorAll(".act + .paper")].map(gallery);
  let asked = 0, last = 0; // the time of the last frame, 0 after a rest
  const grow = now => {
    const passed = last ? Math.min(100, now - last) : 0;
    asked = 0;
    const crawling = wideEnough.matches && galleries.map(g => g.grow(passed)).some(Boolean);
    last = crawling ? now : 0;
    if (crawling) ask();
  };
  const ask = () => { asked ||= requestAnimationFrame(grow); };
  const sizes = new ResizeObserver(() => { for (const g of galleries) g.cut(); ask(); });
  for (const { sheet } of galleries) sizes.observe(sheet);
  addEventListener("scroll", ask, { passive: true });
}
