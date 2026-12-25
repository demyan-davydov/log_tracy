// Cuts the films and the pictures of the site out of what film.mjs took: a page in headless Chrome draws every frame (the
// window, the dialog over it, the pointer, its presses, the moves of the camera) and ffmpeg packs them. The films of all
// scenes are made at once. Needs ffmpeg and Chrome. The steps: .ai/workflows/site-screenshots.md.
//   node scripts/utils/site-shots/cut.mjs [<scene> ...]   default: all there are in build/demo/film/
import { spawn } from "node:child_process";
import { existsSync, mkdirSync, readdirSync, readFileSync, writeFileSync } from "node:fs";
import { root } from "./stage.mjs";
import { runPage } from "./chrome-page.mjs";

const films = root + "build/demo/film/";
const out = root + "site/media/";
const fps = 30;

const wanted = process.argv.length > 2 ? process.argv.slice(2)
    : readdirSync(films).filter(scene => existsSync(`${films}${scene}/scene.json`));
mkdirSync(out, { recursive: true });

// The page that draws a scene and sends its frames here in order
async function drawScene(scene, fps, width) {
    const [fullWidth, fullHeight] = scene.size, points = fullWidth / 2;
    const height = Math.round(width * fullHeight / fullWidth / 2) * 2;
    const canvas = new OffscreenCanvas(width, height), g = canvas.getContext("2d", { alpha: false });
    const pictures = new Map();
    const picture = file => {
        if (!pictures.has(file)) pictures.set(file, fetch(file).then(r => r.blob()).then(createImageBitmap));
        return pictures.get(file);
    };
    const ease = x => { x = Math.min(1, Math.max(0, x)); return x < 0.5 ? 4 * x ** 3 : 1 - (-2 * x + 2) ** 3 / 2; };
    const mix = (a, b, x) => a.map((v, i) => v + (b[i] - v) * x);

    // The dialog stands in the middle of the window, under a title bar of its own
    const bar = 28;
    const dialogAt = frame => {
        const [w, h] = frame.dialogSize.map(v => v / 2);
        return [(points - w) / 2, (fullHeight / 2 - h - bar) / 2 + bar, w, h];
    };
    let time = 0, pointer = [points * 0.7, 420], camera = [points / 2, fullHeight / 4, 1], dialogPlace = null;
    const shots = scene.frames.map(frame => {
        if (frame.dialog) dialogPlace = dialogAt(frame);
        const at = frame.inDialog ? [frame.inDialog[0] + dialogPlace[0], frame.inDialog[1] + dialogPlace[1]] : frame.at;
        const shot = { ...frame, start: time, end: time += frame.ms, from: pointer, to: at ?? pointer, look: frame.zoom ?? [points / 2, fullHeight / 4, 1] };
        pointer = shot.to;
        return shot;
    });
    const cameraMoves = [];
    for (const shot of shots) if (String(shot.look) !== String(cameraMoves.at(-1)?.look ?? camera)) cameraMoves.push(shot);
    const total = time, turn = 350; // the end melts into the beginning
    const cameraAt = t => {
        let seen = camera;
        for (const move of cameraMoves) {
            if (move.start > t) break;
            seen = mix(seen, move.look, ease((t - move.start) / 700));
        }
        return seen;
    };

    async function draw(t) {
        const shot = shots.find(s => t < s.end) ?? shots.at(-1);
        const [cx, cy, times] = cameraAt(t);
        const w = points / times, h = fullHeight / 2 / times;
        const x = Math.min(points - w, Math.max(0, cx - w / 2)), y = Math.min(fullHeight / 2 - h, Math.max(0, cy - h / 2));
        const k = width / w;
        g.setTransform(1, 0, 0, 1, 0, 0);
        g.imageSmoothingQuality = "high";
        g.drawImage(await picture(shot.file), x * 2, y * 2, w * 2, h * 2, 0, 0, width, height);
        g.setTransform(k, 0, 0, k, -x * k, -y * k);
        if (shot.dialog) {
            const [dx, dy, dw, dh] = dialogAt(shot);
            g.fillStyle = "rgba(0, 0, 0, .28)";
            g.fillRect(0, 0, points, fullHeight / 2);
            g.save();
            g.shadowColor = "rgba(0, 0, 0, .45)"; g.shadowBlur = 40 * k; g.shadowOffsetY = 12 * k;
            g.fillStyle = "#ffffff";
            g.beginPath(); g.roundRect(dx, dy - bar, dw, dh + bar, 9); g.fill();
            g.restore();
            g.save();
            g.beginPath(); g.roundRect(dx, dy - bar, dw, dh + bar, 9); g.clip();
            g.drawImage(await picture(shot.dialog), dx, dy, dw, dh);
            g.fillStyle = "#3a3a3a"; g.font = "600 12.5px Manrope, system-ui"; g.textBaseline = "middle"; g.textAlign = "center";
            g.fillText("Open from Archive", dx + dw / 2, dy - bar / 2);
            g.restore();
        }
        // The press: a ring going out from under the pointer
        const pressed = shots.findLast(s => s.click && s.start <= t);
        const since = pressed ? (t - pressed.start) / 420 : 1;
        const travel = Math.min(shot.ms, 750), moved = ease((t - (shot.end - travel)) / (travel * 0.85));
        const [px, py] = mix(shot.from, shot.to, moved);
        const size = 1.25 / Math.sqrt(times);
        if (since < 1) {
            g.strokeStyle = `rgba(201, 72, 44, ${1 - since})`; g.lineWidth = 3 * size;
            g.beginPath(); g.arc(pressed.from[0], pressed.from[1], (5 + 20 * since) * size, 0, 7); g.stroke();
        }
        g.translate(px, py); g.scale(size, size);
        const arrow = new Path2D("M0 0V17.5L4.1 13.6L6.8 19.8L9.9 18.5L7.2 12.4H12.8Z");
        g.shadowColor = "rgba(0, 0, 0, .35)"; g.shadowBlur = 5 * k; g.shadowOffsetY = 1.5 * k;
        g.lineJoin = "round"; g.lineWidth = 2.4; g.strokeStyle = "#fff"; g.stroke(arrow);
        g.shadowColor = "transparent"; g.fillStyle = "#15110f"; g.fill(arrow);
    }

    const send = async (address, type, quality) => fetch(address, { method: "POST", body: await canvas.convertToBlob({ type, quality }) });
    await document.fonts.load("600 12px Manrope");
    const count = Math.round(total / 1000 * fps);
    for (let i = 0; i < count; ++i) {
        const t = i * 1000 / fps;
        await draw(t);
        if (t > total - turn) {
            const last = await createImageBitmap(canvas);
            await draw(0);
            g.setTransform(1, 0, 0, 1, 0, 0);
            g.globalAlpha = 1 - (t - total + turn) / turn;
            g.drawImage(last, 0, 0);
            g.globalAlpha = 1;
        }
        await send("frame", "image/jpeg", 1);
    }
    // The poster: near the end, where the scene has come to its point
    await draw(total - 1200);
    await send("poster", "image/webp", 0.8);
}

// The main picture is not a film: as it is, packed by Chrome
async function drawPicture() {
    const image = await fetch("001.png").then(r => r.blob()).then(createImageBitmap);
    const canvas = new OffscreenCanvas(image.width, image.height);
    canvas.getContext("2d", { alpha: false }).drawImage(image, 0, 0);
    await fetch("poster", { method: "POST", body: await canvas.convertToBlob({ type: "image/webp", quality: 0.82 }) });
}

async function cut(scene) {
    const folder = `${films}${scene}/`, target = out + scene;
    const script = JSON.parse(readFileSync(folder + "scene.json", "utf8")), film = script.frames.length > 1;
    const packer = film && spawn("ffmpeg", ["-v", "error", "-y", "-f", "image2pipe", "-framerate", String(fps), "-c:v", "mjpeg", "-i", "-",
        "-vf", "scale=in_range=full:out_range=tv,format=yuv420p", "-c:v", "libx264", "-preset", "slow", "-tune", "animation", "-crf", "27",
        "-movflags", "+faststart", `${target}.mp4`], { stdio: ["pipe", "inherit", "inherit"] });
    await runPage(film ? drawScene : drawPicture, film ? [script, fps, 1600] : [], {
        head: `<style>@font-face { font-family: Manrope; font-weight: 600; src: url(manrope.woff2) }</style>`,
        file: path => path === "manrope.woff2" ? [readFileSync(root + "site/fonts/manrope-600.woff2"), "font/woff2"]
            : /^\d+d?\.png$/.test(path) ? [readFileSync(folder + path), "image/png"] : null,
        sent: (path, bytes) => path === "poster" ? writeFileSync(`${target}.webp`, bytes)
            : packer.stdin.write(bytes) || new Promise(done => packer.stdin.once("drain", done)),
    });
    if (packer) {
        packer.stdin.end();
        await new Promise(done => packer.once("close", done));
    }
    console.log(`site/media/${scene}`);
}

await Promise.all(wanted.map(cut));
