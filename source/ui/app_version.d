//! The version of the application, as the file VERSION of the repository has it at the build.
module ui.app_version;

import std.string : strip;

/// The version: "1.2.3"
enum string appVersion = import("VERSION").strip;

@("appVersion: the line of the file VERSION, without its line break")
unittest
{
    import std.file : readText;

    assert(appVersion.length != 0 && appVersion == readText("VERSION").strip, appVersion);
}
