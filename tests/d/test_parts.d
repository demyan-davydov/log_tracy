//! What one process of the common runner of the D unittests runs (the configuration all-tests of dub.sdl, whose main
//! scripts/utils/all-tests-main.mjs writes): the tests of the folders of sources asked, and of them one part of
//! several, so that processes side by side run them all, each test once.
module test_parts;

import unit_threaded.runner.reflection : TestData;

//! The tests of the modules of one folder of sources
struct TestRoot
{
    string root; //!< as dub.sdl gives it: "source", "engine/source"
    const(TestData)[] tests;
}

//! Runs the tests `args` ask for: `--part=2/4` the second of four parts, `--root=engine/source` (repeatable) those of
//! this folder only; the rest are the options and the names of unit-threaded's runner. Before a part it tells
//! "Part 2/4: 1199 of 4796 tests": scripts/build.mjs counts by it that every test ran
//! @returns the exit code of the process
int runPart(string[] args, const TestRoot[] roots)
{
    import core.stdc.stdio : _IONBF;
    import std.stdio : stderr, stdout, writefln;
    import unit_threaded.runner.runner : runTests;

    // To a pipe C writes by blocks: the name of a test that hangs or crashes would stay in the process
    stdout.setvbuf(0, _IONBF);
    Asked asked;
    try
        asked = askedBy(args, roots);
    catch (Exception e)
    {
        stderr.writeln(e.msg);
        return 2;
    }
    const all = testsOf(roots, asked.roots);
    const part = partOf(all, asked.part, asked.parts);
    if (asked.split)
    {
        writefln("Part %s/%s: %s of %s tests", asked.part, asked.parts, part.length, all.length);
        if (part.length == 0)
            return 0; // fewer tests than parts: the runner takes none for a mistake
    }
    return runTests(asked.rest, part);
}

private struct Asked
{
    bool split; // a part was asked, 1/1 too
    size_t part = 1, parts = 1;
    string[] roots; // none: all of them
    string[] rest; // the arguments of unit-threaded's runner, the program's name first
}

private Asked askedBy(string[] args, const TestRoot[] roots)
{
    import std.algorithm : canFind, findSplit, map, startsWith;
    import std.array : join;
    import std.conv : to;
    import std.exception : enforce;

    Asked asked;
    foreach (arg; args)
    {
        if (arg.startsWith("--part="))
        {
            const split = arg["--part=".length .. $].findSplit("/");
            asked.split = true;
            asked.part = split[0].to!size_t;
            asked.parts = split[2].to!size_t;
            enforce(asked.part >= 1 && asked.part <= asked.parts, "no such part: " ~ arg);
        }
        else if (arg.startsWith("--root="))
        {
            const root = arg["--root=".length .. $];
            enforce(roots.canFind!(r => r.root == root), "no such folder of sources: " ~ root ~ ", there are "
                ~ roots.map!(r => r.root).join(", "));
            asked.roots ~= root;
        }
        else
            asked.rest ~= arg;
    }
    return asked;
}

private const(TestData)[] testsOf(const TestRoot[] roots, const string[] asked)
{
    import std.algorithm : canFind;

    const(TestData)[] tests;
    foreach (ref r; roots)
        if (!asked.length || asked.canFind(r.root))
            tests ~= r.tests;
    return tests;
}

// The part `part` (from 1) of `parts`: every `parts`th test in the order of their names. The long tests of a module
// stand side by side, so they go to different parts
private const(TestData)[] partOf(const(TestData)[] tests, size_t part, size_t parts)
{
    import std.algorithm : makeIndex;
    import std.array : array;
    import std.range : drop, stride;

    if (parts == 1)
        return tests;
    auto order = new size_t[tests.length];
    makeIndex!((a, b) => a.getPath < b.getPath)(tests, order);
    const(TestData)[] taken;
    foreach (i; order.drop(part - 1).stride(parts))
        taken ~= tests[i];
    return taken;
}

version (unittest) private const(TestData)[] named(string[] names...)
{
    const(TestData)[] tests;
    foreach (name; names)
        tests ~= TestData(null, name);
    return tests;
}

@("runPart: the parts hold every test once, whatever their number")
unittest
{
    import std.algorithm : map, sort;
    import std.array : array;

    const tests = named("e", "b", "d", "a", "c");
    foreach (parts; 1 .. 8)
    {
        string[] seen;
        foreach (part; 1 .. parts + 1)
            seen ~= partOf(tests, part, parts).map!(t => t.name.idup).array;
        assert(seen.sort.release == ["a", "b", "c", "d", "e"]);
    }
    assert(partOf(tests, 2, 2).map!(t => t.name.idup).array == ["b", "d"], "by turns, in the order of the names");
}

@("runPart: its options are taken out, the rest goes to the runner; a folder or a part there isn't is refused")
unittest
{
    import std.exception : assertThrown;

    const roots = [TestRoot("source", named("ui.a", "ui.b")), TestRoot("engine/source", named("domain.a"))];
    const asked = askedBy(["all_tests", "--part=2/4", "-c", "--root=engine/source", "utils.fsm"], roots);
    assert(asked.split && asked.part == 2 && asked.parts == 4 && asked.roots == ["engine/source"]);
    assert(asked.rest == ["all_tests", "-c", "utils.fsm"]);
    assert(testsOf(roots, asked.roots).length == 1 && testsOf(roots, null).length == 3);
    foreach (wrong; ["--part=5/4", "--part=0/4", "--part=1", "--root=enginesource"])
        assertThrown(askedBy(["all_tests", wrong], roots), wrong);
}
