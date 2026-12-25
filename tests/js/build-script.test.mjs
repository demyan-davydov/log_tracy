// The pure part of scripts/build.mjs: the command line, the dub calls, the files of a bundle.
// Run: node --test tests/js
import { test } from "node:test";
import assert from "node:assert/strict";
import { existsSync, globSync, mkdtempSync, readdirSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { parseCommand, dubArgs, testRunners, filterReaches, distArches, distArchName, lipoArgs, dubEnv, infoPlist, desktopEntry, sciterLibrary, sciterLibraries, sciterArchive, unpackLibrary,
    packLibrary, packLibs, isLfsPointer, lfsPullArgs, jsTestArgs,
    compilerArgs, linkerArgs, genLogArgs, moduleTestArgs, apartArgs, commands, buildUsage, runUsage, testUsage, dmgName, debName, debControl, zipName, zipCommand,
    makeDebRoot, signScript, dmgCommand, noticesFile } from "../../scripts/build.mjs";

test("build in debug for the machine by default", () => {
    assert.deepEqual(parseCommand([]), { command: "build", release: false, arch: null });
});

test("a command, release and an architecture", () => {
    assert.deepEqual(parseCommand(["build", "--release", "--arch", "x64"]),
        { command: "build", release: true, arch: "x64" });
    assert.deepEqual(parseCommand(["--arch=arm64"]), { command: "build", release: false, arch: "arm64" });
    assert.deepEqual(parseCommand(["test"]), { command: "test", release: false, arch: null });
    assert.deepEqual(parseCommand(["dist"]), { command: "dist", release: true, arch: null });
    assert.deepEqual(parseCommand(["pack-libs"]), { command: "pack-libs", release: false, arch: null });
});

test("what isn't understood is refused, naming it", () => {
    assert.throws(() => parseCommand(["pack"]), /pack/);
    assert.throws(() => parseCommand(["--fast"]), /--fast/);
    assert.throws(() => parseCommand(["--arch", "x86"]), /x86/);
    assert.throws(() => parseCommand(["--arch"]), /--arch/);
    assert.throws(() => parseCommand(["build", "test"]), /test/);
    assert.throws(() => parseCommand(["run"]), /run/);
    assert.throws(() => parseCommand(["check-windows"]), /check-windows/); // gone: CI builds on Windows
});

test("an option the command would ignore is refused", () => {
    assert.throws(() => parseCommand(["test", "--release"]), /--release/);
    assert.throws(() => parseCommand(["pack-libs", "--release"]), /--release/);
    assert.throws(() => parseCommand(["pack-libs", "--arch", "x64"]), /--arch/);
});

test("the dub calls: ldc2 always, the build type, the architecture as dub names it", () => {
    assert.deepEqual(dubArgs("build", { release: false, arch: null }),
        ["build", "--compiler=ldc2", "--build=debug"]);
    assert.deepEqual(dubArgs("build", { release: true, arch: "x64" }),
        ["build", "--compiler=ldc2", "--build=release", "--arch=x86_64"]);
    assert.deepEqual(dubArgs("test", { release: false, arch: "arm64" }),
        ["test", "--compiler=ldc2", "--arch=aarch64"]);
});

test("the D unittests: the program's runner and the runner of every subpackage with a configuration unittest", () => {
    const dubSdl = { utils: `name "utils"\nconfiguration "library" {}\nconfiguration "unittest" {}`,
        "sciter-capi": `name "sciter-capi"`, core: `name "engine"\nconfiguration "unittest" {}` };
    assert.deepEqual(testRunners(["source", "utils/source", "sciter-capi/source", "core/source"], (folder) => dubSdl[folder]),
        [{ subpackage: null, root: "source" }, { subpackage: "log_tracy:utils", root: "utils/source" },
            { subpackage: "log_tracy:engine", root: "core/source" }], "a subpackage by its name, not by its folder");
    assert.deepEqual(dubArgs("test", { release: false, arch: null, subpackage: "log_tracy:utils", filters: ["utils.utf"] }),
        ["test", "log_tracy:utils", "--compiler=ldc2", "--", "utils.utf"]);
});

test("a filter reaches the runner whose sources have the module or package it names", () => {
    const kinds = { "source/utils": "dir", "source/utils/fsm.d": "file", "utils/source/utils": "dir",
        "utils/source/utils/utf.d": "file", "utils/source/utils/archive": "dir", "utils/source/utils/archive/zip.d": "file" };
    const kindOf = (path) => kinds[path] ?? null;
    assert.ok(filterReaches("utils.fsm", "source", kindOf), "a module");
    assert.ok(!filterReaches("utils.fsm", "utils/source", kindOf), "the same package, another root");
    assert.ok(filterReaches("utils.utf.decodeUtf8: a test's own name", "utils/source", kindOf), "a test of a module");
    assert.ok(filterReaches("utils.archive", "utils/source", kindOf), "a package");
    assert.ok(filterReaches("utils.archive.zip", "utils/source", kindOf), "a module of a package");
    assert.ok(filterReaches("utils", "source", kindOf) && filterReaches("utils", "utils/source", kindOf), "in both");
    assert.ok(!filterReaches("ui.app_session", "utils/source", kindOf));
});

test("a distribution builds the installed program: dub's build type dist", () => {
    assert.deepEqual(dubArgs("build", { release: true, installed: true, arch: null }),
        ["build", "--compiler=ldc2", "--build=dist"]);
});

test("a distribution is for the architecture asked, else this machine's", () => {
    assert.deepEqual(distArches("linux", null, "arm64"), ["arm64"]);
    assert.deepEqual(distArches("linux", "x64", "arm64"), ["x64"]);
    assert.deepEqual(distArches("win32", null, "x64"), ["x64"]);
    assert.deepEqual(distArches("darwin", "x64", "arm64"), ["x64"]);
});

test("a macOS distribution is universal unless one architecture is asked: this machine's built first", () => {
    assert.deepEqual(distArches("darwin", null, "arm64"), ["arm64", "x64"]);
    assert.deepEqual(distArches("darwin", null, "x64"), ["x64", "arm64"]);
});

test("a machine of an architecture not known is told to name one", () => {
    assert.throws(() => distArches("linux", null, "ia32"), /ia32.*--arch/);
    assert.throws(() => distArches("darwin", null, "ia32"), /ia32.*--arch/);
    assert.deepEqual(distArches("linux", "arm64", "ia32"), ["arm64"]);
});

test("a distribution of two architectures is named universal", () => {
    assert.equal(distArchName(["arm64", "x64"]), "universal");
    assert.equal(distArchName(["x64"]), "x64");
    assert.equal(dmgName({ version: "1.2.3", arch: distArchName(["arm64", "x64"]) }), "LogTracy-1.2.3-macos-universal.dmg");
});

test("lipo joins the programs of the architectures into one", () => {
    assert.deepEqual(lipoArgs(["a/log_tracy", "b/log_tracy"], "out/LogTracy"),
        ["-create", "a/log_tracy", "b/log_tracy", "-output", "out/LogTracy"]);
});

test("on macOS dub builds the C library of pcre2 for both architectures, the user's CFLAGS kept", () => {
    assert.deepEqual(dubEnv("darwin", {}), { CFLAGS: "-arch arm64 -arch x86_64" });
    assert.deepEqual(dubEnv("darwin", { CFLAGS: "-g" }), { CFLAGS: "-g -arch arm64 -arch x86_64" });
    assert.equal(dubEnv("linux", {}), undefined);
    assert.equal(dubEnv("win32", { CFLAGS: "-g" }), undefined);
});

test("the Info.plist names the version and the languages", () => {
    const plist = infoPlist({ name: "LogTracy", version: "1.2.3", languages: ["en", "ru"] });
    assert.match(plist, /<key>CFBundleShortVersionString<\/key>\s*<string>1\.2\.3<\/string>/);
    assert.match(plist, /<key>CFBundleVersion<\/key>\s*<string>1\.2\.3<\/string>/);
    assert.match(plist, /<key>CFBundleExecutable<\/key>\s*<string>LogTracy<\/string>/);
    assert.match(plist, /<array>\s*<string>en<\/string>\s*<string>ru<\/string>\s*<\/array>/);
});

test("the desktop entry starts the program where it is installed", () => {
    const entry = desktopEntry({ installDir: "/opt/log_tracy", program: "log_tracy" });
    assert.match(entry, /^\[Desktop Entry\]$/m);
    assert.match(entry, /^Exec=\/opt\/log_tracy\/log_tracy$/m);
    assert.match(entry, /^Icon=\/opt\/log_tracy\/app\.png$/m);
});

test("the installers are named by the version and the architecture as each system names it", () => {
    // one shape on every system: LogTracy-<version>-<system>-<arch>, x64 on Linux too
    assert.equal(dmgName({ version: "1.2.3", arch: "arm64" }), "LogTracy-1.2.3-macos-arm64.dmg");
    assert.equal(dmgName({ version: "1.2.3", arch: "x64" }), "LogTracy-1.2.3-macos-x64.dmg");
    assert.equal(debName({ version: "1.2.3", arch: "x64" }), "LogTracy-1.2.3-linux-x64.deb");
    assert.equal(debName({ version: "1.2.3", arch: "arm64" }), "LogTracy-1.2.3-linux-arm64.deb");
    assert.equal(zipName({ version: "1.2.3", arch: "x64" }), "LogTracy-1.2.3-windows-x64.zip");
    assert.equal(zipName({ version: "1.2.3", arch: "arm64" }), "LogTracy-1.2.3-windows-arm64.zip");
});

test("the disk image by diskutil image where macOS has it, else by hdiutil", () => {
    assert.deepEqual(dmgCommand(true, "/t/dmg", "/t/L.dmg"), ["diskutil",
        ["image", "create", "from", "--format", "ULFO", "--volumeName", "Log Tracy", "/t/dmg", "/t/L.dmg"]]);
    assert.deepEqual(dmgCommand(false, "/t/dmg", "/t/L.dmg"), ["hdiutil",
        ["create", "-volname", "Log Tracy", "-srcfolder", "/t/dmg", "-format", "UDZO", "-ov", "/t/L.dmg"]]);
});

test("the control file of the .deb: the package, its version, Debian's architecture, GTK 3", () => {
    const control = debControl({ version: "1.2.3", arch: "x64" });
    assert.match(control, /^Package: log-tracy$/m);
    assert.match(control, /^Version: 1\.2\.3$/m);
    assert.match(control, /^Architecture: amd64$/m);
    assert.match(control, /^Depends: libgtk-3-0$/m);
    assert.match(control, /^Description: .+\n .+/m); // a summary and a long description
    assert.ok(control.endsWith("\n"), "dpkg-deb wants the last line ended");
});

// the modes of the files are Unix's, which Windows doesn't keep; a .deb is made on Linux only
test("the tree of the .deb: the program in /opt, the desktop entry in the system's applications",
    { skip: process.platform === "win32" && "no Unix file modes on Windows" }, () => {
    const dist = mkdtempSync(join(tmpdir(), "deb-dist-"));
    const root = mkdtempSync(join(tmpdir(), "deb-root-"));
    try {
        for (const file of ["log_tracy", "libsciter.so", "app.png", noticesFile]) writeFileSync(join(dist, file), file);
        makeDebRoot(root, { dist, version: "1.2.3", arch: "arm64" });
        const mode = (path) => statSync(join(root, path)).mode & 0o777;
        assert.equal(mode("opt/log_tracy/log_tracy"), 0o755);
        assert.equal(mode("opt/log_tracy/libsciter.so"), 0o644);
        assert.equal(mode("opt/log_tracy/app.png"), 0o644);
        assert.equal(mode(`opt/log_tracy/${noticesFile}`), 0o644, "the licenses of what the program is built with");
        assert.match(readFileSync(join(root, "usr/share/applications/log_tracy.desktop"), "utf8"),
            /^Exec=\/opt\/log_tracy\/log_tracy$/m);
        assert.match(readFileSync(join(root, "DEBIAN/control"), "utf8"), /^Architecture: arm64$/m);
    } finally {
        rmSync(dist, { recursive: true, force: true });
        rmSync(root, { recursive: true, force: true });
    }
});

test("the zip of Windows is made by PowerShell, the folder in it, quoted for PowerShell", () => {
    assert.deepEqual(zipCommand("C:\\t\\LogTracy", "D:\\dist\\it's.zip"), ["powershell", ["-NoProfile", "-NonInteractive",
        "-Command", "Compress-Archive -Path 'C:\\t\\LogTracy' -DestinationPath 'D:\\dist\\it''s.zip' -Force"]]);
});

test("sign.command signs the bundle next to it, else, from the read-only image, the one in /Applications", () => {
    const script = signScript("LogTracy.app");
    assert.match(script, /\[ -w "LogTracy\.app" \]/);
    assert.match(script, /"\/Applications\/LogTracy\.app"/);
    assert.match(script, /codesign --force --sign - "\$app"/);
});

test("the Sciter library of a system and an architecture", () => {
    assert.equal(sciterLibrary("darwin", "arm64"), "libs/macosx/libsciter.dylib");
    assert.equal(sciterLibrary("darwin", "x64"), "libs/macosx/libsciter.dylib"); // universal
    assert.equal(sciterLibrary("linux", "x64"), "libs/linux/x64/libsciter.so");
    assert.equal(sciterLibrary("win32", "arm64"), "libs/windows/arm64/sciter.dll");
});

test("a Sciter library is kept as its archive of brotli next to it", () => {
    assert.equal(sciterArchive("libs/windows/x64/sciter.dll"), "libs/windows/x64/sciter.dll.br");
});

test("pack-libs packs the libraries dub copies, every one", () => {
    const copied = [...readFileSync(new URL("../../dub.sdl", import.meta.url), "utf8").matchAll(/^copyFiles "([^"]+)"/gm)].map((m) => m[1]);
    assert.deepEqual([...sciterLibraries].sort(), copied.sort());
    for (const library of sciterLibraries) assert.ok(sciterLibraries.includes(sciterLibrary(...platformOf(library))));
});

function platformOf(library) {
    const [, system, arch = "arm64"] = library.split("/");
    return [{ macosx: "darwin", windows: "win32", linux: "linux" }[system], arch];
}

test("a library is unpacked from its archive once, and again when the archive changes", async () => {
    const dir = mkdtempSync(join(tmpdir(), "libs-"));
    try {
        const library = join(dir, "libsciter.so");
        writeFileSync(library, "version 1 ".repeat(1000));
        await packLibrary(library);
        rmSync(library);
        assert.equal(unpackLibrary(library), true);
        assert.equal(readFileSync(library, "utf8"), "version 1 ".repeat(1000));
        assert.equal(unpackLibrary(library), false); // already the one of the archive

        writeFileSync(library, "version 2 ".repeat(1000));
        await packLibrary(library); // a checkout brings another archive
        writeFileSync(library, "stale");
        assert.equal(unpackLibrary(library), true);
        assert.equal(readFileSync(library, "utf8"), "version 2 ".repeat(1000));

        // the library changed, the archive didn't: a new Sciter put by hand, not packed yet
        writeFileSync(library, "new Sciter");
        assert.throws(() => unpackLibrary(library), /pack-libs/);
        assert.equal(readFileSync(library, "utf8"), "new Sciter"); // kept
        rmSync(library); // deleted: unpacked again
        assert.equal(unpackLibrary(library), true);
        assert.equal(readFileSync(library, "utf8"), "version 2 ".repeat(1000));
    } finally {
        rmSync(dir, { recursive: true, force: true });
    }
});

test("pack-libs packs nothing when a library is missing", async () => {
    const dir = mkdtempSync(join(tmpdir(), "libs-"));
    try {
        const present = join(dir, "sciter.dll");
        writeFileSync(present, "library");
        await assert.rejects(packLibs([present, join(dir, "libsciter.so")]), /libsciter\.so/);
        assert.equal(existsSync(sciterArchive(present)), false);
    } finally {
        rmSync(dir, { recursive: true, force: true });
    }
});

test("a file Git LFS hasn't fetched is a pointer, a library is not", () => {
    const pointer = "version https://git-lfs.github.com/spec/v1\noid sha256:4ae7\nsize 25056928\n";
    assert.equal(isLfsPointer(Buffer.from(pointer)), true);
    assert.equal(isLfsPointer(Buffer.from([0xcf, 0xfa, 0xed, 0xfe, 7, 0, 0, 1])), false); // Mach-O
    assert.equal(isLfsPointer(Buffer.from("MZ\x90\0")), false);
    assert.equal(isLfsPointer(Buffer.alloc(0)), false);
});

test("only the Sciter library of the build is pulled, past the exclusion of .lfsconfig", () => {
    // .lfsconfig excludes libs/ from every fetch: an --include alone fetches nothing
    assert.deepEqual(lfsPullArgs("libs/linux/x64/libsciter.so"),
        ["lfs", "pull", "--include=libs/linux/x64/libsciter.so", "--exclude="]);
});

test("the JS tests are named by a pattern: node 22 takes no folder", () => {
    const root = new URL("../../", import.meta.url);
    assert.equal(jsTestArgs[0], "--test");
    // --brief reads the failed tests from this report (build-output-filter.mjs); node 22 writes TAP to a pipe
    assert.ok(jsTestArgs.includes("--test-reporter=spec"));
    const pattern = jsTestArgs.at(-1);
    assert.match(pattern, /\*/, "a pattern, not a folder");
    const tests = readdirSync(new URL("tests/js/", root)).filter((name) => name.endsWith(".test.mjs"))
        .map((name) => `tests/js/${name}`);
    assert.ok(tests.length > 0);
    assert.deepEqual(globSync(pattern, { cwd: fileURLToPath(root) }).map((path) => path.replaceAll("\\", "/")).sort(),
        tests.sort(), "every test file and nothing else");
});

test("the compiler arguments dub describes, separated by zeros", () => {
    const described = "-preview=in\0-preview=dip1000\0\0-I/p/source/\0-I/d/source/\0\0";
    assert.deepEqual(compilerArgs(described), ["-preview=in", "-preview=dip1000", "-I/p/source/", "-I/d/source/"]);
});

test("what the dependencies link: the folders of their libraries and the libraries, as dub describes them for ldc2", () => {
    // as `dub describe --compiler=ldc2 --data=lflags,libs` prints them on macOS (taken from a run)
    const macos = ["-L-framework", "-LCocoa", "-L-L/usr/lib", "-L-L/h/.dub/packages/pcre2/0.1.3/pcre2/build/lib", "-L-lpcre2d"];
    assert.deepEqual(linkerArgs(macos), ["-L-L/usr/lib", "-L-L/h/.dub/packages/pcre2/0.1.3/pcre2/build/lib", "-L-lpcre2d"]);
    // Windows (the form dub gives there, not run: the lflags of the program stay out)
    assert.deepEqual(linkerArgs(["-L/SUBSYSTEM:WINDOWS", "-L/ENTRY:wmainCRTStartup", "-L/LIBPATH:C:\\p\\build\\lib", "-Lpcre2d.lib"]),
        ["-L/LIBPATH:C:\\p\\build\\lib", "-Lpcre2d.lib"]);
    // nothing to link: nothing added
    assert.deepEqual(linkerArgs([]), []);
    assert.deepEqual(linkerArgs(["-L-framework", "-LCocoa"]), []);
});

test("--help or -h asks for the help, whatever else is given", () => {
    const help = { command: "help", release: false, arch: null };
    assert.deepEqual(parseCommand(["--help"]), help);
    assert.deepEqual(parseCommand(["-h"]), help);
    assert.deepEqual(parseCommand(["dist", "--arch", "arm64", "--help"]), help);
    assert.deepEqual(parseCommand(["pack", "-h"]), help);
    assert.deepEqual(parseCommand(["--help", "gen-log"]), help); // gen-log not first: the script's own help
});

test("the help names every command and option", () => {
    assert.ok(commands.length >= 4);
    // an entry of its own, a line of the list: a mention in another's text is not one
    const entry = (name) => new RegExp(`^  ${name}(?![\\w-])`, "m");
    for (const command of commands) assert.match(buildUsage, entry(command), command);
    for (const usage of [buildUsage, runUsage]) {
        for (const option of ["--release", "--arch x64\\|arm64", "--brief", "-h, --help"])
            assert.match(usage, entry(option), option);
    }
    assert.match(buildUsage, entry("--debug-channel"));
    assert.match(runUsage, /run\.mjs/);
    // run.mjs takes options only: a command listed there is one it doesn't have
    const entries = runUsage.split("\n").filter((line) => /^  \S/.test(line));
    assert.deepEqual(entries.filter((line) => !line.startsWith("  -")), []);
});

test("gen-log passes everything after it to the generator, its --help too", () => {
    assert.deepEqual(parseCommand(["gen-log", "big.dlt", "--format", "dlt", "--size", "1G"]),
        { command: "gen-log", release: false, arch: null, toolArgs: ["big.dlt", "--format", "dlt", "--size", "1G"] });
    assert.deepEqual(parseCommand(["gen-log", "--help"]),
        { command: "gen-log", release: false, arch: null, toolArgs: ["--help"] });
    assert.throws(() => parseCommand(["--release", "gen-log", "x.dlt"]), /gen-log/);
});

test("the generator is compiled optimized, with its version and the flags of dub.sdl, into build/tools", () => {
    const args = genLogArgs(["-preview=in", "-I/p/source/"], "darwin");
    assert.ok(args.includes("-O2") && args.includes("-i") && args.includes("-d-version=LogGenerator"));
    assert.ok(args.includes("-preview=in") && args.includes("-I/p/source/"));
    assert.ok(args.includes("scripts/utils/gen_log.d"));
    assert.ok(args.includes("-of=build/tools/gen_log"));
    assert.ok(genLogArgs([], "win32").includes("-of=build/tools/gen_log.exe"));
});

test("test --module tests one D module, its path kept as given", () => {
    assert.deepEqual(parseCommand(["test", "--module", "source/utils/fsm.d"]),
        { command: "test", release: false, arch: null, module: "source/utils/fsm.d" });
    assert.deepEqual(parseCommand(["test", "--module=source/utils/fsm.d"]),
        { command: "test", release: false, arch: null, module: "source/utils/fsm.d" });
    assert.throws(() => parseCommand(["test", "--module"]), /--module/);
    assert.throws(() => parseCommand(["test", "--module", "fsm.txt"]), /\.d/);
    assert.throws(() => parseCommand(["build", "--module", "source/utils/fsm.d"]), /--module/);
    assert.throws(() => parseCommand(["--module", "source/utils/fsm.d"]), /--module/);
    assert.throws(() => parseCommand(["test", "--module", "source/utils/fsm.d", "--arch", "x64"]), /--arch/);
    assert.match(buildUsage, /--module/);
});

test("test --filter runs the D unittests whose names start with the ones given, through unit-threaded's runner", () => {
    assert.deepEqual(parseCommand(["test", "--filter", "utils.fsm", "--filter=formats.dlt"]),
        { command: "test", release: false, arch: null, filters: ["utils.fsm", "formats.dlt"] });
    assert.deepEqual(dubArgs("test", { release: false, arch: null, filters: ["utils.fsm", "formats.dlt"] }),
        ["test", "--compiler=ldc2", "--", "utils.fsm", "formats.dlt"]);
    assert.throws(() => parseCommand(["test", "--filter"]), /--filter/);
    assert.throws(() => parseCommand(["build", "--filter", "utils.fsm"]), /--filter/);
    assert.throws(() => parseCommand(["test", "--filter", "utils.fsm", "--module", "source/utils/fsm.d"]), /--filter/);
    for (const usage of [buildUsage, testUsage]) assert.match(usage, /--filter/);
});

test("test --changed and --jobs: which of the D unittests run, and in how many processes", () => {
    assert.deepEqual(parseCommand(["test", "--changed", "--jobs", "6"]),
        { command: "test", release: false, arch: null, changed: true, jobs: 6 });
    assert.deepEqual(parseCommand(["test", "--jobs=1"]), { command: "test", release: false, arch: null, jobs: 1 });
    for (const wrong of [["--jobs"], ["--jobs", "0"], ["--jobs", "many"], ["--jobs", "2.5"]])
        assert.throws(() => parseCommand(["test", ...wrong]), /--jobs/);
    for (const option of [["--changed"], ["--jobs", "2"]]) {
        assert.throws(() => parseCommand(["build", ...option]), /option of test/);
        // a filter and a module have runners of their own, in one process
        assert.throws(() => parseCommand(["test", "--filter", "utils.fsm", ...option]), new RegExp(option[0]));
        assert.throws(() => parseCommand(["test", "--module", "source/utils/fsm.d", ...option]), new RegExp(option[0]));
        for (const usage of [buildUsage, testUsage]) assert.match(usage, new RegExp(option[0]));
    }
});

test("the common runner of the D unittests is a configuration dub builds, of the build type of the tests", () => {
    assert.deepEqual(dubArgs("build", { release: false, arch: "x64", allTests: true }),
        ["build", "--compiler=ldc2", "--config=all-tests", "--build=unittest", "--arch=x86_64"]);
    const dubSdl = readFileSync(new URL("../../dub.sdl", import.meta.url), "utf8");
    assert.match(dubSdl, /^configuration "all-tests"/m);
    assert.ok(dubSdl.indexOf('configuration "application"') < dubSdl.indexOf('configuration "all-tests"'),
        "a plain dub build takes the first: the program");
});

test("one module is compiled with its unittests, a main and the flags of dub.sdl, into build/tools", () => {
    const args = moduleTestArgs(["-preview=in", "-I/p/source/"], "source/utils/fsm.d", "darwin");
    assert.ok(args.includes("-unittest") && args.includes("-main") && args.some((arg) => arg.startsWith("-i=")));
    assert.ok(args.includes("-preview=in") && args.includes("-I/p/source/"));
    assert.ok(args.includes("source/utils/fsm.d"));
    assert.ok(args.includes("-of=build/tools/test_fsm"));
    assert.ok(args.includes("-od=build/tools/obj/test_fsm"));
    assert.ok(moduleTestArgs([], "source/utils/fsm.d", "win32").includes("-of=build/tools/test_fsm.exe"));
});

test("a dependency with unittests of its own is left out of a module's test, compiled apart without them", () => {
    // its unittests don't compile with the flags of dub.sdl
    const flags = ["-preview=dip1000", "-I/p/source/", "-I/dub/dxml/0.4.5/dxml/source/"];
    assert.ok(moduleTestArgs(flags, "source/utils/fsm.d", "darwin").includes("-i=-dxml"));
    const apart = apartArgs(flags, "darwin", () => ["dxml/parser.d", "dxml/util.d", "dxml/readme.md"]);
    assert.ok(!apart.includes("-unittest"));
    assert.ok(apart.includes(join("/dub/dxml/0.4.5/dxml/source/", "dxml/parser.d")) && !apart.some((arg) => arg.endsWith(".md")));
    assert.ok(moduleTestArgs(flags, "source/utils/fsm.d", "darwin").includes(apart.find((arg) => arg.startsWith("-of=")).slice(4)));
});

test("--brief: build, test and dist tell only what failed", () => {
    assert.deepEqual(parseCommand(["test", "--brief"]), { command: "test", release: false, arch: null, brief: true });
    assert.deepEqual(parseCommand(["--brief", "--release"]), { command: "build", release: true, arch: null, brief: true });
    assert.deepEqual(parseCommand(["dist", "--brief"]), { command: "dist", release: true, arch: null, brief: true });
    assert.deepEqual(parseCommand(["test", "--module", "source/utils/fsm.d", "--brief"]),
        { command: "test", release: false, arch: null, module: "source/utils/fsm.d", brief: true });
    // gen-log and bench take their own options: --brief is theirs to refuse
    assert.deepEqual(parseCommand(["gen-log", "x.dlt", "--brief"]).toolArgs, ["x.dlt", "--brief"]);
    for (const usage of [buildUsage, runUsage]) assert.match(usage, /--brief/);
});

test("bench passes everything after it to scripts/utils/bench.mjs, its --help too", () => {
    assert.deepEqual(parseCommand(["bench", "big.dlt", "--runs", "5"]),
        { command: "bench", release: false, arch: null, toolArgs: ["big.dlt", "--runs", "5"] });
    assert.deepEqual(parseCommand(["bench", "--help"]), { command: "bench", release: false, arch: null, toolArgs: ["--help"] });
    assert.throws(() => parseCommand(["--release", "bench"]), /build\.mjs bench/, "told how to write it");
});

test("the notices of the licenses are in the repository, with every library and font built into the program", () => {
    const root = new URL("../../", import.meta.url);
    const notices = readFileSync(new URL(noticesFile, root), "utf8");
    // a section a work, headed by its name, then its version or what it is in parentheses
    const sections = notices.split(/^={70,}$/m).map((text) => text.trim())
        .map((text) => ({ name: text.split("\n")[0].split(/\s+\d+\.\d+|\s*\(/)[0], text }))
        .filter((section) => section.name);
    // every font of resources/fonts, by the family its file is named by
    const fonts = readdirSync(new URL("resources/fonts/", root)).filter((name) => name.endsWith(".ttf"))
        .map((name) => name.split(/[-.]/)[0]);
    assert.ok(fonts.length > 0);
    for (const font of fonts) {
        const notice = sections.find((section) => font.startsWith(section.name.replaceAll(" ", "")));
        assert.ok(notice, `no notice of the font ${font}`);
        assert.match(notice.text, /^Copyright /m, font);
    }
    // every package of the program (unit-threaded is of its tests only), by its name or as the D binding of a library
    const { versions } = JSON.parse(readFileSync(new URL("dub.selections.json", root), "utf8"));
    const packages = Object.keys(versions).filter((name) => name !== "unit-threaded");
    assert.ok(packages.length > 0);
    for (const name of packages) {
        const notice = sections.find((section) => section.name === name || section.name === `${name}-d`);
        assert.ok(notice, `no notice of the package ${name}`);
        assert.match(notice.text, /^Copyright /m, name);
        const version = versions[name].split("+")[0];
        assert.ok(notice.text.startsWith(`${notice.name} ${version} `), `the notice of ${name} is not of ${version}`);
    }
    // the C libraries the packages compile in
    for (const name of ["PCRE2", "University of Cambridge", "Zoltan Herczeg", "QuickJS-NG", "SIL OPEN FONT LICENSE"])
        assert.match(notices, new RegExp(name), name);
});
