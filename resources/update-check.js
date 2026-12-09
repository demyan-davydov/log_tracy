// The check for a newer version of the program (the About dialog): the release GitHub
// calls the latest, compared with the version the program is built as. Sciter-free: the
// dialog asks for the release (platform.fetchJson) and shows what this module makes of it.

const releasesUrl = "https://github.com/demyan-davydov/log_tracy/releases";

// The latest release of the program: neither a draft nor a pre-release
export const latestReleaseUrl = "https://api.github.com/repos/demyan-davydov/log_tracy/releases/latest";

// @returns the numbers of `text` ("0.9.4", the tag "v0.9.4"), null if it is not a version
export function parseVersion(text) {
    if (typeof text !== "string") return null;
    const match = /^v?(\d+(?:\.\d+)*)$/.exec(text.trim());
    return match ? match[1].split(".").map(Number) : null;
}

// @returns > 0 if `a` is newer than `b`, < 0 if older, 0 if the same
export function compareVersions(a, b) {
    for (let i = 0; i < Math.max(a.length, b.length); i++) {
        const difference = (a[i] || 0) - (b[i] || 0);
        if (difference !== 0) return difference;
    }
    return 0;
}

// The version of the program: its leading numbers and whether a suffix follows them
// ("0.9.5-dev" is a build before the release 0.9.5), null if it starts with no version
function installedVersion(text) {
    if (typeof text !== "string") return null;
    const match = /^v?(\d+(?:\.\d+)*)(.*)$/.exec(text.trim());
    return match ? { numbers: match[1].split(".").map(Number), suffixed: match[2] !== "" } : null;
}

// What the latest release means for the program of version `current` (a suffix allowed: a
// build before the release of its numbers):
// { state: "available", version, url (the page of its tag) } | { state: "latest" } | { state: "failed" }
// @param release - the answer of latestReleaseUrl ({ tag_name, ... })
export function updateOfRelease(current, release) {
    const installed = installedVersion(current);
    const latest = parseVersion(release?.tag_name);
    if (!installed || !latest) return { state: "failed" };
    const order = compareVersions(latest, installed.numbers);
    if (order < 0 || (order === 0 && !installed.suffixed)) return { state: "latest" };
    // the page made of the tag (a version, checked above), not the html_url of the answer: the
    // browser opens only a page of ours
    const tag = release.tag_name.trim();
    return { state: "available", version: tag.replace(/^v/, ""), url: `${releasesUrl}/tag/${tag}` };
}
