//! The entry point: starts Sciter, makes the application (the session and its window) and
//! runs the event loop. With --mcp it relays MCP over stdio to the window running (runMcpRelay);
//! a debug build serves MCP without a window with --mcp --headless (stdio) and
//! --mcp-http[=port] (Streamable HTTP), without Sciter.
import std.stdio;

import ui.app_resources : appResource, appResourceUrl;
import domain.document : Document;
import domain.document_store : DocumentStore;
import domain.log_document : LogDocument;
import log_core.log_format : ChoiceOrigin, FormatChoice;
import ui.app_menu : hostMenuPlatform, windowMenu;
import ui.app_session : AppSession;
import ui.main_window;
import ui.debug_channel : startDebugChannel;
import ui.mcp_window : WindowMcpHost;
import ui.app_settings;
import ui.main_menu_loader : forgetAppMenuWindow, loadAppMenu;
import utils.single_instance : SingleInstance;

import sciter.types : SCITER_RT_OPTIONS;

import sciter.api;
import sciter.application;
import sciter.debug_output;

import std.stdio : writeln;
import std.functional : toDelegate;

// A 64-bit build only. A log is mapped into memory whole (utils/mapped_file), and logs of a
// gigabyte with their indexes don't fit the address space of a 32-bit process. The Sciter
// binding refuses a 32-bit build too (sciter-capi, sciter/capi/def).
static assert(size_t.sizeof == 8, "Log Tracy is built for 64-bit systems only "
    ~ "(logs are mapped into memory whole). Build for x86_64 or arm64.");

/// The application behind the window: its documents are LogDocuments of the files, and the
/// environment variables for development (docs/building.md, "Environment variables for
/// development") are all read here
/// @param documents - the open documents, of the window's tabs and of whoever else holds them
/// @param sciterDebugMode - set when SCITER_DEBUG_MODE asks for the debug mode of Sciter
private AppSession newSession(AppSettings settings, DocumentStore documents, out bool sciterDebugMode)
{
	import std.process : environment;

	auto session = new AppSession(settings, documents,
		(string path, FormatChoice choice, ChoiceOrigin origin) => cast(Document) new LogDocument(path, choice, origin));
	// UI_PLATFORM=windows|linux: the interface of that platform (the menu, the styles of ui-platform),
	// for a try on any platform; the OS stays what it is (Cmd or Ctrl, the native menu of macOS)
	session.showMenu(windowMenu(hostMenuPlatform(), environment.get("UI_PLATFORM", "")));
	// PSEUDO_LOCALE=1: the pseudo translation among the languages of Settings
	session.offerPseudoLocale(environment.get("PSEUDO_LOCALE", "") == "1");
	// OPEN_AT_START=<path>[<new line><path>...]: files opened at start, to look at the app
	// with a log (scripts/utils/screenshot.mjs)
	session.openAtStart(environment.get("OPEN_AT_START", ""));
	// SCITER_DEBUG_MODE=1: the debug mode of Sciter, for its inspector (set on the window)
	sciterDebugMode = environment.get("SCITER_DEBUG_MODE", "") == "1";
	return session;
}

/// Debug builds write a line out as soon as it ends, also when the output goes to a file or a
/// pipe (scripts/utils/screenshot.mjs keeps it in app.log, a redirected run; the log of the MCP
/// adapter): fully buffered there, the lines still in the buffer are lost when the process is
/// killed or crashes, and the log of a failure comes out empty. Windows has no line buffering
/// (_IOLBF is full buffering in its C library): unbuffered there. Release builds keep the
/// default. A stdout that can't be set up is left as it is: the app runs anyway.
private void lineBufferedOutput()
{
	debug
	{
		import core.stdc.stdio : _IOLBF, _IONBF;

		try
		{
			version (Windows)
				stdout.setvbuf(0, _IONBF);
			else
				stdout.setvbuf(0, _IOLBF);
		}
		catch (Exception e)
			writeln("Can't make the output line buffered: ", e.msg);
	}
}

/// The document of a log file: the window and the MCP adapter open files alike; `origin` says where `choice`
/// comes from (log_core/log_format.ChoiceOrigin): picked by its id, remembered, or given (an unset one: detected)
private Document openDocument(string path, FormatChoice choice, ChoiceOrigin origin)
{
	return new LogDocument(path, choice, origin);
}

/// stdout made the protocol's alone for MCP over stdio: descriptor 1 is pointed at stderr, so
/// what else writes there goes to the log; a client gone makes a write fail, not the process
/// end; stdin read as bytes
/// @returns the copy of stdout the protocol writes to
private File protocolOutput()
{
	import core.stdc.stdio : fileno;
	import utils.stdio_divert : binaryMode, divert;

	version (Posix)
	{
		import core.sys.posix.signal : SIG_IGN, SIGPIPE, signal;

		signal(SIGPIPE, SIG_IGN);
	}
	auto protocol = divert(fileno(stdout.getFP), fileno(stderr.getFP));
	lineBufferedOutput(); // stdout writes to stderr now: in order with the lines of the log
	binaryMode(fileno(stdin.getFP));
	return protocol;
}

/// The endpoint file of the window's MCP server, next to its settings: the window writes it,
/// `--mcp` finds the window by it
private string endpointPath()
{
	import mcp.endpoint_file : endpointFileName;
	import std.path : buildPath, dirName;

	return buildPath(dirName(defaultSettingsPath()), endpointFileName);
}

/// `--mcp`: the MCP client's messages over stdin and stdout relayed to the window of the
/// same settings folder (mcp/relay, docs/mcp-debug.md); none running, it says so and ends.
/// Release builds too. The log goes to stderr, which the client reads
/// @returns the exit code of the process
private int runMcpRelay()
{
	import mcp.endpoint_file : Endpoint, findEndpoint;
	import mcp.http_path : mcpPath;
	import mcp.relay : relay;
	import std.path : dirName;

	const path = endpointPath();
	Endpoint endpoint;
	if (!findEndpoint(path, endpoint))
	{
		stderr.writeln("Log Tracy is not running (no window of ", dirName(path),
			" serves MCP): start it, or run --mcp --headless");
		return 1;
	}
	if (endpoint.off)
	{
		stderr.writeln("the MCP server is turned off in Log Tracy's Settings (process ", endpoint.pid,
			"): turn it on there, in the MCP section");
		return 1;
	}
	auto protocol = protocolOutput();
	stderr.writeln("MCP over stdio, relayed to Log Tracy at http://127.0.0.1:", endpoint.port, mcpPath, " (process ",
		endpoint.pid, ")");
	return relay(stdin, protocol, endpoint, (string line) { stderr.writeln("mcp ", line); },
		(out Endpoint found) => findEndpoint(path, found));
}

/// `--mcp --headless`, debug builds (docs/mcp-debug.md): one MCP session over stdin and
/// stdout, the documents of its own, no window, no Sciter, no settings. A release build says
/// it has none
/// @returns the exit code of the process
/// `askGoal`: run_script asks every call its goal (--goal; ScriptSettings.askGoal), for the stand only
private int runMcpHeadless(bool askGoal)
{
	debug
	{
		import ui.app_version : appVersion;
		import ui.full_speed : AgentsFullSpeed;
		import mcp.headless : serveHeadless;

		auto protocol = protocolOutput();
		// The client runs the program in the background: the system would slow its scans down
		auto speed = new AgentsFullSpeed(true);
		stderr.writeln("Log Tracy ", appVersion, ": MCP over stdio, without a window");
		// The log goes to stderr, which the client reads (a client that doesn't would stop the
		// writes once the pipe is full: docs/mcp-debug.md)
		serveHeadless(stdin, protocol, toDelegate(&openDocument), appVersion, (string line) { stderr.writeln("mcp ", line); },
			askGoal, &speed.busyChanged);
		stderr.writeln("MCP session ended");
		return 0;
	}
	else
	{
		stderr.writeln("--mcp --headless: the MCP server without a window is in debug builds only");
		return 2;
	}
}

/// Set by a signal that asks the process to end (runMcpHttp)
private shared bool stopAsked;

/// The MCP adapter of debug builds over Streamable HTTP (docs/mcp-debug.md): the sessions of
/// the clients that connect to http://127.0.0.1:<port>/mcp, the documents of its own, no
/// window, no Sciter, no settings; until the process is told to end (Ctrl+C). A release build
/// says it has none
/// @param port - "": any free port, told in the log
/// @returns the exit code of the process
private int runMcpHttp(string port)
{
	debug
	{
		import ui.app_version : appVersion;
		import core.atomic : atomicLoad;
		import mcp.headless : serveHttp;
		import mcp.http_path : mcpPath;
		import std.conv : ConvException, to;
		import mcp.server : McpPortUnavailable;
		import utils.secure_random : secureRandomId;

		ushort number;
		try
			number = port.length ? port.to!ushort : 0;
		catch (ConvException)
		{
			stderr.writeln("--mcp-http: the port is a number from 1 to 65535, not ", port);
			return 2;
		}
		version (Posix)
		{
			import core.sys.posix.signal : SIG_IGN, SIGINT, SIGPIPE, SIGTERM, signal;

			signal(SIGPIPE, SIG_IGN); // a client gone: a write fails and ends its request
			static extern (C) void askStop(int) nothrow @nogc
			{
				import core.atomic : atomicStore;

				atomicStore(stopAsked, true);
			}

			signal(SIGINT, &askStop);
			signal(SIGTERM, &askStop);
		}
		lineBufferedOutput();
		// A new token each run: without a window there are no settings to keep it in
		const token = secureRandomId();
		import ui.full_speed : AgentsFullSpeed;

		// Without a window the program may be in the background: the system would slow its scans down
		auto speed = new AgentsFullSpeed(true);
		try
			serveHttp(number, token, toDelegate(&openDocument), appVersion, () => atomicLoad(stopAsked), (ushort listened) {
				stderr.writeln("Log Tracy ", appVersion, ": MCP over HTTP at http://127.0.0.1:", listened, mcpPath,
					", header Authorization: Bearer ", token);
			}, (string line) { stderr.writeln("mcp ", line); }, &speed.busyChanged);
		catch (McpPortUnavailable e)
		{
			stderr.writeln("--mcp-http: ", e.msg);
			return 1;
		}
		stderr.writeln("MCP server ended");
		return 0;
	}
	else
	{
		stderr.writeln("--mcp-http: the MCP adapter is in debug builds only");
		return 2;
	}
}

/// True in a debug build: the MCP server of the window is on there unless the settings say
private enum bool debugBuild = () { debug return true; else return false; }();

/// The MCP server of the window over its documents (ui/mcp_window), for the window's whole
/// life: the works of its sessions posted to the window's thread, the endpoint file next to
/// the settings for `--mcp`. Not serving yet: apply() starts it as the settings say
private WindowMcpHost newWindowMcp(MainWindow win, DocumentStore documents)
{
	import ui.app_version : appVersion;
	import sciter.window : postToWindowThread;
	import std.file : thisExePath;

	auto hwnd = win.hwnd;
	return new WindowMcpHost(documents, (void delegate() nothrow task) => postToWindowThread(hwnd, task),
		toDelegate(&openDocument), appVersion, endpointPath(),
		thisExePath(), debugBuild, (string line) nothrow {
			try
				writeln("mcp ", line);
			catch (Exception)
			{
			}
		});
}

int main(string[] args)
{
	import std.algorithm.searching : canFind, startsWith;

	foreach (arg; args.length > 1 ? args[1 .. $] : null)
	{
		if (arg == "--mcp")
			return args.canFind("--headless") ? runMcpHeadless(args.canFind("--goal")) : runMcpRelay();
		if (arg == "--mcp-http")
			return runMcpHttp(null);
		if (arg.startsWith("--mcp-http="))
			return runMcpHttp(arg["--mcp-http=".length .. $]);
	}

	lineBufferedOutput();
	loadSciter();
	enableSciterDebugOutput();

	writeln("Log Tracy starting...");

	// A release build runs one copy per settings.json: two would overwrite each other's
	// settings. A second copy brings the first one forward and exits. Debug builds run side by
	// side, for debugging.
	debug {} else
	{
		SingleInstance instance;
		try
		{
			import std.file : mkdirRecurse;
			import std.path : dirName;

			const lockPath = instanceLockPath();
			mkdirRecurse(dirName(lockPath)); // the user's folder of an installed copy, on its first start
			instance = new SingleInstance(lockPath);
		}
		catch (Exception e)
			writeln("Can't check for a running copy: ", e.msg); // started anyway
		scope (exit) if (instance) instance.release(); // also keeps it alive till the end

		if (instance && !instance.isFirst)
		{
			writeln("Log Tracy is running already (process ", instance.firstPid, ")");
			instance.activateFirst();
			return 0;
		}
	}

	sciterApplication().start();

	// The script gets none of the runtime features of Sciter: it reads no files (the backend
	// does, through xcall), opens no sockets, evaluates no strings and loads no native modules,
	// and the window shows the text of logs from anywhere. What it uses works without them
	// (checked on macOS, 6.0.5.5): its modules, @env (the language of the system), the
	// clipboard, the screens of Window (the saved frame), the dialogs of Settings and of a
	// rule (Window.this.modal), the file dialog opening (selectFile), SciterEval of the debug
	// channel, fetch of an https URL (the check for updates, 6.0.5.8). Not checked: the path selectFile gives once a file is chosen, Windows, Linux.
	// A new need gets its flag here, with why.
	setLibraryOption(SCITER_RT_OPTIONS.SCITER_SET_SCRIPT_RUNTIME_FEATURES, 0);

	setLibraryMediaType("desktop,gsciter"w);

	int result = 0;

	try
	{
		auto settings = loadSettings();
		// Written at once: a crash before the exit would lose the token the clients keep
		if (ensureMcpToken(settings, debugBuild))
			saveSettings(settings);
		bool sciterDebugMode;
		// Made here, not by the session: the window is one holder of its documents among others
		auto documents = new DocumentStore();
		auto session = newSession(settings, documents, sciterDebugMode);
		scope auto win = new MainWindow(session, sciterDebugMode); // scope ensures that d'tor is called on exit

		// SCITER_DEBUG_PORT=<port>: the debug channel to the window, builds with version DebugChannel only (build --debug-channel)
		auto debugChannel = startDebugChannel(win.hwnd);
		scope (exit) debugChannel.stop(); // before the window is destroyed

        loadAppMenu(win);

		// The files of the interface are built in, served by the window at this://app/
		win.loadHtml(appResource("main.htm"), appResourceUrl ~ "main.htm");

		win.expand();
		win.activate(true); // Explicit activation for new Sciter version

		win.updateWindow();

		// The MCP server of the window: run as the settings say, restarted by Settings, stopped
		// before the documents close, whichever way the app exits (Quit on macOS doesn't come
		// back from the event loop)
		auto mcp = newWindowMcp(win, documents);
		session.setMcpControl(mcp, debugBuild);
		session.setBeforeExit(&mcp.stop);
		mcp.apply(settings.mcp);

		writeln("Event loop starting...");
		while (sciterApplication().runIteration())
			win.onIdle();
		result = 0;
		writeln("Event loop stopped");
		session.runBeforeExit();

		// Cancel and join indexing threads: they are not daemon threads, so the
		// runtime would otherwise wait for them to finish after main() returns.
		win.closeAllDocuments();
		documents.closeAll(); // those the window let go but another still held
		forgetAppMenuWindow(); // `win` is destroyed at the end of this block
		writeln("Documents closed");

	}
	catch (Exception e)
	{
		writeln("Error: ", e.msg);
		result = 1;
	}

	sciterApplication().shutdown();

	return result;
}
