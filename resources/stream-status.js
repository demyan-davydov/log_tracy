// The mark on the tab of a stream (tabs.js): what its title says of each state the backend tells
// (onStreamStatusChanged, workspaceInfo: { indicator, listens }, source/ui/stream_indicator.d).
// Sciter-free; tests: tests/js/stream-status.test.mjs.
import { tr } from "./i18n/i18n.js";

// The title of the mark `stream` ({ indicator, listens }) in the language of the interface; ""
// for a mark it doesn't know
export function streamTitle(stream) {
    switch (stream.indicator) {
        case "receiving": return tr("Receiving");
        case "quiet": return stream.listens ? tr("Port open, nothing coming") : tr("Connected, nothing coming");
        case "retrying": return stream.listens ? tr("Opening the port...") : tr("Connecting...");
        case "ended": return tr("The stream has ended, what came is kept");
        case "failed": return tr("The stream can't be kept");
        default: return "";
    }
}
