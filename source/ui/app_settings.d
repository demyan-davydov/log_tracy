//! The settings of the application, kept in settings.json next to the
//! executable (in the user's folder for an installed copy): the window, the theme, the font size of the tables, the
//! layouts of the columns (column_layout.layoutKey), the pinned searches (ui.pinned_searches), the recent files (ui.recent_files) and
//! folders (ui.recent_folders);
//! read, merged with the state of the script, written.
module ui.app_settings;

import std.json;
import std.file;
import std.stdio;
import std.path;
import std.conv;
import std.array;
import std.algorithm;
import std.string : chompPrefix;

import log_core.log_format : ColumnInfo, FormatChoice, FormatInfo;
import log_core.column_layout : ColumnState;
import log_core.search_filter : ChipKind, SearchChip;
static import ui.pinned_searches;
import ui.pinned_searches : PinnedSearches, pinnedSearchesFromJson, pinnedSearchesToJson;
public import ui.recent_files; // the recent list is a part of the settings
import ui.recent_folders : recentFoldersFromJson;

// One overload set of the copies of the parts of the settings
alias copyOf = ui.recent_files.copyOf;
alias copyOf = ui.pinned_searches.copyOf;

struct WindowRect
{
    int left;
    int top;
    int width;
    int height;

    int right() const pure @nogc @property
    {
        return left + width;
    }

    int bottom() const pure @nogc @property
    {
        return top + height;
    }
}

struct FileState
{
    string path;
}

/// The layouts of the columns chosen by the user, by column_layout.layoutKey: one
/// for all the logs of a format, or for those with the same columns where each log tells them. A format without one shows its columns as
/// they are.
alias ColumnLayouts = ColumnState[][string];

/// A copy of layouts
ColumnLayouts copyOf(const ColumnLayouts layouts)
{
    ColumnLayouts copy;
    foreach (id, layout; layouts)
        copy[id] = layout.dup;
    return copy;
}

/// The layouts as settings.json has them:
/// {layoutKey: [{"id", "visible"}]}
JSONValue columnLayoutsToJson(const ColumnLayouts layouts)
{
    JSONValue j = parseJSON("{}");
    foreach (id, layout; layouts)
        j.object[id] = layoutToJson(layout);
    return j;
}

private JSONValue layoutToJson(const(ColumnState)[] layout)
{
    return JSONValue(layout.map!(c => JSONValue(["id": JSONValue(c.id), "visible": JSONValue(c.visible)])).array);
}

/// Reads layouts written by columnLayoutsToJson(); an entry that isn't a
/// layout, and a column that isn't one, are skipped
ColumnLayouts columnLayoutsFromJson(const JSONValue json)
{
    ColumnLayouts layouts;
    if (json.type != JSONType.object)
        return layouts;
    foreach (key, layout; json.object)
    {
        if (layout.type != JSONType.array)
            continue;
        ColumnState[] columns;
        foreach (ref column; layout.array)
        {
            if (column.type != JSONType.object)
                continue;
            const id = "id" in column;
            if (id is null || id.type != JSONType.string)
                continue;
            const visible = "visible" in column; // shown without the key
            columns ~= ColumnState(id.str, visible is null || visible.type != JSONType.false_);
        }
        layouts[key] = columns;
    }
    return layouts;
}

/// The format of the active document and the columns it has
struct CurrentFormat
{
    FormatInfo info;
    const(ColumnInfo)[] columns;
    string[string] samples; /// a value of the column under its header, by ColumnInfo.id (ui.column_samples)
}

/// The columns of the format `info` to arrange in the Settings: those of all its variants; where each log tells
/// its columns, those of the active document, only Payload if it is of another format
private const(ColumnInfo)[] columnsToArrange(const FormatInfo info, const CurrentFormat current)
{
    import formats.registry : formatColumns;

    return info.columnsByLog && info.id == current.info.id ? current.columns : formatColumns(info.id);
}

/// Returns `layouts` with those of the Settings dialog in place of theirs. `json`: {layoutKey: {"columns", "defaults"}},
/// both [{"id", "visible"}], the defaults as columnSettingsJson gave them: the log they are of may have other
/// columns by now. A layout that shows the columns as they are without one is dropped: a column the format
/// gets later is then shown at its place.
ColumnLayouts withColumnLayouts(const ColumnLayouts layouts, const(char)[] json)
{
    import log_core.column_layout : isDefaultLayout;

    ColumnLayouts result = copyOf(layouts);
    try
        foreach (key, edited; parseJSON(json).object)
        {
            const read = columnLayoutsFromJson(edited); // "columns" and "defaults" are written as layouts are
            const columns = "columns" in read, defaults = "defaults" in read;
            if (columns is null || defaults is null)
                continue;
            if (isDefaultLayout(*columns, *defaults))
                result.remove(key);
            else
                result[key] = (*columns).dup;
        }
    catch (JSONException) {} // what is read is taken
    return result;
}

/// What the Columns section of the Settings dialog shows: {"current": the
/// format to show first, "formats": [{"layoutKey", "name", "payload": the title of
/// the last column, "defaults": [{"id", "visible"}] in the order of the format, "columns":
/// [{"id", "title", "visible", "sample" (CurrentFormat.samples, if it has one)}] as `layouts` arrange them}]}. Only the formats
/// that have columns to arrange (more than Payload) are listed: one whose columns
/// each log tells, only while the active document (`current`) is of it.
string columnSettingsJson(const ColumnLayouts layouts, const CurrentFormat current)
{
    import formats.registry : formatInfos;
    import log_core.column_layout : defaultLayout, fullLayout, layoutKey;
    import log_core.log_format : ColumnKind;

    JSONValue[] formats;
    foreach (info; formatInfos())
    {
        const columns = columnsToArrange(info, current);
        const defaults = defaultLayout(columns);
        if (defaults.length == 0)
            continue;
        const key = layoutKey(info, columns);
        const layout = key in layouts;
        JSONValue[] shown;
        foreach (state; fullLayout(defaults, layout is null ? null : *layout))
        {
            const at = columns.countUntil!(c => c.id == state.id);
            if (at < 0)
                continue; // the format has it no more
            auto column = JSONValue([
                "id": JSONValue(state.id), "title": JSONValue(columns[at].title),
                "visible": JSONValue(state.visible)
            ]);
            if (info.columnsByLog)
                if (auto sample = state.id in current.samples)
                    column["sample"] = JSONValue(*sample);
            shown ~= column;
        }
        auto payload = columns.filter!(c => c.kind == ColumnKind.Payload);
        formats ~= JSONValue([
            "layoutKey": JSONValue(key), "name": JSONValue(info.name),
            "payload": JSONValue(payload.empty ? "" : payload.front.title),
            "defaults": layoutToJson(defaults), "columns": JSONValue(shown),
        ]);
    }
    return JSONValue(["current": JSONValue(layoutKey(current.info, current.columns)), "formats": JSONValue(formats)]).toString();
}

// The values of `AppSettings.dateOrder`
private immutable string[] dateOrderNames = ["system", "ymd", "dmy", "mdy"];

//! Whether the window serves MCP, as the settings say
enum McpEnabled : ubyte
{
    byBuild, /// as the build: on in a debug one, off in a release one (nothing written)
    yes,
    no,
}

//! How many threads the scans of AI agents run on (McpAgents)
enum McpAgentThreads : ubyte
{
    half, /// about half the cores
    max, /// all of them
    count, /// McpAgents.count
}

//! The pool of the scans of AI agents as the settings keep it; ui/mcp_window makes it the
//! pool of the MCP core (AgentPool): the settings know nothing of the core
struct McpAgents
{
    McpAgentThreads threads;
    size_t count; /// the threads when `threads` is count: 1 to the cores
    bool lowPriority = true; /// the lowest priority: the window's scans go first
    bool fullSpeed = true; /// the system doesn't slow the program down while a scan runs
}

//! The MCP server of the window: whether it runs, its port, its token (docs/stories/mcp.md,
//! «Порт, токен, поиск окна»)
struct McpSettings
{
    McpEnabled enabled;
    ushort port = 47_231;
    string token; /// what every request carries; "": none yet (ensureMcpToken makes it)
    McpAgents agents; /// the threads the agents' scans run on
}

//! @returns true if the window serves MCP: as the settings say, else as the build
bool mcpEnabled(in McpSettings settings, bool debugBuild) pure nothrow @nogc @safe
{
    final switch (settings.enabled)
    {
    case McpEnabled.byBuild:
        return debugBuild;
    case McpEnabled.yes:
        return true;
    case McpEnabled.no:
        return false;
    }
}

//! @brief Gives the settings a token of the MCP server if it is on and has none: kept
//! from then on, as the clients keep it in their configuration
//! @param newToken - a secret nobody can guess; null: secureRandomId
//! @returns true if a token was made: the settings are to be written at once (a crash
//!   before the exit would lose it)
bool ensureMcpToken(ref AppSettings settings, bool debugBuild, string delegate() newToken = null)
{
    import utils.secure_random : secureRandomId;

    if (!mcpEnabled(settings.mcp, debugBuild) || settings.mcp.token.length)
        return false;
    settings.mcp.token = newToken !is null ? newToken() : secureRandomId();
    return true;
}

//! @returns the MCP server as JSON, of the settings' file and, by the same names, of what the script reads
//!   (ui/mcp_json settingsJson): whether it is on only if the settings say
JSONValue mcpToJson(in McpSettings settings)
{
    auto j = mcpWithoutTokenToJson(settings);
    j.object["token"] = JSONValue(settings.token);
    return j;
}

//! @returns the MCP server as mcpToJson, but its token: a secret, for a reader that has no use of it (the MCP page)
JSONValue mcpWithoutTokenToJson(in McpSettings settings)
{
    JSONValue j = ["port": JSONValue(settings.port)];
    if (settings.enabled != McpEnabled.byBuild)
        j.object["enabled"] = JSONValue(settings.enabled == McpEnabled.yes);
    const agents = settings.agents;
    j.object["agentThreads"] = agents.threads == McpAgentThreads.count ? JSONValue(agents.count)
        : JSONValue(agents.threads == McpAgentThreads.max ? "max" : "half");
    j.object["agentPriority"] = JSONValue(agents.lowPriority ? "low" : "normal");
    j.object["agentFullSpeed"] = JSONValue(agents.fullSpeed);
    return j;
}

//! @returns the MCP server of `j` (as mcpToJson writes it): a value missing or bad is its default
McpSettings mcpFromJson(in JSONValue j)
{
    McpSettings settings;
    if (j.type != JSONType.object)
        return settings;
    if (const enabled = "enabled" in j)
        if (enabled.type == JSONType.true_ || enabled.type == JSONType.false_)
            settings.enabled = enabled.boolean ? McpEnabled.yes : McpEnabled.no;
    if (const port = "port" in j)
        if (port.type == JSONType.integer && port.integer >= 1 && port.integer <= ushort.max)
            settings.port = cast(ushort) port.integer;
    if (const token = "token" in j)
        if (token.type == JSONType.string)
            settings.token = token.str;
    settings.agents = agentPoolFromJson(j);
    return settings;
}

// The agent pool of the MCP section `j`: a value missing or bad is its default (a number
// above the cores too, but only once the cores are known: the core counts them)
private McpAgents agentPoolFromJson(in JSONValue j)
{
    McpAgents pool;
    if (const threads = "agentThreads" in j)
    {
        if (threads.type == JSONType.integer && threads.integer >= 1)
        {
            pool.threads = McpAgentThreads.count;
            pool.count = cast(size_t) threads.integer;
        }
        else if (threads.type == JSONType.string && threads.str == "max")
            pool.threads = McpAgentThreads.max;
    }
    if (const priority = "agentPriority" in j)
        if (priority.type == JSONType.string && priority.str == "normal")
            pool.lowPriority = false;
    if (const fullSpeed = "agentFullSpeed" in j)
        if (fullSpeed.type == JSONType.false_)
            pool.fullSpeed = false;
    return pool;
}

struct AppSettings
{
    WindowRect windowRect;
    FileState[] files;
    string activeFile;
    RecentFile[] recentFiles; /// files opened recently, the newest first
    string[] recentFolders; /// the folders files were opened from, the latest first (ui.recent_folders)
    string theme;
    int tableFontSize = 100; /// font size of the log tables, % of the normal one
    bool singleLineRows; /// every row of the log tables one line high, the payload cut
    bool monospacePayload; /// the payload of the log tables in the monospace font of the levels
    bool payloadSyntax = true; /// the numbers, strings, keys... of the payload of the log tables told apart by color
    string dateOrder = "system"; /// of the dates of the log tables: "system" or a name of `utils.date_order.DateOrder`
    ColumnLayouts columnLayouts; /// the columns of the log tables, by layoutKey
    PinnedSearches pinnedSearches; /// the queries pinned for the logs of a kind, by layoutKey
    string language; /// of the interface: a BCP 47 tag ("ru", "x-pseudo"); "": the language of the system
    string searchPanelHeight; /// of the search (bottom) panel of the documents, as on exit ("250dip"); "": the script's own
    /// the bottom panel is collapsed to its tabs; `searchPanelHeight` is then the height it expands to
    bool bottomPanelCollapsed;
    string attachmentListWidth; /// of the list of the files sent in a log (File Info), as on exit ("240dip"); "": the script's own
    McpSettings mcp; /// the MCP server of the window

    this(ref return scope const AppSettings rhs)
    {
        this.windowRect = rhs.windowRect;
        this.files = rhs.files.dup;
        this.activeFile = rhs.activeFile;
        this.recentFiles = copyOf(rhs.recentFiles);
        this.recentFolders = rhs.recentFolders.dup;
        this.theme = rhs.theme;
        this.tableFontSize = rhs.tableFontSize;
        this.singleLineRows = rhs.singleLineRows;
        this.monospacePayload = rhs.monospacePayload;
        this.payloadSyntax = rhs.payloadSyntax;
        this.dateOrder = rhs.dateOrder;
        this.columnLayouts = copyOf(rhs.columnLayouts);
        this.pinnedSearches = copyOf(rhs.pinnedSearches);
        this.language = rhs.language;
        this.searchPanelHeight = rhs.searchPanelHeight;
        this.bottomPanelCollapsed = rhs.bottomPanelCollapsed;
        this.attachmentListWidth = rhs.attachmentListWidth;
        this.mcp = rhs.mcp;
    }

    void opAssign(const AppSettings rhs)
    {
        this.windowRect = rhs.windowRect;
        this.files = rhs.files.dup;
        this.activeFile = rhs.activeFile;
        this.recentFiles = copyOf(rhs.recentFiles);
        this.recentFolders = rhs.recentFolders.dup;
        this.theme = rhs.theme;
        this.tableFontSize = rhs.tableFontSize;
        this.singleLineRows = rhs.singleLineRows;
        this.monospacePayload = rhs.monospacePayload;
        this.payloadSyntax = rhs.payloadSyntax;
        this.dateOrder = rhs.dateOrder;
        this.columnLayouts = copyOf(rhs.columnLayouts);
        this.pinnedSearches = copyOf(rhs.pinnedSearches);
        this.language = rhs.language;
        this.searchPanelHeight = rhs.searchPanelHeight;
        this.bottomPanelCollapsed = rhs.bottomPanelCollapsed;
        this.attachmentListWidth = rhs.attachmentListWidth;
        this.mcp = rhs.mcp;
    }

    bool opEquals(const ref AppSettings rhs) const
    {
        return windowRect == rhs.windowRect &&
            files == rhs.files &&
            activeFile == rhs.activeFile &&
            recentFiles == rhs.recentFiles &&
            recentFolders == rhs.recentFolders &&
            theme == rhs.theme &&
            tableFontSize == rhs.tableFontSize &&
            singleLineRows == rhs.singleLineRows &&
            monospacePayload == rhs.monospacePayload &&
            payloadSyntax == rhs.payloadSyntax &&
            dateOrder == rhs.dateOrder &&
            columnLayouts == rhs.columnLayouts &&
            pinnedSearches == rhs.pinnedSearches &&
            language == rhs.language &&
            searchPanelHeight == rhs.searchPanelHeight &&
            bottomPanelCollapsed == rhs.bottomPanelCollapsed &&
            attachmentListWidth == rhs.attachmentListWidth &&
            mcp == rhs.mcp;
    }

    size_t toHash() const @safe nothrow
    {
        size_t hash = windowRect.hashOf();
        hash = hashOf(files, hash);
        hash = hashOf(activeFile, hash);
        hash = hashOf(recentFiles, hash);
        hash = hashOf(recentFolders, hash);
        hash = hashOf(theme, hash);
        hash = hashOf(tableFontSize, hash);
        hash = hashOf(singleLineRows, hash);
        hash = hashOf(monospacePayload, hash);
        hash = hashOf(payloadSyntax, hash);
        hash = hashOf(dateOrder, hash);
        hash = hashOf(language, hash);
        hash = hashOf(searchPanelHeight, hash);
        hash = hashOf(bottomPanelCollapsed, hash);
        hash = hashOf(attachmentListWidth, hash);
        hash = hashOf(mcp, hash);
        foreach (id, layout; columnLayouts) // in no order: summed
            hash += hashOf(layout, hashOf(id));
        foreach (id, queries; pinnedSearches)
            hash += hashOf(queries, hashOf(id));
        return hash;
    }
}

/// Whether this is the build of a distribution (`dist`, dub's build type "dist" with
/// `version (Installed)`): a program installed into the system, where the folder of the
/// program isn't the user's to write.
version (Installed) enum bool installedBuild = true;
else enum bool installedBuild = false;

static string defaultSettingsPath()
{
    import std.file : thisExePath;
    import std.path : dirName;
    import std.process : environment;

    return buildPath(settingsDir(installedBuild, dirName(thisExePath()),
        (name) => environment.get(name, "")), "settings.json");
}

/// The folder of settings.json (and settings.lock). A build of our own (debug, release, the
/// unittests) keeps it next to the program: every build folder has settings of its own and its
/// copies run side by side. An installed one (`installed`) keeps it in the user's folder for
/// settings of the system, from the environment variables `env` gives: the folder of an
/// installed program is read-only, and a write into a macOS bundle breaks its signature.
/// Without those variables it falls back to the folder of the program.
static string settingsDir(bool installed, string exeDir, scope string delegate(string) env)
{
    import std.path : dirName;

    if (installed)
    {
        const home = env("HOME");
        version (OSX)
        {
            if (home.length)
                return buildPath(home, "Library", "Application Support", "Log Tracy");
        }
        else version (Windows)
        {
            const appData = env("APPDATA");
            if (appData.length) // not `if (appData)`: an empty string is not null
                return buildPath(appData, "Log Tracy");
        }
        else
        {
            const config = env("XDG_CONFIG_HOME");
            if (config.length && isAbsolute(config))
                return buildPath(config, "log_tracy");
            if (home.length)
                return buildPath(home, ".config", "log_tracy");
        }
    }
    // the program run from a resources folder keeps the settings one level up
    if (exeDir.endsWith("resources"))
        exeDir = dirName(exeDir);
    return exeDir;
}

@("settingsDir: a build of our own keeps the settings next to the program")
unittest
{
    string env(string name) => name == "HOME" ? testPath("/home/u") : "";
    assert(settingsDir(false, testPath("/b/osx-aarch64-debug"), &env) == testPath("/b/osx-aarch64-debug"));
    assert(settingsDir(false, buildPath(testPath("/b"), "resources"), &env) == testPath("/b"));
}

@("settingsDir: an installed build keeps the settings in the user's folder")
unittest
{
    string[string] vars = ["HOME": "/home/u", "APPDATA": `C:\Users\u\AppData\Roaming`];
    string env(string name) => vars.get(name, "");
    version (OSX)
        assert(settingsDir(true, testPath("/Applications/LogTracy.app/Contents/MacOS"), &env)
            == testPath("/home/u/Library/Application Support/Log Tracy"));
    else version (Windows)
        assert(settingsDir(true, `C:\Program Files\Log Tracy`, &env)
            == `C:\Users\u\AppData\Roaming\Log Tracy`);
    else
    {
        assert(settingsDir(true, testPath("/opt/log_tracy"), &env) == testPath("/home/u/.config/log_tracy"));
        vars["XDG_CONFIG_HOME"] = testPath("/home/u/conf");
        assert(settingsDir(true, testPath("/opt/log_tracy"), &env) == testPath("/home/u/conf/log_tracy"));
        vars["XDG_CONFIG_HOME"] = "conf"; // relative: ignored, as the XDG spec says
        assert(settingsDir(true, testPath("/opt/log_tracy"), &env) == testPath("/home/u/.config/log_tracy"));
    }
}

@("settingsDir: an installed build without the user's folder keeps them next to the program")
unittest
{
    string env(string name) => "";
    assert(settingsDir(true, testPath("/opt/log_tracy"), &env) == testPath("/opt/log_tracy"));
}

/// The lock file of the running copy (utils/single_instance), next to the settings it guards:
/// copies in other folders have settings of their own and run side by side.
static string instanceLockPath(string settingsPath = defaultSettingsPath())
{
    import std.path : dirName;

    return buildPath(dirName(settingsPath), "settings.lock");
}

@("instanceLockPath: next to the settings")
unittest
{
    assert(instanceLockPath(buildPath("a", "b", "settings.json")) == buildPath("a", "b", "settings.lock"));
}

static JSONValue toJSON(in AppSettings settings)
{
    JSONValue j;
    j.object = null; // Clear

    JSONValue r = [
        "left": settings.windowRect.left, "top": settings.windowRect.top,
        "width": settings.windowRect.width, "height": settings.windowRect.height
    ];
    j.object["windowRect"] = r;

    JSONValue[] fileArray;
    foreach (f; settings.files)
    {
        fileArray ~= JSONValue(["path": f.path]);
    }
    j.object["files"] = JSONValue(fileArray);
    j.object["activeFile"] = JSONValue(settings.activeFile);
    j.object["recentFiles"] = recentFilesToJson(settings.recentFiles);
    j.object["recentFolders"] = JSONValue(settings.recentFolders);
    j.object["theme"] = JSONValue(settings.theme);
    j.object["tableFontSize"] = JSONValue(settings.tableFontSize);
    j.object["singleLineRows"] = JSONValue(settings.singleLineRows);
    j.object["monospacePayload"] = JSONValue(settings.monospacePayload);
    j.object["payloadSyntax"] = JSONValue(settings.payloadSyntax);
    j.object["dateOrder"] = JSONValue(settings.dateOrder);
    j.object["language"] = JSONValue(settings.language);
    j.object["searchPanelHeight"] = JSONValue(settings.searchPanelHeight);
    j.object["bottomPanelCollapsed"] = JSONValue(settings.bottomPanelCollapsed);
    j.object["attachmentListWidth"] = JSONValue(settings.attachmentListWidth);
    if (settings.columnLayouts.length)
        j.object["columnLayouts"] = columnLayoutsToJson(settings.columnLayouts);
    if (settings.pinnedSearches.length)
        j.object["pinnedSearches"] = pinnedSearchesToJson(settings.pinnedSearches);
    j.object["mcp"] = mcpToJson(settings.mcp);

    return j;
}

/// The settings of the file `path`, the defaults for what it doesn't tell. A file that can't be read is set aside
/// (setAside); a value of another type costs only itself
static AppSettings loadSettings(string path = defaultSettingsPath())
{
    AppSettings settings;
    // Default values
    // None: the markup sizes the window and the script restores a saved frame
    settings.windowRect = WindowRect.init;
    settings.theme = "system"; // as the system looks (resources/theme-choice.js)

    writeln("Loading settings from: ", path);
    if (!exists(path))
        return settings;

    JSONValue j;
    try
    {
        // The mark of UTF-8 some editors put before the text is no part of it
        j = parseJSON(readText(path).chompPrefix("\uFEFF"));
        if (j.type != JSONType.object)
            throw new JSONException("not an object");
    }
    catch (Exception e)
    {
        writeln("Error loading settings: ", e.msg);
        setAside(path);
        return settings;
    }

    // Each apart: a bad one costs only itself
    ifTold(j, "files", (in JSONValue files) {
        foreach (val; files.array)
            settings.files ~= FileState(val["path"].str); // a "scrollPosition" of an older version is let go
    });
    if ("files" !in j) // the older format
        ifTold(j, "openFiles", (in JSONValue files) {
            foreach (val; files.array)
                settings.files ~= FileState(val.str);
        });
    ifTold(j, "activeFile", (in JSONValue file) { settings.activeFile = file.str; });

    if (auto recent = "recentFiles" in j)
        settings.recentFiles = recentFilesFromJson(*recent);
    else
    {
        // Written before the recent list existed: seed it with the files kept then
        foreach_reverse (f; settings.files)
            settings.recentFiles = withRecentFile(settings.recentFiles, f.path);
        settings.recentFiles = withRecentFile(settings.recentFiles, settings.activeFile);
    }

    ifTold(j, "recentFolders", (in JSONValue folders) { settings.recentFolders = recentFoldersFromJson(folders); });

    readPreferences(j, settings);
    ifTold(j, "columnLayouts", (in JSONValue layouts) { settings.columnLayouts = columnLayoutsFromJson(layouts); });
    ifTold(j, "pinnedSearches", (in JSONValue pinned) { settings.pinnedSearches = pinnedSearchesFromJson(pinned); });
    ifTold(j, "mcp", (in JSONValue mcp) { settings.mcp = mcpFromJson(mcp); });
    return settings;
}

/// Gives the value `key` of `j` to `read`, if there is one; one of another type than `read` takes is told and left out
private void ifTold(in JSONValue j, string key, scope void delegate(in JSONValue value) read)
{
    try
    {
        if (const value = key in j)
            read(*value);
    }
    catch (Exception e)
        writeln("Settings: \"", key, "\" is not read: ", e.msg);
}

/// A settings file that can't be read gets another name beside, "<path>.broken" ("-2" and on after it if there is one): the
/// settings are written anew from the defaults, and it holds the filters, the anchors and the layouts of the user
private void setAside(string path)
{
    string aside = path ~ ".broken";
    for (size_t n = 2; exists(aside); ++n)
        aside = path ~ ".broken-" ~ n.to!string;
    try
    {
        rename(path, aside);
        writeln("The settings file is kept as ", aside);
    }
    catch (Exception e)
        writeln("Error keeping the settings file: ", e.msg);
}

/// The settings with the state the script reports on closing put in: the
/// JSON of its getAppState() (window rect, theme, font size of the tables, the
/// sizes of the panels). Keys it doesn't have, or has of another type, keep their values;
/// a malformed JSON changes nothing.
AppSettings mergeAppStateFromScript(const AppSettings base, const(char)[] appStateJson)
{
    AppSettings settings = base;
    try
    {
        const j = parseJSON(appStateJson);
        readPreferences(j, settings);
    }
    catch (Exception e)
    {
        writeln("Error parsing the state of the script: ", e.msg);
    }
    return settings;
}

/// Reads what both the settings file and the state of the script hold: the
/// window rect, the theme, the font size of the tables, whether their rows are
/// single-line, whether their payload is monospace, the order of their dates, the language, the height of the search panel and whether it is collapsed,
/// the width of the list of the files sent in a log. Keys `j`
/// doesn't have, or has of another type, leave their values in `settings` (a key it no longer knows, as
/// the sidePanelWidth of the removed side panel, is ignored).
private void readPreferences(in JSONValue j, ref AppSettings settings)
{
    ifTold(j, "windowRect", (in JSONValue r) { // taken whole or not at all
        settings.windowRect = WindowRect(wholeOf(r["left"]), wholeOf(r["top"]), wholeOf(r["width"]), wholeOf(r["height"]));
    });
    ifTold(j, "theme", (in JSONValue theme) { settings.theme = theme.str; });
    ifTold(j, "tableFontSize", (in JSONValue size) { settings.tableFontSize = wholeOf(size); });
    ifTold(j, "singleLineRows", (in JSONValue on) { settings.singleLineRows = on.boolean; });
    ifTold(j, "monospacePayload", (in JSONValue on) { settings.monospacePayload = on.boolean; });
    ifTold(j, "payloadSyntax", (in JSONValue on) { settings.payloadSyntax = on.boolean; });
    ifTold(j, "dateOrder", (in JSONValue order) { // a value it does not know: the system's
        settings.dateOrder = order.type == JSONType.string && dateOrderNames.canFind(order.str) ? order.str : "system";
    });
    ifTold(j, "language", (in JSONValue language) {
        settings.language = language.type == JSONType.string ? language.str : "";
    });
    ifTold(j, "searchPanelHeight", (in JSONValue height) { settings.searchPanelHeight = height.str; });
    ifTold(j, "bottomPanelCollapsed", (in JSONValue on) { settings.bottomPanelCollapsed = on.boolean; });
    ifTold(j, "attachmentListWidth", (in JSONValue width) {
        settings.attachmentListWidth = width.type == JSONType.string ? width.str : "";
    });
}

/// A number as a whole one, a fraction (of a scaled screen, or typed by hand) rounded
/// @throws Exception if it is no number, or out of the range of int
private int wholeOf(in JSONValue number)
{
    import std.math.rounding : round;

    return number.type == JSONType.float_ ? number.floating.round.to!int : number.integer.to!int;
}

void saveSettings(in AppSettings settings, string path = defaultSettingsPath())
{
    import std.string : replace;
    import utils.whole_file : writeWholeOwnerOnly;

    const j = toJSON(settings);

    try
    {
        // Remove unnecessary escape slashes from JSON output
        string jsonStr = j.toPrettyString().replace("\\/", "/");
        mkdirRecurse(dirName(path)); // the user's folder of an installed copy, on its first save
        // Its owner's only: it holds the token of the MCP server
        writeWholeOwnerOnly(path, (scope write) { write(cast(const(ubyte)[]) jsonStr); });
        writeln("Settings saved to ", path);
    }
    catch (Exception e)
    {
        writeln("Error saving settings: ", e.msg);
    }
}

@("settings: the recent list survives a save and a load")
unittest
{
    const path = buildPath(tempDir(), "log_tracy_settings_recent_test.json");
    scope (exit) if (exists(path)) remove(path);

    AppSettings settings;
    settings.recentFiles = [RecentFile(testPath("/new.dlt"), FormatChoice("syslog", 3)), RecentFile(testPath("/old.dlt"))];
    saveSettings(settings, path);
    assert(loadSettings(path).recentFiles == settings.recentFiles, "with the formats");
}

@("settings: single-line rows survive a save and a load, off by default")
unittest
{
    const path = buildPath(tempDir(), "log_tracy_settings_single_line_test.json");
    scope (exit) if (exists(path)) remove(path);

    AppSettings settings;
    assert(!settings.singleLineRows);
    saveSettings(settings, path);
    assert(parseJSON(readText(path))["singleLineRows"].type == JSONType.false_, "written as a JSON bool");
    settings.singleLineRows = true;
    saveSettings(settings, path);
    assert(parseJSON(readText(path))["singleLineRows"].type == JSONType.true_, "written as a JSON bool");
    assert(loadSettings(path).singleLineRows);

    std.file.write(path, `{"theme": "dark"}`);
    assert(!loadSettings(path).singleLineRows, "settings without the key: off");
    std.file.write(path, `{"theme": "dark", "singleLineRows": 1}`);
    const bad = loadSettings(path);
    assert(!bad.singleLineRows && bad.theme == "dark", "a value not a bool is ignored");
}

@("mergeAppStateFromScript: the width of the list of the files sent in a log comes from the script, kept when not sent")
unittest
{
    AppSettings base;
    assert(mergeAppStateFromScript(base, `{"attachmentListWidth": "240dip"}`).attachmentListWidth == "240dip");
    base.attachmentListWidth = "240dip";
    assert(mergeAppStateFromScript(base, `{"theme": "dark"}`).attachmentListWidth == "240dip", "kept when not sent");
    AppSettings other = base;
    assert(other == base && other.toHash == base.toHash, "copied, compared and hashed with the rest");
    other.attachmentListWidth = "";
    assert(other != base);
}

@("saveSettings: the width of the list of the files sent in a log is written and read back")
unittest
{
    import std.file : remove, tempDir;
    import std.path : buildPath;

    const path = buildPath(tempDir(), "app_settings_attachment_list.json");
    scope (exit)
        remove(path);
    AppSettings settings;
    settings.attachmentListWidth = "260dip";
    saveSettings(settings, path);
    assert(loadSettings(path).attachmentListWidth == "260dip");
}

@("mergeAppStateFromScript: single-line rows come from the script")
unittest
{
    AppSettings base;
    assert(mergeAppStateFromScript(base, `{"singleLineRows": true}`).singleLineRows);
    base.singleLineRows = true;
    assert(mergeAppStateFromScript(base, `{"theme": "dark"}`).singleLineRows, "kept when not sent");
    assert(!mergeAppStateFromScript(base, `{"singleLineRows": false}`).singleLineRows);
}

@("settings: the monospace payload survives a save and a load, off by default")
unittest
{
    const path = buildPath(tempDir(), "log_tracy_settings_monospace_payload_test.json");
    scope (exit) if (exists(path)) remove(path);

    AppSettings settings;
    assert(!settings.monospacePayload);
    saveSettings(settings, path);
    assert(parseJSON(readText(path))["monospacePayload"].type == JSONType.false_, "written as a JSON bool");
    settings.monospacePayload = true;
    saveSettings(settings, path);
    assert(loadSettings(path).monospacePayload);

    std.file.write(path, `{"theme": "dark"}`);
    assert(!loadSettings(path).monospacePayload, "settings without the key: off");
    std.file.write(path, `{"theme": "dark", "monospacePayload": 1}`);
    assert(!loadSettings(path).monospacePayload, "a value not a bool is ignored");
}

@("settings: the order of the date survives a save and a load, the system's by default and for a value it does not know")
unittest
{
    const path = buildPath(tempDir(), "log_tracy_settings_date_order_test.json");
    scope (exit) if (exists(path)) remove(path);

    AppSettings settings;
    assert(settings.dateOrder == "system");
    settings.dateOrder = "dmy";
    saveSettings(settings, path);
    assert(loadSettings(path).dateOrder == "dmy");

    std.file.write(path, `{"theme": "dark"}`);
    assert(loadSettings(path).dateOrder == "system");
    foreach (wrong; [`{"dateOrder": "ydm"}`, `{"dateOrder": 1}`])
    {
        std.file.write(path, wrong);
        assert(loadSettings(path).dateOrder == "system", wrong);
    }
    assert(mergeAppStateFromScript(settings, `{"dateOrder": "mdy"}`).dateOrder == "mdy");
    assert(mergeAppStateFromScript(settings, `{"theme": "dark"}`).dateOrder == "dmy", "kept when not sent");
}

@("mergeAppStateFromScript: the monospace payload comes from the script, kept when not sent")
unittest
{
    AppSettings base;
    assert(mergeAppStateFromScript(base, `{"monospacePayload": true}`).monospacePayload);
    base.monospacePayload = true;
    assert(mergeAppStateFromScript(base, `{"theme": "dark"}`).monospacePayload);
    assert(!mergeAppStateFromScript(base, `{"monospacePayload": false}`).monospacePayload);
}

@("AppSettings: the monospace payload is copied, compared and hashed")
unittest
{
    AppSettings a;
    a.monospacePayload = true;
    const AppSettings b = a;
    assert(b.monospacePayload);
    AppSettings c;
    assert(c != a && c.toHash != a.toHash);
    c = b;
    assert(c == a);
}

@("settings: the syntax highlighting of the payload survives a save and a load, on by default")
unittest
{
    const path = buildPath(tempDir(), "log_tracy_settings_payload_syntax_test.json");
    scope (exit) if (exists(path)) remove(path);

    AppSettings settings;
    assert(settings.payloadSyntax);
    saveSettings(settings, path);
    assert(parseJSON(readText(path))["payloadSyntax"].type == JSONType.true_, "written as a JSON bool");
    settings.payloadSyntax = false;
    saveSettings(settings, path);
    assert(!loadSettings(path).payloadSyntax);

    std.file.write(path, `{"theme": "dark"}`);
    assert(loadSettings(path).payloadSyntax, "settings without the key: on");
    std.file.write(path, `{"theme": "dark", "payloadSyntax": 0}`);
    assert(loadSettings(path).payloadSyntax, "a value not a bool is ignored");
}

@("mergeAppStateFromScript: the syntax highlighting of the payload comes from the script, kept when not sent")
unittest
{
    AppSettings base;
    assert(!mergeAppStateFromScript(base, `{"payloadSyntax": false}`).payloadSyntax);
    base.payloadSyntax = false;
    assert(!mergeAppStateFromScript(base, `{"theme": "dark"}`).payloadSyntax);
    assert(mergeAppStateFromScript(base, `{"payloadSyntax": true}`).payloadSyntax);
}

@("AppSettings: the syntax highlighting of the payload is copied, compared and hashed")
unittest
{
    AppSettings a;
    a.payloadSyntax = false;
    const AppSettings b = a;
    assert(!b.payloadSyntax);
    AppSettings c;
    assert(c != a && c.toHash != a.toHash);
    c = b;
    assert(c == a);
}

@("AppSettings: single-line rows are copied and compared")
unittest
{
    AppSettings a;
    a.singleLineRows = true;
    const AppSettings b = a;
    assert(b.singleLineRows);
    AppSettings c;
    assert(c != a);
    c = b;
    assert(c == a);
}

@("loadSettings: settings written before the recent list existed seed it with their files")
unittest
{
    const path = buildPath(tempDir(), "log_tracy_settings_migration_test.json");
    scope (exit) if (exists(path)) remove(path);

    std.file.write(path, `{"activeFile": "/b.dlt",
        "files": [{"path": "/a.dlt"}, {"path": "/b.dlt"}]}`);
    // the paths of the JSON as the list spells them: with the current drive on Windows
    assert(loadSettings(path).recentFiles.pathsOf == [recentFilePath("/b.dlt"), recentFilePath("/a.dlt")]);
}

@("loadSettings: a broken recent list doesn't cost the other settings")
unittest
{
    const path = buildPath(tempDir(), "log_tracy_settings_bad_recent_test.json");
    scope (exit) if (exists(path)) remove(path);

    std.file.write(path, `{"recentFiles": null, "theme": "dark", "tableFontSize": 120}`);
    auto settings = loadSettings(path);
    assert(settings.theme == "dark");
    assert(settings.tableFontSize == 120);
    assert(settings.recentFiles == []);

    std.file.write(path, `{"recentFiles": ["/a.dlt", 5, "/b.dlt"], "theme": "dark"}`);
    settings = loadSettings(path);
    assert(settings.theme == "dark");
    assert(settings.recentFiles.pathsOf == [testPath("/a.dlt"), testPath("/b.dlt")]);

    std.file.write(path, `{"recentFiles": [{"path": 5}, {"format": "dlt"}, {"path": "/c.dlt", "format": 7}]}`);
    assert(loadSettings(path).recentFiles == [RecentFile(testPath("/c.dlt"))], "a bad entry or format is skipped");

    std.file.write(path, `{"recentFiles": [{"path": "/d.dlt", "format": "logcat", "variant": 9999999999}], "theme": "dark"}`);
    settings = loadSettings(path);
    assert(settings.theme == "dark", "a variant out of range doesn't cost the other settings");
    assert(settings.recentFiles == [RecentFile(testPath("/d.dlt"))]);
}

@("loadSettings: a loaded recent list is cleaned: no duplicates, no empty paths; all of it is kept till a file is opened")
unittest
{
    const path = buildPath(tempDir(), "log_tracy_settings_dirty_recent_test.json");
    scope (exit) if (exists(path)) remove(path);

    string[] paths = [testPath("/a.dlt"), "", testPath("/a.dlt")];
    foreach (i; 0 .. recentFilesMax + 2)
        paths ~= testPath("/") ~ i.to!string;
    std.file.write(path, JSONValue(["recentFiles": paths]).toString());

    auto list = loadSettings(path).recentFiles;
    assert(list.length == recentFilesMax + 3, "more than are shown: they were open when it was written");
    assert(list[0 .. 2].pathsOf == [testPath("/a.dlt"), testPath("/0")]);
}

@("settings: the recent folders survive a save and a load; settings written before them have none, whatever the files")
unittest
{
    const path = buildPath(tempDir(), "log_tracy_settings_recent_folders_test.json");
    scope (exit) if (exists(path)) remove(path);

    AppSettings settings;
    settings.recentFolders = [testPath("/logs"), testPath("/other")];
    saveSettings(settings, path);
    assert(loadSettings(path).recentFolders == settings.recentFolders);

    std.file.write(path, `{"recentFiles": ["/logs/a.dlt"]}`);
    assert(loadSettings(path).recentFolders == []);
}

@("settings: the time a file was used survives a save and a load; a broken one is unknown")
unittest
{
    const path = buildPath(tempDir(), "log_tracy_settings_last_used_test.json");
    scope (exit) if (exists(path)) remove(path);

    AppSettings settings;
    settings.recentFiles = [RecentFile(testPath("/a.dlt"), FormatChoice("dlt"), 1_762_250_000_123), RecentFile(testPath("/b.dlt"))];
    saveSettings(settings, path);
    assert(loadSettings(path).recentFiles == settings.recentFiles);

    std.file.write(path, `{"recentFiles": [{"path": "/a.dlt", "lastUsed": "x"}, {"path": "/b.dlt", "lastUsed": -5}]}`);
    assert(loadSettings(path).recentFiles == [RecentFile(testPath("/a.dlt")), RecentFile(testPath("/b.dlt"))]);
}

@("settings: the filter sets of a file survive a save and a load with their rules; broken entries are skipped, the old DLT-only filters aren't read")
unittest
{
    import log_core.log_level : LogLevel;
    import log_core.rule_filter : Check, Condition, FilterRule, RuleKind;
    import ui.quick_filters : LevelSet, QuickFilters;

    const path = buildPath(tempDir(), "log_tracy_settings_filters_test.json");
    scope (exit) if (exists(path)) remove(path);

    FilterRule errors;
    errors.name = "Errors";
    errors.conditions = [Condition("level", Check.Range, "", 1, 2), Condition("tag", Check.Equals, "AM")];
    FilterRule off;
    off.enabled = false;
    off.kind = RuleKind.Exclude;

    AppSettings settings;
    settings.recentFiles = [RecentFile(testPath("/a.log"), FormatChoice("logcat"), 100,
            KeptFilters([SavedFilter("one.dlf", testPath("/f/one.dlf"), true, [errors, off]),
                SavedFilter("New Filter", "", false, [])], QuickFilters(LevelSet(LogLevel.Fatal, LogLevel.Warn)))),
        RecentFile(testPath("/b.dlt")),
        RecentFile(testPath("/c.log"), FormatChoice("logcat"), 100,
            KeptFilters(null, QuickFilters(LevelSet(LogLevel.Error, LogLevel.Info))))];
    saveSettings(settings, path);
    assert(loadSettings(path).recentFiles == settings.recentFiles);

    std.file.write(path, `{"recentFiles": [{"path": "/a.dlt", "filterSets": [{"name": 5}, "x",
        {"name": "one", "rules": [{"name": "Errors"}, {"kind": "sometimes"}, 7]}]}]}`);
    FilterRule named;
    named.name = "Errors";
    assert(loadSettings(path).recentFiles[0].filters.sets == [SavedFilter("one", "", true, [named])],
        "a set without a name and rules that aren't rules are skipped");

    std.file.write(path, `{"recentFiles": [{"path": "/a.dlt", "filterSets": [{"name": "a"},
        {"name": "b", "enabled": true}, {"name": "c", "enabled": 0}, {"name": "d", "enabled": null}]}]}`);
    assert(loadSettings(path).recentFiles[0].filters.sets.map!(f => f.enabled).array == [true, true, false, false],
        "on without the key or when true only");

    std.file.write(path, `{"recentFiles": [{"path": "/a.dlt", "filters": [{"name": "old", "rules": [{"name": "x"}]}]}]}`);
    assert(loadSettings(path).recentFiles[0].filters.sets.length == 0);
}

@("settings: the search history survives a save and a load; a query that can't be read is skipped")
unittest
{
    const path = buildPath(tempDir(), "log_tracy_settings_searches_test.json");
    scope (exit) if (exists(path)) remove(path);

    AppSettings settings;
    settings.recentFiles = [RecentFile(testPath("/a.dlt"), FormatChoice.init, 0, KeptFilters.init,
        [[SearchChip("x|y", ChipKind.regex, true), SearchChip(" ")], [SearchChip("z")]])];
    saveSettings(settings, path);
    assert(loadSettings(path).recentFiles == settings.recentFiles);

    std.file.write(path, `{"recentFiles": [{"path": "/a.dlt", "searches": [5, [{"text": 1}],
        [{"text": "ok", "kind": "text", "matchCase": true}], [], "x"]}]}`);
    assert(loadSettings(path).recentFiles[0].searches == [[SearchChip("ok")]]);
}

@("settings: the layouts of the columns survive a save and a load; broken entries are skipped")
unittest
{
    const path = buildPath(tempDir(), "log_tracy_settings_columns_test.json");
    scope (exit) if (exists(path)) remove(path);

    AppSettings settings;
    settings.columnLayouts["dlt"] = [ColumnState("level"), ColumnState("time", false)];
    settings.columnLayouts["logcat"] = [ColumnState("tag", false)];
    saveSettings(settings, path);
    assert(loadSettings(path).columnLayouts == settings.columnLayouts);

    std.file.write(path, `{"columnLayouts": {"dlt": [{"id": "app"}, {"id": 5}, "x",
        {"id": "ctx", "visible": false}], "logcat": 7}, "theme": "dark"}`);
    settings = loadSettings(path);
    assert(settings.theme == "dark");
    assert(settings.columnLayouts == ["dlt": [ColumnState("app"), ColumnState("ctx", false)]],
        "a column without an id and a layout that isn't one are skipped; shown without the key");

    std.file.write(path, `{"columnLayouts": [1, 2], "theme": "dark"}`);
    settings = loadSettings(path);
    assert(settings.theme == "dark" && settings.columnLayouts is null);
}

@("settings: the pinned searches survive a copy, a save and a load; without them the settings differ")
unittest
{
    const path = buildPath(tempDir(), "log_tracy_settings_pinned_test.json");
    scope (exit) if (exists(path)) remove(path);

    AppSettings settings;
    settings.pinnedSearches["dlt"] = [[SearchChip("error")], [SearchChip("a|b", ChipKind.regex, false)]];
    const AppSettings copy = settings;
    AppSettings assigned;
    assert(assigned != settings);
    assigned = copy;
    assert(copy == settings && assigned == settings && assigned.toHash == settings.toHash);
    saveSettings(settings, path);
    assert(loadSettings(path).pinnedSearches == settings.pinnedSearches);
    assert(mergeAppStateFromScript(settings, `{"theme": "dark"}`).pinnedSearches == settings.pinnedSearches);

    assigned.pinnedSearches["dlt"][0][0].text = "warn";
    assert(settings.pinnedSearches["dlt"][0][0].text == "error", "a copy shares no query");
}

@("withColumnLayouts: the layouts of the dialog replace those of their formats; a default one is dropped")
unittest
{
    import formats.dlt.format : dltFormatInfo;
    import formats.registry : formatColumns;
    import log_core.column_layout : defaultLayout;

    ColumnLayouts layouts;
    layouts["dlt"] = [ColumnState("level")];
    layouts["logcat"] = [ColumnState("tag", false)];

    auto changed = withColumnLayouts(layouts, `{"dlt": {"columns": [{"id": "app", "visible": false}], "defaults": [{"id": "app", "visible": true}]}}`);
    assert(changed == ["dlt": [ColumnState("app", false)], "logcat": [ColumnState("tag", false)]]);
    assert(layouts["dlt"] == [ColumnState("level")], "a copy");

    auto defaults = layoutToJson(defaultLayout(formatColumns(dltFormatInfo.id)));
    changed = withColumnLayouts(layouts, JSONValue(["dlt": JSONValue(["columns": defaults, "defaults": defaults])]).toString);
    assert("dlt" !in changed, "the default layout is no layout");
    foreach (broken; ["not json", "[]", `{"dlt": 1}`, `{"dlt": {"columns": []}}`])
        assert(withColumnLayouts(layouts, broken) == layouts, broken);
}

@("columnSettingsJson: the formats with columns to arrange, as their layouts arrange them")
unittest
{
    import formats.logcat : logcatFormatInfo;
    import formats.plain_text : plainTextFormatInfo;

    ColumnLayouts layouts;
    layouts[logcatFormatInfo.id] = [ColumnState("tag", false), ColumnState("time"), ColumnState("gone")];
    auto j = parseJSON(columnSettingsJson(layouts, CurrentFormat(logcatFormatInfo)));
    assert(j["current"].str == logcatFormatInfo.id);

    const(JSONValue)* logcat;
    foreach (ref f; j["formats"].array)
    {
        assert(f["layoutKey"].str != plainTextFormatInfo.id, "nothing to arrange in plain text");
        if (f["layoutKey"].str == logcatFormatInfo.id)
            logcat = &f;
    }
    assert(logcat !is null);
    assert((*logcat)["name"].str == logcatFormatInfo.name);
    assert((*logcat)["payload"].str == "Message");
    assert((*logcat)["defaults"].array.map!(v => v["id"].str).array == ["time", "pid", "tid", "level", "tag"]);
    const columns = (*logcat)["columns"].array;
    assert(columns.map!(c => c["id"].str).array == ["tag", "time", "pid", "tid", "level"],
        "a column the format doesn't have any more isn't listed");
    assert(columns[0]["title"].str == "Tag" && !columns[0]["visible"].boolean);
    assert(columns[1]["visible"].boolean);
}

@("columnSettingsJson, withColumnLayouts: custom text by the columns of the active document, a layout for each kind of lines")
unittest
{
    import formats.custom_text.format : customTextFormatInfo;
    import formats.registry : createFormat;
    import log_core.log_format : FormatChoice;

    static CurrentFormat currentOf(string lineTemplate)
    {
        auto choice = FormatChoice(customTextFormatInfo.id);
        choice.lineTemplate = lineTemplate;
        return CurrentFormat(customTextFormatInfo, createFormat(choice, null).columns, ["c2": "main"]);
    }

    static JSONValue shownOf(const ColumnLayouts layouts, const CurrentFormat current)
    {
        const j = parseJSON(columnSettingsJson(layouts, current));
        foreach (ref f; j["formats"].array)
            if (f["name"].str == customTextFormatInfo.name)
            {
                assert(f["layoutKey"] == j["current"], "marked as that of the current file");
                return f;
            }
        return JSONValue(null);
    }

    const threads = currentOf("{time:ymd} [{word}] {level} {rest}"), modules = currentOf("{time:ymd} {word}: {level} {rest}");
    assert(shownOf(null, CurrentFormat(FormatInfo("dlt"))).isNull, "no log to tell its columns");
    assert(shownOf(null, currentOf("{rest}")).isNull, "nothing to arrange");
    const shown = shownOf(null, threads);
    assert(shown["columns"].array.map!(c => c["title"].str).equal(["Time", "C2", "Level"]) && shown["payload"].str == "Message");

    assert(shown["columns"][1]["sample"].str == "main" && "sample" !in shown["columns"][0]);

    // As the dialog gives them back: the columns shown, that of `hidden` hidden
    static string edited(JSONValue format, string hidden)
    {
        auto columns = format["columns"].array.map!(c => ColumnState(c["id"].str, c["id"].str != hidden)).array;
        string key = format["layoutKey"].str;
        return JSONValue([key: JSONValue(["columns": layoutToJson(columns), "defaults": format["defaults"]])]).toString;
    }

    const layouts = withColumnLayouts(null, edited(shown, "c2"));
    assert(!shownOf(layouts, threads)["columns"][1]["visible"].boolean);
    assert(shownOf(layouts, modules)["columns"][1]["visible"].boolean, "C2 of other lines is another column");
    assert(shownOf(layouts, currentOf("{time:mdy} [{text}] {level} {word} {rest}"))["layoutKey"] != shown["layoutKey"], "one more column");
    assert(withColumnLayouts(layouts, edited(shown, "")).length == 0, "the default layout is no layout");

    // Saved on a log with the time alone, the dialog lets the level of another log stay hidden
    const timeLevel = currentOf("{time:ymd} {level} {rest}"), timeOnly = currentOf("{time:ymd} {rest}");
    auto levelHidden = withColumnLayouts(layouts, edited(shownOf(null, timeLevel), "level"));
    assert(withColumnLayouts(levelHidden, edited(shownOf(levelHidden, timeOnly), "")) == levelHidden);
}

@("columnSettingsJson: DLT without a layout hides the counter, the session and the message IDs")
unittest
{
    import formats.dlt.format : dltFormatInfo;

    auto j = parseJSON(columnSettingsJson(null, CurrentFormat(dltFormatInfo)));
    foreach (ref f; j["formats"].array)
    {
        if (f["layoutKey"].str != dltFormatInfo.id)
            continue;
        string[] hidden;
        foreach (ref c; f["columns"].array)
            if (!c["visible"].boolean)
                hidden ~= c["id"].str;
        assert(hidden == ["counter", "session", "msgid"], hidden.to!string);
        return;
    }
    assert(false, "DLT is listed");
}

@("loadSettings: with no file, or no theme in it, the theme follows the system")
unittest
{
    import std.file : exists, remove, tempDir;
    import std.path : buildPath;

    const path = buildPath(tempDir(), "log_tracy_settings_theme_test.json");
    scope (exit) if (exists(path)) remove(path);

    assert(loadSettings(path).theme == "system", "a new installation");
    std.file.write(path, `{"tableFontSize": 120}`);
    assert(loadSettings(path).theme == "system");
    std.file.write(path, `{"theme": "light"}`);
    assert(loadSettings(path).theme == "light", "a theme saved stays");
}

@("mergeAppStateFromScript: the window, theme and font size come from the script")
unittest
{
    AppSettings base;
    base.windowRect = WindowRect(1, 2, 3, 4);
    base.theme = "light";
    base.tableFontSize = 100;

    const merged = mergeAppStateFromScript(base, `{"windowRect": {"left": 10, "top": 20,
        "width": 300, "height": 400}, "theme": "dark", "tableFontSize": 120}`);
    assert(merged.windowRect == WindowRect(10, 20, 300, 400));
    assert(merged.theme == "dark");
    assert(merged.tableFontSize == 120);
    assert(base.theme == "light", "the settings given are not changed");
}

@("mergeAppStateFromScript: keys the script doesn't send keep their values")
unittest
{
    AppSettings base;
    base.windowRect = WindowRect(1, 2, 3, 4);
    base.theme = "dark";
    base.tableFontSize = 90;

    const merged = mergeAppStateFromScript(base, `{"tableFontSize": 110}`);
    assert(merged.windowRect == WindowRect(1, 2, 3, 4));
    assert(merged.theme == "dark");
    assert(merged.tableFontSize == 110);
    assert(mergeAppStateFromScript(base, "not json") == base, "a malformed JSON changes nothing");
}

@("loadSettings: a file that can't be read is set aside, never written over")
unittest
{
    import std.algorithm.searching : canFind, startsWith;
    import std.process : thisProcessID;

    const folder = buildPath(tempDir(), "log_tracy_settings_broken_" ~ thisProcessID.to!string);
    mkdirRecurse(folder);
    scope (exit) rmdirRecurse(folder);
    const path = buildPath(folder, "settings.json");
    foreach (i, broken; [`{"theme": "dark", "recentFi`, `"a text"`, "\xff\xfe{\0}\0"])
    {
        std.file.write(path, broken);
        saveSettings(loadSettings(path), path);
        const aside = path ~ ".broken" ~ (i == 0 ? "" : "-" ~ (i + 1).to!string);
        assert(std.file.read(aside) == broken, "each kept beside, none in the place of another");
        const now = loadSettings(path), fresh = loadSettings(buildPath(folder, "none.json"));
        assert(now == fresh, "started from the defaults");
    }
    assert(!exists(path ~ ".broken-4"));
}

@("loadSettings: the mark an editor puts before the text is no mistake")
unittest
{
    const path = buildPath(tempDir(), "log_tracy_settings_bom_test.json");
    scope (exit) if (exists(path)) remove(path);
    std.file.write(path, "\uFEFF" ~ `{"theme": "dark"}`);
    assert(loadSettings(path).theme == "dark");
}

@("loadSettings: a value of another type costs only itself")
unittest
{
    const path = buildPath(tempDir(), "log_tracy_settings_types_test.json");
    scope (exit) if (exists(path)) remove(path);

    enum rest = `"columnLayouts": {"dlt": [{"id": "ecu", "visible": false}]}, "mcp": {"enabled": true, "token": "t"}, "bottomPanelCollapsed": true}`;
    foreach (bad; [`"theme": null`, `"tableFontSize": "big"`, `"tableFontSize": 1e300`, `"searchPanelHeight": 5`,
            `"windowRect": {"left": "x"}`, `"windowRect": 7`, `"files": 3`, `"activeFile": 3`])
    {
        std.file.write(path, "{" ~ bad ~ ", " ~ rest);
        const settings = loadSettings(path);
        assert(settings.columnLayouts.length == 1 && settings.mcp.token == "t" && settings.bottomPanelCollapsed, bad);
        assert(settings.theme == "system" && settings.windowRect == WindowRect.init
            && settings.tableFontSize == AppSettings.init.tableFontSize, bad);
        assert(!exists(path ~ ".broken"), "it could be read");
    }
    std.file.write(path, `{"tableFontSize": 110.4, "windowRect": {"left": 1.6, "top": 2, "width": 300, "height": 400}}`);
    assert(loadSettings(path).tableFontSize == 110);
    assert(loadSettings(path).windowRect == WindowRect(2, 2, 300, 400));
}

@("loadSettings: a bad theme or font size doesn't lose the files and the recent list")
unittest
{
    const path = buildPath(tempDir(), "log_tracy_settings_bad_font_test.json");
    scope (exit) if (exists(path)) remove(path);
    std.file.write(path, `{"activeFile": "/b.dlt", "files": [{"path": "/b.dlt", "scrollPosition": 3}],
        "recentFiles": [{"path": "/a.dlt"}], "tableFontSize": 110.5}`);

    const settings = loadSettings(path);
    assert(settings.activeFile == "/b.dlt", "as written: only the recent list makes a path absolute");
    assert(settings.files == [FileState("/b.dlt")], "a scroll position of an older version is let go");
    assert(settings.recentFiles.pathsOf == [testPath("/a.dlt")]);
}

@("mergeAppStateFromScript: the height of the search panel comes from the script")
unittest
{
    // A regression guard: it held before the side panel was removed too
    AppSettings base;
    base.searchPanelHeight = "250dip";

    assert(mergeAppStateFromScript(base, `{"searchPanelHeight": "180dip"}`).searchPanelHeight == "180dip");
    assert(mergeAppStateFromScript(base, `{"theme": "dark"}`).searchPanelHeight == "250dip", "kept when not sent");
}

@("mergeAppStateFromScript: whether the bottom panel is collapsed comes from the script")
unittest
{
    AppSettings base;
    assert(mergeAppStateFromScript(base, `{"bottomPanelCollapsed": true}`).bottomPanelCollapsed);
    base.bottomPanelCollapsed = true;
    assert(!mergeAppStateFromScript(base, `{"bottomPanelCollapsed": false}`).bottomPanelCollapsed);
    assert(mergeAppStateFromScript(base, `{"theme": "dark"}`).bottomPanelCollapsed, "kept when not sent");
    assert(mergeAppStateFromScript(base, `{"bottomPanelCollapsed": "yes"}`).bottomPanelCollapsed, "not a bool: kept");
}

@("the collapsed bottom panel survives a save and a load, as a copy and in equality")
unittest
{
    const path = buildPath(tempDir(), "log_tracy_settings_collapsed_test.json");
    scope (exit) if (exists(path)) remove(path);

    AppSettings settings;
    settings.bottomPanelCollapsed = true;
    saveSettings(settings, path);
    assert(loadSettings(path).bottomPanelCollapsed);

    AppSettings copy = settings;
    assert(copy.bottomPanelCollapsed, "copied");
    const AppSettings none;
    assert(copy != none, "compared");
}

@("the height of the search panel survives a save and a load")
unittest
{
    const path = buildPath(tempDir(), "log_tracy_settings_panels_test.json");
    scope (exit) if (exists(path)) remove(path);

    AppSettings settings;
    settings.searchPanelHeight = "180dip";
    saveSettings(settings, path);
    assert(loadSettings(path).searchPanelHeight == "180dip");
}

@("the width of the removed side panel in an old settings file is ignored")
unittest
{
    // A regression guard: it passed before the side panel was removed too
    const path = buildPath(tempDir(), "log_tracy_settings_side_panel_test.json");
    scope (exit) if (exists(path)) remove(path);

    std.file.write(path, `{"sidePanelWidth": "320dip", "searchPanelHeight": "180dip", "theme": "dark"}`);
    const loaded = loadSettings(path);
    assert(loaded.searchPanelHeight == "180dip" && loaded.theme == "dark");
}

@("mergeAppStateFromScript: a window rect without all its keys is not taken in part")
unittest
{
    AppSettings base;
    base.windowRect = WindowRect(1, 2, 3, 4);

    const merged = mergeAppStateFromScript(base, `{"windowRect": {"left": 10, "top": 20}}`);
    assert(merged.windowRect == WindowRect(1, 2, 3, 4));
}

@("language: the system one by default, saved and loaded")
unittest
{
    const path = buildPath(tempDir(), "log_tracy_settings_language_test.json");
    scope (exit) if (exists(path)) remove(path);

    assert(AppSettings.init.language == "", "the language of the system");
    AppSettings settings;
    settings.language = "ru";
    saveSettings(settings, path);
    assert(loadSettings(path).language == "ru");

    std.file.write(path, `{"language": 5, "theme": "dark"}`);
    settings = loadSettings(path);
    assert(settings.language == "" && settings.theme == "dark", "a bad language is the system one");
}

@("mergeAppStateFromScript: the language comes from the script")
unittest
{
    AppSettings base;
    base.language = "ru";
    assert(mergeAppStateFromScript(base, `{"language": "x-pseudo"}`).language == "x-pseudo");
    assert(mergeAppStateFromScript(base, `{"theme": "dark"}`).language == "ru");
    AppSettings other = base;
    other.language = "";
    assert(other != base, "the language is a setting of its own");
}

@("McpSettings: on in a debug build, off in a release one, unless the settings say")
unittest
{
    McpSettings settings;
    assert(settings.enabled == McpEnabled.byBuild && settings.port == 47_231 && settings.token == "");
    assert(mcpEnabled(settings, true) && !mcpEnabled(settings, false));
    settings.enabled = McpEnabled.no;
    assert(!mcpEnabled(settings, true), "off in a debug build too");
    settings.enabled = McpEnabled.yes;
    assert(mcpEnabled(settings, false), "on in a release build too");
}

@("settings: the MCP server survives a save and a load; as the build, nothing is written of it being on")
unittest
{
    const path = buildPath(tempDir(), "log_tracy_settings_mcp_test.json");
    scope (exit) if (exists(path)) remove(path);

    AppSettings settings;
    saveSettings(settings, path);
    const written = parseJSON(readText(path));
    assert("mcp" in written && "enabled" !in written["mcp"], written.toString);
    assert(loadSettings(path).mcp == McpSettings.init);

    settings.mcp = McpSettings(McpEnabled.no, 50_000, "0123456789abcdef0123456789abcdef");
    saveSettings(settings, path);
    assert(loadSettings(path).mcp == settings.mcp, "off");
    settings.mcp.enabled = McpEnabled.yes;
    saveSettings(settings, path);
    assert(loadSettings(path).mcp == settings.mcp, "on");
}

@("mcpWithoutTokenToJson: all that mcpToJson has but the token")
unittest
{
    const settings = McpSettings(McpEnabled.yes, 50_000, "secret", McpAgents(McpAgentThreads.count, 3, false, false));
    auto all = mcpToJson(settings);
    const without = mcpWithoutTokenToJson(settings);
    assert(all["token"].str == "secret" && "token" !in without, without.toString);
    all.object.remove("token");
    assert(without == all && "enabled" in without && without["agentThreads"].get!size_t == 3, without.toString);
}

@("settings: a bad value of the MCP server is its default, the rest is read")
unittest
{
    const path = buildPath(tempDir(), "log_tracy_settings_mcp_bad_test.json");
    scope (exit) if (exists(path)) remove(path);

    std.file.write(path, `{"mcp": {"enabled": "yes", "port": 70000, "token": 5}, "theme": "dark"}`);
    auto read = loadSettings(path);
    assert(read.mcp == McpSettings.init && read.theme == "dark");
    std.file.write(path, `{"mcp": {"enabled": true, "port": 0, "token": "t"}}`);
    read = loadSettings(path);
    assert(read.mcp == McpSettings(McpEnabled.yes, 47_231, "t"), "port 0: none");
}

@("settings: the agent pool of the MCP server survives a save and a load; a bad value is its default")
unittest
{
    const path = buildPath(tempDir(), "log_tracy_settings_mcp_agents_test.json");
    scope (exit) if (exists(path)) remove(path);

    AppSettings settings;
    saveSettings(settings, path);
    const written = parseJSON(readText(path))["mcp"];
    assert(written["agentThreads"].str == "half" && written["agentPriority"].str == "low"
        && written["agentFullSpeed"].boolean, "written: the user finds them there");
    assert(loadSettings(path).mcp.agents == McpAgents.init);

    foreach (pool; [McpAgents(McpAgentThreads.max, 0, false, false), McpAgents(McpAgentThreads.count, 3, true, true)])
    {
        settings.mcp.agents = pool;
        saveSettings(settings, path);
        assert(loadSettings(path).mcp.agents == pool, written.toString);
    }

    std.file.write(path, `{"mcp": {"agentThreads": "many", "agentPriority": "high", "agentFullSpeed": 1}}`);
    assert(loadSettings(path).mcp.agents == McpAgents.init);
    std.file.write(path, `{"mcp": {"agentThreads": -2}}`);
    assert(loadSettings(path).mcp.agents == McpAgents.init, "a negative number: half");
    std.file.write(path, `{"mcp": {"agentThreads": 6, "agentPriority": "normal"}}`);
    assert(loadSettings(path).mcp.agents == McpAgents(McpAgentThreads.count, 6, false, true));
}

@("ensureMcpToken: made once for a server that is on; the state of the script keeps it")
unittest
{
    AppSettings settings;
    int made;
    string newToken()
    {
        ++made;
        return "token" ~ cast(char)('0' + made);
    }

    assert(!ensureMcpToken(settings, false, &newToken) && settings.mcp.token == "", "off: none");
    assert(ensureMcpToken(settings, true, &newToken) && settings.mcp.token == "token1", "on in a debug build");
    assert(!ensureMcpToken(settings, true, &newToken) && settings.mcp.token == "token1" && made == 1, "kept");
    settings = mergeAppStateFromScript(settings, "{}");
    assert(settings.mcp.token == "token1", "the script's state doesn't touch it");
    settings = mergeAppStateFromScript(settings, `{"theme": "dark"}`);
    assert(settings.mcp.token == "token1" && settings.theme == "dark");

    AppSettings off;
    off.mcp.enabled = McpEnabled.no;
    assert(!ensureMcpToken(off, true, &newToken) && off.mcp.token == "");
    AppSettings onRelease;
    onRelease.mcp.enabled = McpEnabled.yes;
    assert(ensureMcpToken(onRelease, false) && onRelease.mcp.token.length == 32, "of the system's random bytes");
}

@("saveSettings: the file is its owner's only (it holds the token of the MCP server)")
unittest
{
    version (Posix)
    {
        import std.conv : octal;

        const path = buildPath(tempDir(), "log_tracy_settings_mode_test.json");
        scope (exit) if (exists(path)) remove(path);

        std.file.write(path, "{}");
        setAttributes(path, octal!644);
        saveSettings(AppSettings.init, path);
        assert((getAttributes(path) & octal!777) == octal!600);
    }
}
