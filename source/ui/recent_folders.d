//! The recent folders: the folders files were opened from, the latest first, a list of its own beside the recent
//! files (removing a file leaves its folder, and the reverse); the operations on it, how the settings keep it and
//! how the start screen gets it. A folder is its path, spelled as those of the recent files.
module ui.recent_folders;

import log_core.stream_address : isStreamAddress, sourceKey;
import std.algorithm : filter, map, min;
import std.array : array;
import std.json : JSONType, JSONValue;
import std.path : baseName, dirName, filenameCmp;
import ui.recent_files : recentFilesMax;

/// How many folders the list keeps: as many as the recent files shown beside it
enum recentFoldersMax = recentFilesMax;

/// Returns: the folder on the disk of the file at `path`: of a file in an archive, that of the archive; "" for a stream
string folderOf(string path)
{
    import utils.archive.archive_path : diskFileOf;

    return isStreamAddress(path) ? "" : diskFileOf(sourceKey(path)).dirName;
}

/// Returns: the list with `folder` on top, without duplicates (compared ignoring case where the OS does), no longer than
/// recentFoldersMax; as it was if `folder` is empty
string[] withRecentFolder(const string[] list, string folder)
{
    if (!folder.length)
        return list.dup;
    const result = folder ~ withoutRecentFolder(list, folder);
    return result[0 .. min($, recentFoldersMax)].dup;
}

/// Returns: the list without `folder`
string[] withoutRecentFolder(const string[] list, string folder)
{
    return list.dup.filter!(f => filenameCmp(f, folder) != 0).array;
}

/// The list the settings keep, cleaned: what isn't a path is skipped, no duplicates, no more than recentFoldersMax
string[] recentFoldersFromJson(in JSONValue json)
{
    string[] list;
    if (json.type != JSONType.array)
        return list;
    foreach_reverse (ref folder; json.array) // the oldest first, so the latest ends up on top
        if (folder.type == JSONType.string)
            list = withRecentFolder(list, folder.str);
    return list;
}

/// The list for the start screen, the latest first: [{"path", "name" (of a root its path: "D:\\", not "\\"),
/// "dir" (the folder it is in, with its separator, as of a recent file; "" of a root), "exists"}]
string recentFoldersJson(const string[] list)
{
    JSONValue[] items;
    foreach (folder; list)
    {
        const root = folder.dirName == folder;
        const name = root ? folder : folder.baseName;
        items ~= JSONValue([
            "path": JSONValue(folder),
            "name": JSONValue(name),
            "dir": JSONValue(folder[0 .. $ - name.length]),
            "exists": JSONValue(isFolder(folder)),
        ]);
    }
    return JSONValue(items).toString();
}

/// Whether a folder is at `path` now; false too if the disk can't tell. Waits for the disk: a network share that
/// doesn't answer holds it
bool isFolder(string path)
{
    import std.file : exists, isDir;

    try
        return path.exists && path.isDir;
    catch (Exception)
        return false;
}

version (unittest) import ui.recent_files : testPath;

@("folderOf: the folder of a file, however its path is spelled; a stream has none")
unittest
{
    assert(folderOf(testPath("/logs/a.log")) == testPath("/logs"));
    assert(folderOf(testPath("/logs/x/../a.log")) == testPath("/logs"));
    assert(folderOf("tcp://h:3490") == "");
}

@("folderOf: a file of an archive is in the folder of the archive")
unittest
{
    import std.conv : to;
    import std.file : remove, tempDir, write;
    import std.path : buildPath;
    import std.process : thisProcessID;
    import utils.archive.archive_path : archiveMemberPath;

    const archive = buildPath(tempDir(), "recent_folders_" ~ thisProcessID.to!string ~ ".zip");
    write(archive, "PK");
    scope (exit)
        remove(archive);
    assert(folderOf(archiveMemberPath(archive, "dir/a.log")) == folderOf(archive));
}

@("withRecentFolder: the folder goes on top, once, and the oldest leave past the limit")
unittest
{
    import std.algorithm : canFind;
    import std.conv : to;

    assert(withRecentFolder(null, "/a") == ["/a"]);
    assert(withRecentFolder(["/a", "/b", "/c"], "/b") == ["/b", "/a", "/c"]);
    assert(withRecentFolder(["/a"], "") == ["/a"], "a stream");

    string[] list;
    foreach (i; 0 .. recentFoldersMax + 2)
        list = withRecentFolder(list, "/" ~ i.to!string);
    assert(list.length == recentFoldersMax && list[0] == "/" ~ (recentFoldersMax + 1).to!string);
    assert(!list.canFind("/0") && !list.canFind("/1"));
}

@("withoutRecentFolder: only that folder leaves")
unittest
{
    assert(withoutRecentFolder(["/a", "/b", "/c"], "/b") == ["/a", "/c"]);
    assert(withoutRecentFolder(["/a"], "/other") == ["/a"]);
}

@("recentFoldersFromJson: the order is kept, what isn't a path is skipped")
unittest
{
    import std.json : parseJSON;

    assert(recentFoldersFromJson(parseJSON(`["/b", 5, "", "/a", "/b"]`)) == ["/b", "/a"]);
    assert(recentFoldersFromJson(parseJSON(`{"a": 1}`)) == []);
}

@("recentFoldersJson: a folder by its name and where it is; one not there, or a file in its place, is told")
unittest
{
    import std.conv : to;
    import std.file : mkdir, remove, rmdir, tempDir, write;
    import std.json : parseJSON;
    import std.path : buildPath;
    import std.process : thisProcessID;

    const folder = buildPath(tempDir(), "recent_folders_json_" ~ thisProcessID.to!string);
    const file = folder ~ ".log";
    mkdir(folder);
    scope (exit)
        rmdir(folder);
    write(file, "");
    scope (exit)
        remove(file);

    const items = parseJSON(recentFoldersJson([folder, file, buildPath(folder, "gone")])).array;
    assert(items[0]["path"].str == folder && items[0]["name"].str == baseName(folder));
    assert(items[0]["dir"].str == folder[0 .. $ - baseName(folder).length], "with its separator, as of a recent file");
    assert(items.map!(i => i["exists"].boolean).array == [true, false, false]);
    const root = parseJSON(recentFoldersJson([testPath("/")])).array[0];
    assert(root["dir"].str == "" && root["name"].str == testPath("/"), "a root is in no folder, its name tells the disk");
}
