//! Secrets nobody can guess: random bytes of the generator of the system (/dev/urandom; on
//! Windows RtlGenRandom), an id made of them (the id of a session a local server gives a
//! client, its token), and the comparison of a secret that tells nothing by its time.
module utils.secure_random;

//! @brief Fills `bytes` with random bytes of the system's generator
//! @throws Exception if the system gives none
void secureRandom(ubyte[] bytes)
{
    version (Windows)
    {
        if (!SystemFunction036(bytes.ptr, cast(uint) bytes.length))
            throw new Exception("the system gave no random bytes");
    }
    else
    {
        import std.stdio : File;

        auto source = File("/dev/urandom", "rb");
        if (source.rawRead(bytes).length != bytes.length)
            throw new Exception("the system gave no random bytes");
    }
}

version (Windows)
{
    pragma(lib, "advapi32");
    // RtlGenRandom, under the name advapi32 exports it by
    private extern (Windows) ubyte SystemFunction036(void* buffer, uint length) nothrow @nogc;
}

//! @returns an id of 128 random bits: 32 hex digits
string secureRandomId()
{
    import std.digest : toHexString;
    import std.string : toLower;

    ubyte[16] bytes;
    secureRandom(bytes[]);
    return bytes.toHexString.idup.toLower;
}

//! @returns true if `given` is `secret`; it takes the same time wherever they differ (a
//!   client timing the answers learns nothing of the secret but, at most, its length)
bool sameSecret(const(char)[] given, const(char)[] secret) pure nothrow @nogc @safe
{
    // Every character of `given` is looked at, whatever came before: no early return
    size_t difference = given.length ^ secret.length;
    foreach (i, c; given)
        difference |= c ^ (secret.length ? secret[i % secret.length] : ~c);
    return difference == 0;
}

@("sameSecret: the same text only")
unittest
{
    assert(sameSecret("0123abcd", "0123abcd"));
    assert(!sameSecret("0123abce", "0123abcd"), "the last character");
    assert(!sameSecret("1123abcd", "0123abcd"), "the first character");
    assert(!sameSecret("0123abc", "0123abcd"), "shorter");
    assert(!sameSecret("0123abcdd", "0123abcd"), "longer");
    assert(!sameSecret("", "0123abcd"), "none");
}

@("secureRandomId: 32 hex digits, another each time")
unittest
{
    import std.algorithm.searching : all, canFind;

    const a = secureRandomId(), b = secureRandomId();
    assert(a.length == 32 && a.all!(c => "0123456789abcdef".canFind(c)), a);
    assert(a != b);
    ubyte[64] bytes;
    secureRandom(bytes[]);
    assert(bytes[].canFind!(x => x != 0));
}
