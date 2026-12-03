//! The files of an archive to choose from (archive-dialog.htm) as a tree that doesn't fold: on each
//! level its files, then its folders, each followed by what is in it, by name. What is checked is
//! opened in the order of the tree. Sciter-free; tests: tests/js/archive-tree.test.mjs.

// The rows of the tree of the files of the archive at `archive`: `files` are their paths as if the
// archive were a folder (the archive, a separator, the path in it). Each row is
// { kind: "folder", name, depth } or { kind: "file", name, depth, path }, depth 0 at the top
export function archiveRows(archive, files) {
    const root = { folders: new Map(), files: [] };
    for (const path of files) {
        const parts = path.slice(archive.length + 1).split(/[\\/]/).filter(p => p.length);
        if (!parts.length) continue;
        let folder = root;
        for (const part of parts.slice(0, -1)) {
            if (!folder.folders.has(part)) folder.folders.set(part, { folders: new Map(), files: [] });
            folder = folder.folders.get(part);
        }
        folder.files.push({ name: parts[parts.length - 1], path });
    }
    const rows = [];
    const byName = (a, b) => a.localeCompare(b, undefined, { numeric: true });
    (function add(folder, depth) {
        for (const file of [...folder.files].sort((a, b) => byName(a.name, b.name)))
            rows.push({ kind: "file", name: file.name, depth, path: file.path });
        for (const name of [...folder.folders.keys()].sort(byName)) {
            rows.push({ kind: "folder", name, depth });
            add(folder.folders.get(name), depth + 1);
        }
    })(root, 0);
    return rows;
}

// The paths of the files of `rows` that are `checked` (a Set of paths), in the order of the rows: the
// last one is opened last, its tab the one shown
export function chosenFiles(rows, checked) {
    return rows.filter(row => row.kind === "file" && checked.has(row.path)).map(row => row.path);
}
