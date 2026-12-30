//! Shows a file or a folder in the file manager of the system (Finder, Explorer, the file
//! manager of a Linux desktop): the command for each system and its start.
module utils.file_manager;

/// The systems, by the file manager they show a file in
enum DesktopOs
{
    macOS,
    windows,
    linux,
}

/// The system this build runs on
DesktopOs hostOs() pure nothrow @nogc @safe
{
    version (OSX)
        return DesktopOs.macOS;
    else version (Windows)
        return DesktopOs.windows;
    else
        return DesktopOs.linux;
}


/// The command that shows `path`, a file or a folder (`isFolder`), in the file manager of `os`: selected in
/// the folder it is in (Finder, Explorer); a Linux desktop has no common way to select, so the folder of a
/// file is opened, a folder itself
string[] showInFolderCommand(DesktopOs os, string path, bool isFolder = false) pure @safe
{
    import std.path : dirName;

    final switch (os)
    {
    case DesktopOs.macOS:
        return ["open", "-R", path];
    case DesktopOs.windows:
        return ["explorer.exe", "/select,", path];
    case DesktopOs.linux:
        return ["xdg-open", isFolder ? path : path.dirName];
    }
}

/// Shows `path` in the file manager of this system, without waiting for it.
/// Throws if the command can't be started.
void showInFolder(string path)
{
    import std.file : exists, isDir;
    import std.process : Config, spawnProcess;

    spawnProcess(showInFolderCommand(hostOs(), path, path.exists && path.isDir), null, Config.detached | Config.suppressConsole);
}

@("showInFolderCommand: Finder selects the file in its folder")
unittest
{
    assert(showInFolderCommand(DesktopOs.macOS, "/logs/a b.dlt") == ["open", "-R", "/logs/a b.dlt"]);
}

@("showInFolderCommand: Explorer selects it too, the path quoted as one argument after /select, (no shell to expand %NAME%)")
unittest
{
    assert(showInFolderCommand(DesktopOs.windows, `C:\logs\a %b%.dlt`)
        == ["explorer.exe", "/select,", `C:\logs\a %b%.dlt`]);
}

@("showInFolderCommand: Linux opens the folder of the file")
unittest
{
    assert(showInFolderCommand(DesktopOs.linux, "/logs/a b.dlt") == ["xdg-open", "/logs"]);
    assert(showInFolderCommand(DesktopOs.linux, "/a.dlt") == ["xdg-open", "/"]);
}

@("showInFolderCommand: a folder itself is opened on Linux, selected in its parent elsewhere")
unittest
{
    assert(showInFolderCommand(DesktopOs.linux, "/logs/a", true) == ["xdg-open", "/logs/a"]);
    assert(showInFolderCommand(DesktopOs.macOS, "/logs/a", true) == ["open", "-R", "/logs/a"]);
}
