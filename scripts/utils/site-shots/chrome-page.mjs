// A page run in headless Chrome for the pictures of the site: it takes its files from here and sends what it has drawn back.
// Needs Chrome (its path in $CHROME, if not the usual one).
import { spawn } from "node:child_process";
import { createServer } from "node:http";
import { mkdtempSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

const chrome = process.env.CHROME ?? "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome";

// Runs `script`, the text of an async function called with `args`, in a page of its own until it ends.
// @param file - (path) => [bytes, type], what the page may fetch; null: there is no such file
// @param sent - (path, bytes) => what the page has sent by POST; the page waits for the promise it gives
export async function runPage(script, args, { head = "", file, sent }) {
    const page = `<!DOCTYPE html><meta charset="utf-8">${head}<script type="module">
        try { await (${script})(...${JSON.stringify(args)}); await fetch("/done", { method: "POST" }); }
        catch (e) { await fetch("/failed", { method: "POST", body: String(e?.stack ?? e) }); }
    </script>`;
    let browser, server;
    await new Promise((done, failed) => {
        server = createServer((request, response) => {
            const path = request.url.slice(1);
            if (request.method === "GET") {
                const [bytes, type] = path === "" ? [page, "text/html"] : file(path) ?? [];
                if (!bytes) return response.writeHead(404).end();
                return response.setHeader("Content-Type", type).end(bytes);
            }
            const parts = [];
            request.on("data", part => parts.push(part));
            request.on("end", async () => {
                const bytes = Buffer.concat(parts);
                if (path === "failed") failed(new Error(String(bytes)));
                else if (path === "done") done();
                else await sent(path, bytes);
                response.end();
            });
        });
        server.listen(0, "127.0.0.1", () => {
            browser = spawn(chrome, ["--headless=new", `--user-data-dir=${mkdtempSync(join(tmpdir(), "site-page-"))}`, "--no-first-run",
                "--enable-gpu", `http://127.0.0.1:${server.address().port}/`], { stdio: "ignore" });
            browser.once("error", failed);
        });
    }).finally(() => { browser?.kill(); server.close(); server.closeAllConnections(); });
}
