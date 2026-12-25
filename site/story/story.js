// Ties the story to the page: which act is in view, how far it is scrolled, and draws it on the canvas behind the page.
// Loaded only where the page has the class "live"; where it can't be drawn after all, the class is taken off and the page
// shows the still pictures of the acts instead.
import { Woodcut } from './engine.js';
import { acts, makeMeshes } from './acts.js';
import { writing } from './rings.js';
import { follow } from './follow.js';

const page = document.documentElement, canvas = document.getElementById('stage');
const sections = [...document.querySelectorAll('.act')].map(element => ({ element, name: element.dataset.act,
  captions: [...element.querySelectorAll('.caption')].map(box => ({ box, from: +box.dataset.from, to: +box.dataset.to })) }));

// How much of the act is played: as much as has passed the middle of the window; the first act stands on its beginning
// before any scroll
function played(section, height) {
  const { top, bottom } = section.element.getBoundingClientRect(), long = bottom - top, first = section === sections[0];
  if (bottom < 0 || top > height) return null;
  const from = first ? 0 : height / 2, to = height / 2 - long;
  return Math.min(1, Math.max(0, (from - top) / (from - to)));
}

async function play() {
  const woodcut = new Woodcut(canvas), meshes = makeMeshes(woodcut);
  woodcut.setText(await writing());

  // The torch of the first act follows the pointer, and is left to itself a while after it stops
  const pointer = [0, 0, 0];
  let pointed = -1e9;
  if (matchMedia('(hover: hover)').matches) addEventListener('pointermove', e => {
    pointer[0] = e.clientX / innerWidth * 2 - 1; pointer[1] = 1 - e.clientY / innerHeight * 2; pointed = performance.now();
  }, { passive: true });
  const torch = [0, 0, 0];

  let last = 0, shown = null, scene = { at: 0, speed: 0 }, sharp = 1, slow = 0, frames = 0, asked = 0;
  function draw(now) {
    asked = 0;
    const height = innerHeight, passed = Math.min(100, now - last);
    let section = null, at = 0;
    for (const s of sections) { const far = played(s, height); if (far !== null) { section = s; at = far; break; } }
    canvas.classList.toggle('on', !!section);
    if (!section || document.hidden) { last = 0; return; } // asked for again by a scroll
    scene = section === shown ? follow(scene, at, passed) : { at, speed: 0 };
    shown = section;
    const p = scene.at;
    for (const { box, from, to } of section.captions) box.classList.toggle('on', p >= from && (p < to || to === 1));
    const near = 1 - Math.exp(-passed / 160), aimed = now - pointed < 6000 ? 1 : 0;
    torch[0] += (pointer[0] - torch[0]) * near; torch[1] += (pointer[1] - torch[1]) * near; torch[2] += (aimed - torch[2]) * near * .4;

    // A machine that can't keep up gets fewer points to draw, never more again
    if (last && passed < 100) { slow += passed > 24 ? 1 : 0; if (++frames === 40) { if (slow > 16 && sharp > .45) sharp *= .8; frames = slow = 0; } }
    last = now;
    const dpr = Math.min(devicePixelRatio, 2) * sharp, width = Math.round(canvas.clientWidth * dpr), tall = Math.round(canvas.clientHeight * dpr);
    if (canvas.width !== width || canvas.height !== tall) { canvas.width = width; canvas.height = tall; }
    woodcut.render({ ...acts[section.name]({ g: meshes, p, t: now / 1000, aspect: width / tall, pointer: section === sections[0] ? torch : undefined }), dpr });
    ask();
  }
  const ask = () => { asked ||= requestAnimationFrame(draw); };
  addEventListener('scroll', ask, { passive: true });
  addEventListener('resize', ask);
  document.addEventListener('visibilitychange', ask);
  ask();
}

play().catch(error => { console.warn('The story is shown in stills:', error); page.classList.remove('live'); });
