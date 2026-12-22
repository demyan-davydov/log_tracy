//! The order of the year, the month and the day a date is written in: the setting's names for it and the order the system
//! writes dates in.
module utils.date_order;

enum DateOrder : ubyte
{
    ymd, /// 2026/11/18, without the year 11/18
    dmy, /// 18/11/2026, 18/11
    mdy, /// 11/18/2026, 11/18
}

/// The order of the date pattern `pattern` of a system, of CLDR ("dd.MM.y") or of strftime ("%d.%m.%Y"); false if it names
/// no month or no day
bool dateOrderOfPattern(const(char)[] pattern, out DateOrder order) pure nothrow @nogc @safe
{
    // where each part is first named; max: nowhere
    size_t year = size_t.max, month = size_t.max, day = size_t.max;
    void see(ref size_t part, size_t at)
    {
        if (part == size_t.max)
            part = at;
    }

    const strftime = hasPercent(pattern);
    bool quoted;
    for (size_t i = 0; i < pattern.length; i++)
    {
        char c = pattern[i];
        if (strftime)
        {
            if (c != '%')
                continue;
            do // past the flags and the modifiers
                i++;
            while (i < pattern.length && (pattern[i] == '-' || pattern[i] == '_' || pattern[i] == '0' || pattern[i] == 'E' || pattern[i] == 'O'));
            if (i >= pattern.length)
                break;
            c = pattern[i];
            if (c == 'Y' || c == 'y')
                see(year, i);
            else if (c == 'm' || c == 'b' || c == 'B' || c == 'h')
                see(month, i);
            else if (c == 'd' || c == 'e')
                see(day, i);
            else if (c == 'D') // month/day/year
            {
                order = DateOrder.mdy;
                return true;
            }
            else if (c == 'F') // year-month-day
            {
                order = DateOrder.ymd;
                return true;
            }
            continue;
        }
        if (c == '\'')
            quoted = !quoted;
        else if (quoted)
            continue;
        else if (c == 'y' || c == 'u')
            see(year, i);
        else if (c == 'M' || c == 'L')
            see(month, i);
        else if (c == 'd')
            see(day, i);
    }
    if (month == size_t.max || day == size_t.max)
        return false;
    order = year < month && year < day ? DateOrder.ymd : day < month ? DateOrder.dmy : DateOrder.mdy;
    return true;
}

private bool hasPercent(const(char)[] pattern) pure nothrow @nogc @safe
{
    foreach (c; pattern)
        if (c == '%')
            return true;
    return false;
}

/// The order the system writes its short dates in, of the user's locale; `ymd` if it can't be told
DateOrder systemDateOrder() nothrow @nogc
{
    version (OSX)
    {
        auto locale = CFLocaleCopyCurrent();
        if (locale is null)
            return DateOrder.ymd;
        scope (exit)
            CFRelease(locale);
        auto formatter = CFDateFormatterCreate(null, locale, shortDateStyle, noTimeStyle);
        if (formatter is null)
            return DateOrder.ymd;
        scope (exit)
            CFRelease(formatter);
        char[64] pattern = 0;
        if (!CFStringGetCString(CFDateFormatterGetFormat(formatter), pattern.ptr, pattern.length, utf8Encoding))
            return DateOrder.ymd;
        return fromPattern(pattern.ptr);
    }
    else version (Windows)
    {
        import core.sys.windows.winnls : GetLocaleInfoW, LOCALE_IDATE, LOCALE_USER_DEFAULT;

        enum returnNumber = 0x2000_0000; // LOCALE_RETURN_NUMBER
        uint value;
        if (!GetLocaleInfoW(LOCALE_USER_DEFAULT, LOCALE_IDATE | returnNumber, cast(wchar*)&value, value.sizeof / wchar.sizeof))
            return DateOrder.ymd;
        return value == 0 ? DateOrder.mdy : value == 1 ? DateOrder.dmy : DateOrder.ymd;
    }
    else version (linux)
    {
        // a locale of its own: the process keeps its "C" one
        auto locale = newlocale(timeCategoryMask, "", null);
        if (locale is null)
            return DateOrder.ymd;
        scope (exit)
            freelocale(locale);
        return fromPattern(nl_langinfo_l(dateFormatItem, locale));
    }
    else
        return DateOrder.ymd;
}

private DateOrder fromPattern(const(char)* pattern) nothrow @nogc
{
    import core.stdc.string : strlen;

    DateOrder order;
    return pattern !is null && dateOrderOfPattern(pattern[0 .. strlen(pattern)], order) ? order : DateOrder.ymd;
}

version (OSX) private extern (C) nothrow @nogc
{
    // CoreFoundation (Cocoa links it)
    enum long shortDateStyle = 1, noTimeStyle = 0;
    enum uint utf8Encoding = 0x0800_0100;
    const(void)* CFLocaleCopyCurrent();
    const(void)* CFDateFormatterCreate(const(void)* allocator, const(void)* locale, long dateStyle, long timeStyle);
    const(void)* CFDateFormatterGetFormat(const(void)* formatter);
    ubyte CFStringGetCString(const(void)* text, char* buffer, long size, uint encoding);
    void CFRelease(const(void)* object);
}

version (linux) private extern (C) nothrow @nogc
{
    // of glibc's <locale.h> and <langinfo.h>
    enum int timeCategoryMask = 1 << 2; // LC_TIME_MASK
    enum int dateFormatItem = (2 << 16) | 41; // D_FMT
    void* newlocale(int mask, const(char)* locale, void* base);
    void freelocale(void* locale);
    const(char)* nl_langinfo_l(int item, void* locale);
}

/// The order the setting `setting` ("ymd", "dmy", "mdy") asks for; `system` for any other ("system", "" of old settings)
DateOrder dateOrderOf(const(char)[] setting, DateOrder system) pure nothrow @nogc @safe
{
    return setting == "ymd" ? DateOrder.ymd : setting == "dmy" ? DateOrder.dmy : setting == "mdy" ? DateOrder.mdy : system;
}

@("dateOrderOfPattern: the patterns of CLDR and of strftime, a literal in quotes names no part")
unittest
{
    static DateOrder of(string pattern)
    {
        DateOrder order;
        assert(dateOrderOfPattern(pattern, order), pattern);
        return order;
    }

    assert(of("y-MM-dd") == DateOrder.ymd && of("yyyy/M/d") == DateOrder.ymd);
    assert(of("dd.MM.y") == DateOrder.dmy && of("d/M/yy") == DateOrder.dmy);
    assert(of("M/d/yy") == DateOrder.mdy);
    assert(of("y. M. d.") == DateOrder.ymd && of("d 'de' MMM y") == DateOrder.dmy);
    assert(of("'year' d.M.y") == DateOrder.dmy, "the y of the literal is not the year");
    assert(of("%d.%m.%Y") == DateOrder.dmy && of("%m/%d/%y") == DateOrder.mdy && of("%Y-%m-%d") == DateOrder.ymd);
    assert(of("%D") == DateOrder.mdy && of("%F") == DateOrder.ymd && of("%e %b %Y") == DateOrder.dmy && of("%-d/%-m/%Ey") == DateOrder.dmy);
    DateOrder order;
    assert(!dateOrderOfPattern("", order) && !dateOrderOfPattern("y", order) && !dateOrderOfPattern("%", order));
}

@("dateOrderOf: a name of an order is that order, anything else the system's")
unittest
{
    assert(dateOrderOf("ymd", DateOrder.dmy) == DateOrder.ymd && dateOrderOf("dmy", DateOrder.ymd) == DateOrder.dmy
        && dateOrderOf("mdy", DateOrder.ymd) == DateOrder.mdy);
    assert(dateOrderOf("system", DateOrder.dmy) == DateOrder.dmy && dateOrderOf("", DateOrder.mdy) == DateOrder.mdy);
}

// A smoke check: what it answers is the system's setting
@("systemDateOrder: smoke, it answers on this system")
unittest
{
    systemDateOrder();
}
