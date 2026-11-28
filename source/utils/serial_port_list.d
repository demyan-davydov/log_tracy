//! The serial ports the system has now, by the paths `utils/serial_port` opens: the `cu.*`
//! devices of macOS, the ttys of Linux with a device behind them, the COM ports of Windows.
module utils.serial_port_list;

//! @return the paths of the ports in their natural order, none when they can't be listed
string[] serialPorts() nothrow
{
    import utils.app_log : appLog;

    try
    {
        version (OSX)
        {
            import std.algorithm : map;
            import std.array : array;
            import std.file : SpanMode, dirEntries;
            import std.path : baseName;

            return macSerialPorts(dirEntries("/dev", SpanMode.shallow).map!(e => baseName(e.name)).array);
        }
        else version (linux)
            return linuxSerialPorts("/sys/class/tty");
        else version (Windows)
            return windowsSerialPorts();
        else
            return null;
    }
    catch (Exception e)
    {
        appLog("error: the serial ports can't be listed: " ~ e.msg);
        return null;
    }
}

//! @param devNames - names of `/dev`
//! @return the paths of the serial ports of macOS among them, those of the system left out
string[] macSerialPorts(const(string)[] devNames) pure @safe
{
    import std.algorithm : canFind, startsWith;

    static immutable ofTheSystem = ["cu.Bluetooth-Incoming-Port", "cu.debug-console", "cu.wlan-debug"];
    string[] names;
    foreach (name; devNames)
        if (name.startsWith("cu.") && !ofTheSystem[].canFind(name))
            names ~= name;
    return devPaths(names);
}

//! @param ttyClass - `/sys/class/tty`
//! @return the paths of the ttys of Linux that are ports: with a device behind them, and not a
//! place of a port with no hardware (`type` 0)
string[] linuxSerialPorts(string ttyClass)
{
    import std.file : SpanMode, dirEntries, exists, readText;
    import std.path : baseName, buildPath;
    import std.string : strip;

    if (!exists(ttyClass))
        return null;
    string[] names;
    foreach (entry; dirEntries(ttyClass, SpanMode.shallow))
    {
        if (!exists(buildPath(entry.name, "device")))
            continue; // a console, a pseudo-terminal
        const type = buildPath(entry.name, "type"); // of the ports of the serial core only
        if (exists(type) && readText(type).strip == "0")
            continue;
        names ~= baseName(entry.name);
    }
    return devPaths(names);
}

//! Sorts the names of ports so that a number in them counts as a number: COM3 before COM10
void sortPortNames(string[] names) pure @safe
{
    import std.algorithm : sort;
    import std.ascii : isDigit;
    import std.typecons : tuple;

    // The name before its last number, then that number: the shorter one is the smaller
    static key(string name) pure @safe nothrow @nogc
    {
        size_t digits = name.length;
        while (digits > 0 && name[digits - 1].isDigit)
            --digits;
        return tuple(name[0 .. digits], name.length - digits, name[digits .. $]);
    }

    names.sort!((a, b) => key(a) < key(b));
}

//! The paths of `/dev` of these names, in the order of the ports
private string[] devPaths(string[] names) pure @safe
{
    sortPortNames(names);
    foreach (ref name; names)
        name = "/dev/" ~ name;
    return names;
}

version (Windows) private string[] windowsSerialPorts()
{
    import core.sys.windows.winerror : ERROR_FILE_NOT_FOUND;
    import std.windows.registry : Registry, RegistryException;

    string[] names;
    try
    {
        // The system keeps the ports there are now here
        auto key = Registry.localMachine.getKey(`HARDWARE\DEVICEMAP\SERIALCOMM`);
        foreach (value; key.values)
            names ~= value.value_SZ;
    }
    catch (RegistryException e)
    {
        if (e.error != ERROR_FILE_NOT_FOUND)
            throw e;
        return null; // without any port the key may be missing: no error to tell
    }
    sortPortNames(names);
    return names;
}

@("macSerialPorts: the cu devices as paths, sorted; the system's own and the other names left out")
unittest
{
    const names = ["tty.usbserial-110", "cu.usbserial-110", "cu.Bluetooth-Incoming-Port", "disk0",
        "cu.debug-console", "cu.wlan-debug", "cu.usbmodem2", "cu.usbmodem10"];
    assert(macSerialPorts(names) == ["/dev/cu.usbmodem2", "/dev/cu.usbmodem10", "/dev/cu.usbserial-110"]);
    assert(macSerialPorts(null).length == 0);
}

@("linuxSerialPorts: ttys with a device, a place with no hardware left out")
unittest
{
    import std.file : mkdirRecurse, rmdirRecurse, tempDir, write;
    import std.path : buildPath;
    import std.uuid : randomUUID;

    const root = buildPath(tempDir, "log_tracy-ttys-" ~ randomUUID.toString);
    scope (exit)
        rmdirRecurse(root);
    void tty(string name, bool device, string type = null)
    {
        const dir = buildPath(root, name);
        mkdirRecurse(device ? buildPath(dir, "device") : dir);
        if (type !is null)
            write(buildPath(dir, "type"), type);
    }

    tty("tty0", false); // a virtual console
    tty("ttyS0", true, "4\n"); // a port of the board
    tty("ttyS1", true, "0\n"); // a place with no hardware
    tty("ttyUSB10", true); // usb-serial has no type
    tty("ttyUSB2", true);
    tty("ttyACM0", true);

    assert(linuxSerialPorts(root) == ["/dev/ttyACM0", "/dev/ttyS0", "/dev/ttyUSB2", "/dev/ttyUSB10"]);
}

@("linuxSerialPorts: no ports without the folder of the ttys")
unittest
{
    assert(linuxSerialPorts("/no/such/folder").length == 0);
}

@("sortPortNames: numbers count as numbers")
unittest
{
    auto names = ["COM10", "COM3", "CNCA0", "COM1"];
    sortPortNames(names);
    assert(names == ["CNCA0", "COM1", "COM3", "COM10"]);
}

// A smoke check: what it sees depends on the hardware, nothing on a machine with no port
@("serialPorts: smoke, what the machine has now, each once")
unittest
{
    import std.algorithm : uniq;
    import std.array : array;

    const ports = serialPorts();
    assert(ports.dup.uniq.array.length == ports.length);
}
