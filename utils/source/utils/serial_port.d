//! SerialPort: a serial port (a tty of Posix, a COM port of Windows) opened as 8N1 raw bytes,
//! read with a timeout.
module utils.serial_port;

import utils.wake_signal : WakeSignal;

//! @brief An open serial port: 8 data bits, no parity, one stop bit, no flow control. Not
//! copyable: it owns the handle. Used from one thread.
struct SerialPort
{
    version (Posix)
        private int _fd = -1;
    else version (Windows)
    {
        import core.sys.windows.windows : HANDLE, INVALID_HANDLE_VALUE;

        private HANDLE _handle = INVALID_HANDLE_VALUE;
    }

    @disable this(this);

    ~this() nothrow @nogc
    {
        close();
    }

    //! @param path - `/dev/ttyUSB0`, `/dev/cu.usbserial-1`, `COM3`
    //! @param baud - 1200 .. 921600 (on Linux the usual ones, any number on macOS)
    //! @throws Exception if the port can't be opened or set
    void open(string path, uint baud)
    {
        assert(!isOpen, "the port is open");
        version (Posix)
            openPosix(path, baud);
        else version (Windows)
            openWindows(path, baud);
        else
            throw new Exception("serial ports are not supported here");
    }

    bool isOpen() const pure nothrow @nogc
    {
        version (Posix)
            return _fd != -1;
        else version (Windows)
            return _handle != INVALID_HANDLE_VALUE;
        else
            return false;
    }

    //! Waits for bytes up to `timeoutMsecs` and takes what there is
    //! @param timeoutMsecs - 0 or less: looks and returns at once (waits a millisecond on Windows)
    //! @return how many bytes, 0 when none came in time, -1 when the port is gone (hung up, the
    //! device pulled out, an error)
    ptrdiff_t read(ubyte[] buffer, int timeoutMsecs) nothrow @nogc
    {
        assert(buffer.length > 0, "a read into nothing would read as a port that is gone");
        if (!isOpen)
            return -1;
        version (Posix)
            return readPosix(buffer, timeoutMsecs > 0 ? timeoutMsecs : 0, -1);
        else version (Windows)
            return readWindows(buffer, timeoutMsecs);
        else
            return -1;
    }

    //! @brief Waits for bytes, or until `wake` is fired (the stop of the reader), and takes what
    //! there is. POSIX waits on the port and the signal at once; Windows waits in slices of 50 ms
    //! and looks at the signal between them (a ReadFile the signal can't break)
    //! @param timeoutMsecs - the longest wait (a backstop: a fire wakes it)
    //! @return as read(): 0 when woken or none came in time
    ptrdiff_t read(ubyte[] buffer, int timeoutMsecs, WakeSignal wake) nothrow
    {
        assert(buffer.length > 0, "a read into nothing would read as a port that is gone");
        if (!isOpen)
            return -1;
        version (Posix)
            return readPosix(buffer, timeoutMsecs > 0 ? timeoutMsecs : 0, wake.handle);
        else version (Windows)
        {
            import core.time : MonoTime, msecs;

            enum slice = 50;
            const until = MonoTime.currTime + timeoutMsecs.msecs;
            for (;;)
            {
                const n = readWindows(buffer, slice);
                if (n != 0 || wake.fired || MonoTime.currTime >= until)
                    return n;
            }
        }
        else
            return -1;
    }

    //! Releases the port. Idempotent
    void close() nothrow @nogc
    {
        version (Posix)
        {
            import core.sys.posix.unistd : posixClose = close;

            if (_fd != -1)
                posixClose(_fd);
            _fd = -1;
        }
        else version (Windows)
        {
            import core.sys.windows.windows : CloseHandle;

            if (_handle != INVALID_HANDLE_VALUE)
                CloseHandle(_handle);
            _handle = INVALID_HANDLE_VALUE;
        }
    }

    version (Posix)
    {
        private void openPosix(string path, uint baud)
        {
            import core.sys.posix.fcntl : O_NOCTTY, O_NONBLOCK, O_RDWR, posixOpen = open;
            import core.sys.posix.termios;
            import core.sys.posix.unistd : posixClose = close;
            import std.exception : errnoEnforce;
            import std.string : toStringz;

            const speed = speedOf(baud);
            const fd = posixOpen(path.toStringz, O_RDWR | O_NOCTTY | O_NONBLOCK);
            errnoEnforce(fd != -1, "Can't open the port " ~ path);
            bool done;
            scope (exit)
                if (!done)
                    posixClose(fd);
            termios settings;
            errnoEnforce(tcgetattr(fd, &settings) == 0, path ~ " is not a serial port");
            cfmakeraw(&settings);
            settings.c_cflag |= CLOCAL | CREAD;
            settings.c_cflag &= ~(CSTOPB | PARENB);
            settings.c_cc[VMIN] = 0;
            settings.c_cc[VTIME] = 0;
            errnoEnforce(cfsetispeed(&settings, speed) == 0 && cfsetospeed(&settings, speed) == 0,
                "Can't set the speed of " ~ path);
            errnoEnforce(tcsetattr(fd, TCSANOW, &settings) == 0, "Can't set the port " ~ path);
            _fd = fd;
            done = true;
        }

        //! @param timeoutMsecs - as poll() takes it: -1 no limit
        //! @param wakeHandle - also waited on, -1: none
        private ptrdiff_t readPosix(ubyte[] buffer, int timeoutMsecs, int wakeHandle) nothrow @nogc
        {
            import core.stdc.errno : EAGAIN, EINTR, errno;
            import core.sys.posix.poll : poll, pollfd, POLLERR, POLLHUP, POLLIN, POLLNVAL;
            import core.sys.posix.unistd : posixRead = read, usleep;

            pollfd[2] fds = [pollfd(_fd, POLLIN, 0), pollfd(wakeHandle, POLLIN, 0)];
            const ready = poll(fds.ptr, wakeHandle >= 0 ? 2 : 1, timeoutMsecs);
            const waiting = fds[0];
            if (ready == 0)
                return 0;
            if (ready < 0)
                return errno == EINTR ? 0 : -1;
            // What the device sent before it went away is read first: the error comes with the
            // bytes (a USB adapter pulled out), and is told by the read that finds none
            if (waiting.revents & POLLIN)
            {
                const n = posixRead(_fd, buffer.ptr, buffer.length);
                if (n > 0)
                    return n;
                if (n < 0 && (errno == EAGAIN || errno == EINTR))
                {
                    usleep(2000); // a poll that says readable and a read that finds nothing: not a loop
                    return 0;
                }
                return -1; // 0 after a poll that said readable: the end, the device is gone
            }
            return waiting.revents & (POLLERR | POLLNVAL | POLLHUP) ? -1 : 0;
        }
    }

    version (Windows)
    {
        private void openWindows(string path, uint baud)
        {
            import core.sys.windows.windows;
            import std.exception : enforce;
            import std.utf : toUTF16z;

            // COM10 and above need the device namespace; it is right for the lower ones too
            const name = path.length > 3 && path[0 .. 4] == `\\.\` ? path : `\\.\` ~ path;
            HANDLE handle = CreateFileW(name.toUTF16z, GENERIC_READ | GENERIC_WRITE, 0, null, OPEN_EXISTING, 0, null);
            enforce(handle != INVALID_HANDLE_VALUE, "Can't open the port " ~ path);
            bool done;
            scope (exit)
                if (!done)
                    CloseHandle(handle);
            DCB dcb;
            dcb.DCBlength = DCB.sizeof;
            enforce(GetCommState(handle, &dcb), path ~ " is not a serial port");
            // A bigger buffer of the driver than its default (a few KiB): the thread that reads
            // may be stopped for a moment (a collection of the GC), and a fast port fills it
            SetupComm(handle, 64 << 10, 64 << 10);
            dcb.BaudRate = baud;
            dcb.ByteSize = 8;
            dcb.Parity = NOPARITY;
            dcb.StopBits = ONESTOPBIT;
            dcb.fBinary = true;
            dcb.fParity = false;
            dcb.fOutxCtsFlow = false;
            dcb.fOutxDsrFlow = false;
            dcb.fDtrControl = DTR_CONTROL_ENABLE;
            dcb.fOutX = false;
            dcb.fInX = false;
            dcb.fRtsControl = RTS_CONTROL_ENABLE;
            enforce(SetCommState(handle, &dcb), "Can't set the port " ~ path);
            _handle = handle;
            done = true;
        }

        private ptrdiff_t readWindows(ubyte[] buffer, int timeoutMsecs) nothrow @nogc
        {
            import core.sys.windows.windows;

            // What is there comes at once; with nothing there a byte is waited for up to the time
            COMMTIMEOUTS timeouts;
            timeouts.ReadIntervalTimeout = DWORD.max;
            timeouts.ReadTotalTimeoutMultiplier = DWORD.max;
            timeouts.ReadTotalTimeoutConstant = timeoutMsecs > 0 ? cast(DWORD) timeoutMsecs : 1;
            if (!SetCommTimeouts(_handle, &timeouts))
                return -1;
            DWORD got;
            if (!ReadFile(_handle, buffer.ptr, cast(DWORD) buffer.length, &got, null))
                return -1;
            return got;
        }
    }
}

//! Whether the system has this speed: asked before a port is opened, so that a speed that can't
//! be had is refused at once and not retried for ever
bool isSupportedBaud(uint baud) pure nothrow @nogc @safe
{
    if (baud == 0)
        return false;
    version (linux)
    {
        // The speeds with a constant of the system (speedOf)
        switch (baud)
        {
        case 1200, 2400, 4800, 9600, 19_200, 38_400, 57_600, 115_200, 230_400, 460_800, 921_600:
            return true;
        default:
            return false;
        }
    }
    else
        return true; // the speed is the number itself
}

@("isSupportedBaud: no speed of 0, the usual ones are there")
unittest
{
    assert(!isSupportedBaud(0));
    foreach (baud; [1200u, 2400, 4800, 9600, 19_200, 38_400, 57_600, 115_200, 230_400, 921_600])
        assert(isSupportedBaud(baud), "a usual speed");
}

version (linux)
@("isSupportedBaud: Linux knows the speeds of its table only")
unittest
{
    assert(!isSupportedBaud(250_000));
    assert(isSupportedBaud(460_800));
}

version (Posix)
{
    import core.sys.posix.termios : speed_t, termios;

    //! The constant of the system for a speed
    //! @throws Exception for a speed that isn't isSupportedBaud
    private speed_t speedOf(uint baud)
    {
        import std.conv : to;

        if (!isSupportedBaud(baud))
            throw new Exception("the speed " ~ baud.to!string ~ " is not supported");
        version (linux)
        {
            import core.sys.posix.termios;

            switch (baud)
            {
            case 1200: return B1200;
            case 2400: return B2400;
            case 4800: return B4800;
            case 9600: return B9600;
            case 19_200: return B19200;
            case 38_400: return B38400;
            // Not in druntime for Linux: the values of asm-generic/termbits.h (x86, ARM, RISC-V)
            case 57_600: return 0x1001;
            case 115_200: return 0x1002;
            case 230_400: return 0x1003;
            case 460_800: return 0x1004;
            case 921_600: return 0x1007;
            default: assert(false, "isSupportedBaud lets only the speeds above in");
            }
        }
        else
            return baud; // macOS and the BSDs: the speed is the number itself
    }

    // Not in druntime: raw mode of a terminal (it is in libc of Linux and macOS)
    private extern (C) void cfmakeraw(termios*) nothrow @nogc;
}

version (unittest)
version (Posix)
{
    //! A pair of pseudo terminals: a program writes to `master` what a device would send, and the
    //! port is opened at `slavePath`
    struct Pty
    {
        int master = -1;
        string slavePath;

        @disable this(this);

        static Pty make()
        {
            import core.sys.posix.fcntl : O_NOCTTY, O_RDWR;
            import core.sys.posix.stdlib : grantpt, posix_openpt, ptsname, unlockpt;
            import std.conv : to;
            import std.exception : errnoEnforce;

            Pty pty;
            pty.master = posix_openpt(O_RDWR | O_NOCTTY);
            errnoEnforce(pty.master != -1, "posix_openpt");
            errnoEnforce(grantpt(pty.master) == 0 && unlockpt(pty.master) == 0, "grantpt");
            pty.slavePath = ptsname(pty.master).to!string;
            return pty;
        }

        void send(string text)
        {
            import core.sys.posix.unistd : write;

            const n = write(master, text.ptr, text.length);
            assert(n == cast(ptrdiff_t) text.length, "the pty took the bytes");
        }

        void hangUp()
        {
            import core.sys.posix.unistd : close;

            if (master != -1)
                close(master);
            master = -1;
        }

        ~this()
        {
            hangUp();
        }
    }
}

version (Posix)
@("SerialPort: the bytes a device sends are read, a quiet port gives 0 after the timeout")
unittest
{
    auto pty = Pty.make();
    SerialPort port;
    port.open(pty.slavePath, 115_200);
    assert(port.isOpen);

    ubyte[64] buffer;
    assert(port.read(buffer[], 20) == 0, "nothing was sent");
    pty.send("one\n");
    const n = port.read(buffer[], 1000);
    assert(n == 4 && cast(const(char)[]) buffer[0 .. 4] == "one\n");
    port.close();
    assert(!port.isOpen);
    port.close(); // idempotent
}

version (Posix)
@("SerialPort: a read with a wake signal waits until bytes come or the signal is fired")
unittest
{
    import core.thread : Thread;
    import core.time : msecs, seconds, MonoTime;

    auto pty = Pty.make();
    SerialPort port;
    port.open(pty.slavePath, 115_200);
    scope (exit)
        port.close();
    auto wake = new WakeSignal;
    scope (exit)
        wake.close();

    ubyte[64] buffer;
    pty.send("one\n");
    assert(port.read(buffer[], 10_000, wake) == 4, "the bytes, without waiting for the signal");
    auto waking = new Thread({
        Thread.sleep(30.msecs);
        wake.fire();
    });
    waking.start();
    const started = MonoTime.currTime;
    assert(port.read(buffer[], 10_000, wake) == 0, "woken: no bytes, the port not gone");
    assert(MonoTime.currTime - started < 5.seconds, "woken, not timed out");
    waking.join();
}

version (Posix)
@("SerialPort: the bytes are raw, no line editing, no translation of line ends")
unittest
{
    auto pty = Pty.make();
    SerialPort port;
    port.open(pty.slavePath, 9600);

    pty.send("a\r\nb\x03\x04\x1a");
    ubyte[64] buffer;
    size_t got;
    foreach (_; 0 .. 10)
    {
        const n = port.read(buffer[got .. $], 100);
        assert(n >= 0);
        got += n;
        if (got >= 7)
            break;
    }
    assert(buffer[0 .. got] == cast(const(ubyte)[]) "a\r\nb\x03\x04\x1a");
}

version (Posix)
@("SerialPort: a hung up device is gone, a path that is no port is refused")
unittest
{
    import std.exception : collectException;

    auto pty = Pty.make();
    SerialPort port;
    port.open(pty.slavePath, 115_200);
    pty.hangUp();
    ubyte[16] buffer;
    ptrdiff_t n = 0;
    foreach (_; 0 .. 20)
    {
        n = port.read(buffer[], 50);
        if (n < 0)
            break;
    }
    assert(n == -1, "the port stays readable after the device is gone");

    SerialPort missing;
    assert(collectException(missing.open("/dev/log_tracy_no_such_port", 9600)) !is null);
    assert(!missing.isOpen);
}

// Over a pipe: a pty can't show it. Linux and macOS drop what its master sent when it closes
// (the poll tells POLLIN and POLLHUP, and the read finds nothing); a pipe tells the same and
// keeps its bytes
version (Posix)
@("SerialPort: the bytes sent before the device went away are read before the port is gone")
unittest
{
    import core.sys.posix.unistd : posixClose = close, pipe, write;

    int[2] ends;
    assert(pipe(ends) == 0);
    SerialPort port;
    port._fd = ends[0]; // the port owns it from here
    const text = "last words\n";
    assert(write(ends[1], text.ptr, text.length) == text.length);
    posixClose(ends[1]);

    ubyte[64] buffer;
    size_t got;
    ptrdiff_t n;
    foreach (_; 0 .. 20)
    {
        n = port.read(buffer[got .. $], 50);
        if (n < 0)
            break;
        got += n;
    }
    assert(n == -1, "the port stays readable after the device is gone");
    assert(cast(const(char)[]) buffer[0 .. got] == "last words\n", "the bytes of the last moment are lost");
}
