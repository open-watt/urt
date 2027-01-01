module urt.string.format;

import urt.conv : parse_int_fast;
import urt.string;
import urt.traits;
import urt.util;

public import urt.mem.temp : tformat, tconcat, tstring;

nothrow @nogc:

debug
{
    // format functions are not re-entrant!
    static bool InFormatFunction = false;
}

alias StringifyFunc = ptrdiff_t delegate(char[] buffer, const(char)[] format, const(FormatArg)[] formatArgs) nothrow @nogc;

struct Format
{
    this(T)(ref const T value, const(char)[] format) pure nothrow @nogc
    {
        fn = get_to_string_func(value);
        fmt = format;
    }

    ptrdiff_t stringify(char[] buffer, const(char)[], const(FormatArg)[]) nothrow @nogc
        => fn(buffer, fmt, null);

    StringifyFunc fn;
    const(char)[] fmt;
}

struct ConcatArg
{
    const(void)* data;
    union
    {
        size_t length;
        typeof(StringifyFunc.funcptr) stringify;
    }
}

enum max_concat_args = size_t.sizeof * 8 - 1;
enum max_format_args = 15;

ptrdiff_t toString(T)(ref const T value, char[] buffer, const(char)[] format = null, const(FormatArg)[] formatArgs = null)
{
    debug InFormatFunction = true;
    ptrdiff_t r = get_to_string_func(value)(buffer, format, formatArgs);
    debug InFormatFunction = false;
    return r;
}

alias formatValue = toString; // TODO: remove me?

void make_concat_arg(T)(ref const T arg, ref ConcatArg result)
{
    static if (is(Unqual!T == char))
    {
        result.data = &arg;
        result.length = 1;
    }
    else static if (is_concat_text!T)
    {
        const(char)[] text = arg[];
        result = ConcatArg(text.ptr, text.length);
    }
    else static if (is(Unqual!T == Format))
    {
        result.data = &arg;
        result.stringify = &Format.stringify;
    }
    else
    {
        StringifyFunc fn = get_to_string_func(arg);
        result.data = fn.ptr;
        result.stringify = fn.funcptr;
    }
}

// The top set bit marks the end. Each lower bit selects a text slice (1) or a stringify callback (0).
enum ConcatArgLayout : size_t
{
    empty = 1,
}

enum concat_mask(Args...) = () {
    static assert(Args.length <= max_concat_args, "Too many concat arguments");
    size_t mask = size_t(1) << Args.length;
    static foreach (i, T; Args)
        static if (is_concat_text!T)
            mask |= size_t(1) << i;
    return mask;
}();

ConcatArgLayout make_concat_args(Args...)(ref const Args args, ConcatArg* result)
{
    pragma(inline, true);

    static foreach (i; 0 .. Args.length)
        make_concat_arg(args[i], result[i]);
    return cast(ConcatArgLayout)concat_mask!Args;
}

char[] concat(Args...)(char[] buffer, auto ref const Args args)
{
    pragma(inline, true);

    static if (Args.length == 0)
        return buffer.ptr[0 .. 0];
    else
    {
        ConcatArg[Args.length] packed = void;
        auto layout = make_concat_args(args, packed.ptr);
        return concat_impl(buffer.ptr, buffer.length, packed.ptr, layout);
    }
}

pragma(inline, false)
char[] concat_impl(char* buffer, size_t capacity, const ConcatArg* args, size_t arg_mask)
{
    size_t length = 0;
    size_t mask = arg_mask;
    const(ConcatArg)* arg = args;
    while (mask > 1)
    {
        if (mask & 1)
            length += arg.length;
        else
        {
            StringifyFunc fn;
            fn.ptr = cast(void*)arg.data;
            fn.funcptr = arg.stringify;
            ptrdiff_t result = fn(null, null, null);
            if (result < 0)
                return null;
            length += result;
        }
        ++arg;
        mask >>= 1;
    }

    if (buffer)
    {
        if (length > capacity)
            return null;
        size_t offset = 0;
        mask = arg_mask;
        arg = args;
        while (mask > 1)
        {
            if (mask & 1)
            {
                buffer[offset .. offset + arg.length] = (cast(const(char)*)arg.data)[0 .. arg.length];
                offset += arg.length;
            }
            else
            {
                StringifyFunc fn;
                fn.ptr = cast(void*)arg.data;
                fn.funcptr = arg.stringify;
                ptrdiff_t result = fn(buffer[offset .. capacity], null, null);
                if (result < 0)
                    return null;
                offset += result;
            }
            ++arg;
            mask >>= 1;
        }
    }
    return buffer[0 .. length];
}

char[] format(Args...)(char[] buffer, const(char)[] fmt, auto ref Args args)
{
    FormatArg[Args.length] packed = void;
    make_format_args(args, packed.ptr);
    return format_packed(buffer, fmt, expand_format_args(packed.ptr, format_layout!Args));
}

struct FormatArg
{
    private this(T)(ref T value) pure nothrow @nogc
    {
        getString = get_to_string_func(value);
        _int_kind = int_kind!T;
    }

    StringifyFunc getString;

    ptrdiff_t getLength(const(char)[] format, const(FormatArg)[] args) const nothrow @nogc
        => getString(null, format, args);

    bool canInt() const pure nothrow @nogc
        => _int_kind != IntKind.none;

    ptrdiff_t getInt() const pure nothrow @nogc
    {
        debug assert(int_fits());
        static if (size_t.sizeof < 8)
        {
            if (_int_kind >= IntKind.signed_wide)
                return cast(ptrdiff_t)*cast(const(long)*)getString.ptr;
        }
        return cast(ptrdiff_t)getString.ptr;
    }

private:
    IntKind _int_kind;

    bool int_fits() const pure nothrow @nogc
    {
        static if (size_t.sizeof < 8)
        {
            if (_int_kind == IntKind.signed_wide)
                return *cast(const(long)*)getString.ptr <= ptrdiff_t.max;
            if (_int_kind == IntKind.unsigned_wide)
                return *cast(const(ulong)*)getString.ptr <= ptrdiff_t.max;
        }
        return _int_kind != IntKind.unsigned_word || cast(size_t)getString.ptr <= ptrdiff_t.max;
    }
}

// Two bits per argument hold its FormatArgKind. The top set bit marks the end.
enum FormatArgLayout : uint
{
    empty = 1,
}

enum format_layout(Args...) = () {
    static assert(Args.length <= max_format_args, "Too many format arguments");
    uint layout = 1u << (Args.length * 2);
    static foreach (i, Arg; Args)
        layout |= uint(format_arg_kind!Arg) << (i * 2);
    return cast(FormatArgLayout)layout;
}();

// Integers and text store one word here. expand_format_args completes them in shared code.
void make_format_args(Args...)(ref Args args, FormatArg* result)
{
    pragma(inline, true);

    static foreach (i, Arg; Args)
    {
        static if (format_arg_kind!Arg == FormatArgKind.text)
            result[i].getString.ptr = cast(void*)&args[i];
        else static if (format_arg_kind!Arg == FormatArgKind.signed_int)
            result[i].getString.ptr = cast(void*)cast(ptrdiff_t)args[i];
        else static if (format_arg_kind!Arg == FormatArgKind.unsigned_int)
            result[i].getString.ptr = cast(void*)cast(size_t)args[i];
        else
            result[i] = FormatArg(args[i]);
    }
}

package(urt):

const(FormatArg)[] expand_format_args(FormatArg* args, FormatArgLayout layout)
{
    size_t count = 0;
    for (uint kinds = layout; kinds > 1; kinds >>= 2, ++count)
    {
        FormatArg* arg = args + count;
        FormatArgKind kind = cast(FormatArgKind)(kinds & 3);
        if (kind == FormatArgKind.complete)
            continue;
        if (kind == FormatArgKind.text)
        {
            arg._int_kind = IntKind.none;
            arg.getString.funcptr = &DefFormat!(char[]).toString;
        }
        else if (kind == FormatArgKind.signed_int)
        {
            arg._int_kind = IntKind.signed_word;
            arg.getString.funcptr = &DefFormat!ptrdiff_t.toString;
        }
        else
        {
            arg._int_kind = IntKind.unsigned_word;
            arg.getString.funcptr = &DefFormat!size_t.toString;
        }
    }
    return args[0 .. count];
}

// The low half is the concat layout. The upper half marks signed integer arguments.
enum ConcatWordLayout : size_t
{
    unsupported = 0,
}

enum concat_word_layout(Args...) = () {
    static if (Args.length < 2 || Args.length >= concat_word_layout_bits)
        return ConcatWordLayout.unsupported;
    else
    {
        size_t layout = size_t(1) << Args.length;
        static foreach (i, Arg; Args)
        {
            static if (concat_word_kind!Arg == ConcatWordKind.other)
                return ConcatWordLayout.unsupported;
            else static if (concat_word_kind!Arg == ConcatWordKind.text)
                layout |= size_t(1) << i;
            else static if (concat_word_kind!Arg == ConcatWordKind.signed_int)
                layout |= size_t(1) << (i + concat_word_layout_bits);
        }
        return cast(ConcatWordLayout)layout;
    }
}();

void make_concat_word_args(Args...)(ref const Args args, ConcatArg* result)
{
    static assert(concat_word_layout!Args != ConcatWordLayout.unsupported);
    static foreach (i, Arg; Args)
    {
        static if (concat_word_kind!Arg == ConcatWordKind.text)
            result[i].data = &args[i];
        else static if (concat_word_kind!Arg == ConcatWordKind.signed_int)
            result[i].data = cast(void*)cast(ptrdiff_t)args[i];
        else
            result[i].data = cast(void*)cast(size_t)args[i];
    }
}

ConcatArgLayout expand_concat_word_args(ConcatArg* args, ConcatWordLayout layout)
{
    size_t mask = cast(size_t)layout & ((size_t(1) << concat_word_layout_bits) - 1);
    size_t signed_words = cast(size_t)layout >> concat_word_layout_bits;
    for (size_t kinds = mask; kinds > 1; kinds >>= 1, signed_words >>= 1, ++args)
    {
        if (kinds & 1)
        {
            const(char)[] text = *cast(const(char[])*)args.data;
            args.data = text.ptr;
            args.length = text.length;
        }
        else
            args.stringify = signed_words & 1 ? &DefFormat!ptrdiff_t.toString : &DefFormat!size_t.toString;
    }
    return cast(ConcatArgLayout)mask;
}

char[] format_packed(char[] buffer, const(char)[] fmt, const(FormatArg)[] args)
{
    debug InFormatFunction = true;
    char[] r = formatImpl(buffer, fmt, args);
    debug InFormatFunction = false;
    return r;
}

enum has_custom_stringifier(T) = to_string_overload_index!T >= 0;


private:

enum FormatArgKind : ubyte
{
    complete,
    text,
    signed_int,
    unsigned_int,
}

template format_arg_kind(T)
{
    static if (concat_word_kind!T == ConcatWordKind.text)
        enum format_arg_kind = FormatArgKind.text;
    else static if (concat_word_kind!T == ConcatWordKind.signed_int)
        enum format_arg_kind = FormatArgKind.signed_int;
    else static if (concat_word_kind!T == ConcatWordKind.unsigned_int)
        enum format_arg_kind = FormatArgKind.unsigned_int;
    else
        enum format_arg_kind = FormatArgKind.complete;
}

enum IntKind : ubyte
{
    none,
    signed_word,
    unsigned_word,
    signed_wide,
    unsigned_wide,
}

template int_kind(T)
{
    static if (is_signed_int!T)
        enum int_kind = T.sizeof > size_t.sizeof ? IntKind.signed_wide : IntKind.signed_word;
    else static if (is_unsigned_int!T || is(T == bool))
        enum int_kind = T.sizeof > size_t.sizeof ? IntKind.unsigned_wide : IntKind.unsigned_word;
    else
        enum int_kind = IntKind.none;
}

enum concat_word_layout_bits = size_t.sizeof * 4;

enum ConcatWordKind
{
    text,
    signed_int,
    unsigned_int,
    other,
}

template concat_word_kind(T)
{
    static if (is(Unqual!T == E[], E) && is(T : const(char)[]))
        enum concat_word_kind = ConcatWordKind.text;
    else static if (is_signed_int!T && T.sizeof <= size_t.sizeof)
        enum concat_word_kind = ConcatWordKind.signed_int;
    else static if (is_unsigned_int!T && T.sizeof <= size_t.sizeof)
        enum concat_word_kind = ConcatWordKind.unsigned_int;
    else
        enum concat_word_kind = ConcatWordKind.other;
}

enum is_concat_text(T) = is(Unqual!T == char) || is(T : const(char)[]) ||
    is(T == E[N], E, size_t N) && is(Unqual!E == char) || is(Unqual!T == String) ||
    is(Unqual!T == MutableString!N, size_t N) || is(Unqual!T == Array!(char, N), size_t N);

import urt.array;

alias StringifyFuncReduced = ptrdiff_t delegate(char[] buffer, const(char)[] format) nothrow @nogc;
alias StringifyFuncReduced2 = ptrdiff_t delegate(char[] buffer) nothrow @nogc;

template to_string_overload_index(T)
{
    static if (!is(T == Unqual!T)) // minimise redundant instantiations
        enum to_string_overload_index = to_string_overload_index!(Unqual!T);
    else
        enum to_string_overload_index = () {
            static if (__traits(hasMember, T, "toString"))
            {
                // multiple passes so that we correctly preference the overload with more arguments...
                static foreach (i, overload; __traits(getOverloads, T, "toString", true))
                {
                    static if (is(typeof(&overload) : typeof(StringifyFunc.funcptr)))
                        return i;
                    else static if (is(typeof(&overload!()) : typeof(StringifyFunc.funcptr)))
                        return i;
                }
                static foreach (i, overload; __traits(getOverloads, T, "toString", true))
                {
                    static if (is(typeof(&overload) : typeof(StringifyFuncReduced.funcptr)))
                        return i;
                    else static if (is(typeof(&overload!()) : typeof(StringifyFuncReduced.funcptr)))
                        return i;
                }
                static foreach (i, overload; __traits(getOverloads, T, "toString", true))
                {
                    static if (is(typeof(&overload) : typeof(StringifyFuncReduced2.funcptr)))
                        return i;
                    else static if (is(typeof(&overload!()) : typeof(StringifyFuncReduced2.funcptr)))
                        return i;
                }
            }
            return -1;
        }();
}

StringifyFunc get_to_string_func(T)(ref T value)
{
    enum overload_index = to_string_overload_index!T;

    static if (overload_index >= 0)
    {
        alias overload = __traits(getOverloads, T, "toString", true)[overload_index];
        static if (__traits(isTemplate, overload))
            alias to_string = overload!();
        else
            alias to_string = overload;

        // TODO: we can't alias the __traits(child) expression, so we need to repeat it everywhere!

        alias method_type = typeof(&__traits(child, value, to_string));

        static if (is(method_type : StringifyFunc))
            return &__traits(child, value, to_string);

        else static if (is(method_type : StringifyFuncReduced) || is(method_type : StringifyFuncReduced2))
        {
            StringifyFunc d;
            static if (is(T == struct))
                d.ptr = &value;
            else
                d.ptr = cast(void*)value;
            static if (is(method_type : StringifyFuncReduced))
                d.funcptr = &ToStringShim.shim1!T;
            else
                d.funcptr = &ToStringShim.shim2!T;
            return d;
        }

        // TODO: do we want to support toString variants with sink instead of buffer?

        return null;
    }
    else static if (is_unsigned_int!T && T.sizeof <= size_t.sizeof)
    {
        StringifyFunc fn;
        fn.ptr = cast(void*)size_t(value);
        fn.funcptr = &DefFormat!size_t.toString;
        return fn;
    }
    else static if (is_signed_int!T && T.sizeof <= size_t.sizeof)
    {
        StringifyFunc fn;
        fn.ptr = cast(void*)cast(size_t)ptrdiff_t(value);
        fn.funcptr = &DefFormat!ptrdiff_t.toString;
        return fn;
    }
    else static if (is_some_char!T)
    {
        StringifyFunc fn;
        fn.ptr = cast(void*)cast(size_t)dchar(value);
        fn.funcptr = &DefFormat!dchar.toString;
        return fn;
    }
    else static if (T.sizeof <= size_t.sizeof)
    {
        StringifyFunc fn;
        *cast(Unqual!T*)&fn.ptr = value;
        fn.funcptr = &DefFormat!T.toString;
        return fn;
    }
    else
        return &(cast(DefFormat!T*)&value).toString;
}

struct ToStringShim
{
    ptrdiff_t shim1(T)(char[] buffer, const(char)[] format, const(FormatArg)[])
    {
        static if (is(T == struct))
            ref T _this = *cast(T*)&this;
        else
            T _this = cast(T)cast(void*)&this;
        return _this.toString(buffer, format);
    }
    ptrdiff_t shim2(T)(char[] buffer, const(char)[], const(FormatArg)[])
    {
        static if (is(T == struct))
            ref T _this = *cast(T*)&this;
        else
            T _this = cast(T)cast(void*)&this;
        return _this.toString(buffer);
    }
}

ptrdiff_t defToString(T)(ref const(T) value, char[] buffer, const(char)[] format, const(FormatArg)[] formatArgs) nothrow @nogc
    => get_to_string_func(value)(buffer, format, formatArgs);

template DefFormat(T)
{
    static if (is(T == const U, U) || is(T == immutable U, U))
        alias DefFormat = DefFormat!U;
    else static if (is(T == const(U)[], U) || is(T == immutable(U)[], U))
        alias DefFormat = DefFormat!(U[]);
    else struct DefFormat
    {
        static assert(!is(T == const), "How did this slip through?");

        static if (T.sizeof > size_t.sizeof)
            const T value;

        ptrdiff_t toString(char[] buffer, const(char)[] format, const(FormatArg)[] formatArgs) const nothrow @nogc
        {
            static if (T.sizeof <= size_t.sizeof)
            {
                size_t bits = cast(size_t)cast(void*)&this;
                // value laundered via 'this', which the optimiser assumes to be non-null; this in-register barrier interrupts the assumption
                version (DigitalMars) {}
                else asm pure nothrow @nogc { "" : "=r" (bits) : "0" (bits); }
                ref T value = *cast(T*)&bits;
            }

            static if (is(T == U[N], U, size_t N))
                return defToString!(U[])(value[], buffer, format, formatArgs);
            else static if (is(typeof(value.toString()) : const(char)[]))
                return defToString!(char[])(cast(char[])value.toString(), buffer, format, formatArgs);
            else static if (is(T == typeof(null)))
            {
                if (!buffer.ptr)
                    return 4;
                if (buffer.length < 4)
                    return -1;
                buffer[0 .. 4] = "null";
                return 4;
            }
            else static if (is(T == bool))
            {
                size_t len = value ? 4 : 5;
                if (!buffer.ptr)
                    return len;
                if (buffer.length < len)
                    return -1;
                buffer[0 .. len] = value ? "true" : "false";
                return len;
            }
            else static if (is(T == char) || is(T == wchar) || is(T == dchar))
            {
                if (is(T == char) || value <= 0x7F)
                {
                    if (buffer.ptr)
                    {
                        if (buffer.length < 1)
                            return -1;
                        buffer[0] = cast(char)value;
                    }
                    return 1;
                }
                else if (value <= 0x7FF)
                {
                    if (buffer.ptr)
                    {
                        if (buffer.length < 2)
                            return -1;
                        buffer[0] = cast(char)(0xC0 | (value >> 6));
                        buffer[1] = cast(char)(0x80 | (value & 0x3F));
                    }
                    return 2;
                }
                else if (value <= 0xFFFF)
                {
                    if (buffer.ptr)
                    {
                        if (buffer.length < 3)
                            return -1;
                        buffer[0] = cast(char)(0xE0 | (value >> 12));
                        buffer[1] = cast(char)(0x80 | ((value >> 6) & 0x3F));
                        buffer[2] = cast(char)(0x80 | (value & 0x3F));
                    }
                    return 3;
                }
                else if (value <= 0x10FFFF)
                {
                    if (buffer.ptr)
                    {
                        if (buffer.length < 4)
                            return -1;
                        buffer[0] = cast(char)(0xF0 | (value >> 18));
                        buffer[1] = cast(char)(0x80 | ((value >> 12) & 0x3F));
                        buffer[2] = cast(char)(0x80 | ((value >> 6) & 0x3F));
                        buffer[3] = cast(char)(0x80 | (value & 0x3F));
                    }
                    return 4;
                }
                else
                {
                    assert(false, "Invalid code point");
                    return 0;
                }
            }
            else static if (is(T == double) || is(T == float))
            {
                import urt.conv : format_float, format_int;

                char[16] tmp = void;
                if (format.length && format[0] == '*')
                {
                    bool success;
                    size_t arg = format[1..$].parse_int_fast(success);
                    if (!success || !formatArgs[arg].canInt)
                        return -2;
                    size_t width = formatArgs[arg].getInt;
                    size_t len = width.format_int(tmp);
                    format = tmp[0..len];
                }
                return format_float(value, buffer, format);
            }
            else static if (is(T == ulong) || is(T == long))
            {
                return format_int(value, is(T == long), buffer, format, formatArgs);
            }
            else static if (is(T == ubyte) || is(T == ushort) || is(T == uint))
            {
                return defToString(ulong(value), buffer, format, formatArgs);
            }
            else static if (is(T == byte) || is(T == short) || is(T == int))
            {
                return defToString(long(value), buffer, format, formatArgs);
            }
            else static if (is(T == const(char)*))
            {
                const char[] t = value[0 .. value.strlen];
                return t.defToString(buffer, format, formatArgs);
            }
            else static if (is(T : const(U)*, U))
            {
                static assert(size_t.sizeof == 4 || size_t.sizeof == 8);
                enum ptr_fmt = size_t.sizeof == 4 ? "08X" : "016X";
                size_t p = cast(size_t)value;
                return p.defToString(buffer, ptr_fmt, null);
            }
            else static if (is(T == char[]))
            {
                bool leftJustify = false;
                bool varLen = false;
                ptrdiff_t width = value.length;
                if (format.length && format[0] == '-')
                {
                    leftJustify = true;
                    format.popFront;
                }
                if (format.length && format[0] == '*')
                {
                    varLen = true;
                    format.popFront;
                }
                if (varLen && (!format.length || !format[0].is_numeric))
                    return -2;
                if (format.length && format[0].is_numeric)
                {
                    bool success;
                    width = format.parse_int_fast(success);
                    if (varLen)
                    {
                        if (width < 0 || !formatArgs[width].canInt)
                            return -2;
                        width = formatArgs[width].getInt;
                    }
                    if (width < value.length)
                        width = value.length;
                }

                if (!buffer.ptr)
                    return width;
                if (buffer.length < width)
                    return -1;

                // TODO: accept padd string in the formatSpec?

                size_t padding = width - value.length;
                size_t pad = 0, len = 0;
                if (!leftJustify && padding > 0)
                {
                    pad = buffer.length < padding ? buffer.length : padding;
                    buffer[0 .. pad] = ' ';
                    buffer.takeFront(pad);
                }
                len = buffer.length < value.length ? buffer.length : value.length;
                buffer[0 .. len] = value[0 .. len];
                if (padding > 0 && leftJustify)
                {
                    buffer.takeFront(len);
                    pad = buffer.length < padding ? buffer.length : padding;
                    buffer[0 .. pad] = ' ';
                }
                return pad + len;
            }
//            else static if (is(T == wchar[]))
//            {
//            }
//            else static if (is (T == U[], U : dchar))
//            {
//                // TODO: UTF ENCODE...
//            }
            else static if (is(T == void[]))
            {
                if (!value.length)
                    return 0;

                int grp1 = 1, grp2 = 0;
                if (format.length && format[0].is_numeric)
                {
                    bool success;
                    grp1 = cast(int)format.parse_int_fast(success);
                    if (success && format.length > 0 && format[0] == ':' &&
                                   format.length > 1 && format[1].is_numeric)
                    {
                        format.popFront();
                        grp2 = cast(int)format.parse_int_fast(success);
                    }
                    if (!success)
                        return -2;
                }

                if (!buffer.ptr)
                {
                    size_t len = value.length*2;
                    if (grp1)
                        len += (value.length-1) / grp1;
                    return len;
                }

                char[] hex = toHexString(cast(ubyte[])value, buffer, grp1, grp2);
                if (!hex.ptr)
                    return -1;
                return hex.length;
            }
            else static if (is(T : const U[], U))
            {
                // arrays of other stuff
                size_t len = 1;
                if (buffer.ptr)
                {
                    if (buffer.length < 1)
                        return -1;
                    buffer[0] = '[';
                }

                for (size_t i = 0; i < value.length; ++i)
                {
                    if (i > 0)
                    {
                        if (buffer.ptr)
                        {
                            if (len == buffer.length)
                                return -1;
                            buffer[len] = ',';
                        }
                        ++len;
                    }

                    FormatArg arg = FormatArg(value[i]);
                    if (buffer.ptr)
                    {
                        ptrdiff_t argLen = arg.getString(buffer.ptr[len .. buffer.length], format, formatArgs);
                        if (argLen < 0)
                            return argLen;
                        len += argLen;
                    }
                    else
                        len += arg.getLength(format, formatArgs);
                }

                if (buffer.ptr)
                {
                    if (len == buffer.length)
                        return -1;
                    buffer[len] = ']';
                }
                return ++len;
            }
            else static if (is(T B == enum))
            {
                import urt.conv : format_int;
                import urt.meta.enuminfo : enum_key_from_value;

                const(char)[] key = enum_key_from_value!T(value);

                // TODO: should probably return FQN ???
                if (key)
                {
                    size_t len = T.stringof.length + 1 + key.length;
                    if (buffer.ptr)
                    {
                        if (buffer.length < len)
                            return -1;
                        buffer[0 .. T.stringof.length] = T.stringof;
                        buffer[T.stringof.length] = '.';
                        buffer[T.stringof.length + 1 .. len] = key[];
                    }
                    return len;
                }

                char[24] val = void;
                ptrdiff_t len = format_int(long(value), val[]);
                if (len <= 0)
                    return len;
                size_t total_len = T.stringof.length + 2 + len;
                if (!buffer.ptr)
                    return total_len;
                if (buffer.length < total_len)
                    return -1;
                buffer[0 .. T.stringof.length] = T.stringof;
                buffer[T.stringof.length] = '(';
                buffer[T.stringof.length + 1 .. total_len - 1] = val[0 .. len];
                buffer[total_len - 1] = ')';
                return total_len;
            }
            else static if (is(T == class))
            {
                return value.toString(buffer, format, formatArgs);
            }
            else static if (is(T == struct))
            {
                static assert(!__traits(hasMember, T, "toString"), "Struct with custom toString not properly selected!");

                // general structs
                if (buffer.ptr)
                {
                    if (buffer.length < T.stringof.length + 2)
                        return -1;
                    buffer[0 .. T.stringof.length] = T.stringof;
                    buffer[T.stringof.length] = '(';
                }

                size_t len = T.stringof.length + 1;
                static foreach (i; 0 .. value.tupleof.length)
                {{
                    static if (i > 0)
                    {
                        if (buffer.ptr)
                        {
                            if (len + 2 > buffer.length)
                                return -1;
                            buffer[len .. len + 2] = ", ";
                        }
                        len += 2;
                    }

                    FormatArg arg = FormatArg(value.tupleof[i]);
                    if (buffer.ptr)
                    {
                        ptrdiff_t argLen = arg.getString(buffer.ptr[len .. buffer.length], null, null);
                        if (argLen < 0)
                            return argLen;
                        len += argLen;
                    }
                    else
                        len += arg.getLength(null, null);

                }}

                if (buffer.ptr)
                {
                    if (len == buffer.length)
                        return -1;
                    buffer[len] = ')';
                }
                return ++len;
            }
            else static if (is(T == function))
            {
                assert(false, "TODO");
                return 0;
            }
            else static if (is(T == delegate))
            {
                assert(false, "TODO");
                return 0;
            }
            else
                static assert(false, "Not implemented for type: ", T.stringof);
        }
    }
}

ptrdiff_t format_int(ulong value, bool signed, char[] buffer, const(char)[] format, const(FormatArg)[] formatArgs)
{
    import urt.conv : format_int, format_uint;

    // TODO: what formats are interesting for ints?

    bool show_sign = false;
    bool leadingZeroes = false;
    bool to_lower = false;
    bool varLen = false;
    ptrdiff_t padding = 0;
    uint base = 10;

    if (signed && format.length && format[0] == '+')
    {
        show_sign = true;
        format.popFront;
    }
    if (format.length && format[0] == '0')
    {
        leadingZeroes = true;
        format.popFront;
    }
    if (format.length && format[0] == '*')
    {
        varLen = true;
        format.popFront;
    }
    if (format.length && format[0].is_numeric)
    {
        bool success;
        padding = format.parse_int_fast(success);
        if (varLen)
        {
            if (padding < 0 || !formatArgs[padding].canInt)
                return -2;
            padding = formatArgs[padding].getInt;
        }
    }
    if (format.length)
    {
        char b = format[0] | 0x20;
        if (b == 'x')
        {
            base = 16;
            to_lower = format[0] == 'x' && buffer.ptr;
        }
        else if (b == 'b')
            base = 2;
        else if (b == 'o')
            base = 8;
        else if (b == 'd')
            base = 10;
        format.popFront;
    }

    ptrdiff_t len;
    if (signed)
        len = format_int(cast(ptrdiff_t)value, buffer, base, cast(uint)padding, leadingZeroes ? '0' : ' ', show_sign);
    else
        len = format_uint(value, buffer, base, cast(uint)padding, leadingZeroes ? '0' : ' ');

    if (to_lower && len > 0)
    {
        for (size_t i = 0; i < len; ++i)
            if (cast(uint)(buffer.ptr[i] - 'A') < 26)
                buffer.ptr[i] |= 0x20;
    }

    return len;
}

char[] formatImpl(char[] buffer, const(char)[] format, const(FormatArg)[] args) nothrow @nogc
{
    char *pBuffer = buffer.ptr;
    size_t length = 0;

    while (format.length > 0)
    {
        if (format[0] == '\\')
        {
            if (format.length == 1)
                break;
            format.popFront;
            goto write_char;
        }
        else if (format[0] == '{')
        {
            ptrdiff_t len = parseFormat(format, buffer, args);
            if (len < 0)
            {
                assert(len == -1, "Bad format string!");
                return null;
            }
            length += len;
        }
//        else if (0) // TODO: handle ANSI codes for colour and shiz...?
//        {
//        }
        else
        {
        write_char:
            char c = format.popFront;
            if (buffer.ptr)
            {
                if (buffer.length == 0)
                    return null;
                buffer.popFront = c;
            }
            ++length;
        }
    }
    return pBuffer[0..length];
}

ptrdiff_t parseFormat(ref const(char)[] format, ref char[] buffer, const(FormatArg)[] args) nothrow @nogc
{
    if (format.popFront != '{')
    {
        assert(false, "Not a format string!");
        return -2;
    }

    format = format.trimFront;
    if (format.length == 0)
        return -2;

    // check for indirection
    const(char)[] immediate = null;
    bool bIndirect = false;
    ptrdiff_t arg = 0;
    if (format[0] == '\'')
    {
        format.popFront;
        const(char)* pFormat = format.ptr;
        while (format.length && format[0] != '\'')
            format.popFront;
        if (!format.length)
            return -2;
        immediate = pFormat[0 .. format.ptr - pFormat];
        format.popFront;
    }
    else
    {
        if (format[0] == '@')
        {
            bIndirect = true;
            format.popFront;
        }
        bool varRef = false;
        if (format[0] == '*')
        {
            varRef = true;
            format.popFront;
        }

        // get the arg index
        bool success;
        arg = format.parse_int_fast(success);
        if (!success)
        {
            assert(false, "Invalid format string: Number expected!");
            return -2;
        }
        if (arg < 0)
            arg = args.length + arg;
        if (varRef)
        {
            if (arg < 0 || arg >= args.length || !args[arg].canInt)
                return -2;
            arg = args[arg].getInt;
        }
        if (arg < 0 || arg >= args.length)
        {
            assert(false, "Invalid arg index!");
            return -2;
        }
    }

    format = format.trimFront;
    if (format.length == 0)
        return -2;

    // get the format string (if present)
    const(char)[] formatSpec;
    if (format[0] == ',')
    {
        format.popFront;
        const(char)* pFormat = format.ptr;
        while (format.length && format[0] != '}')
            format.popFront;
        if (!format.length)
            return -2;
        formatSpec = pFormat[0 .. format.ptr - pFormat];
        formatSpec = formatSpec.trim;
    }

    // expect terminating '}'
    if (format.popFront() != '}')
    {
        assert(false, "Invalid format string!");
        return -2;
    }

    // check for universal format strings
    char[64] indirectFormatSpec = void;
    if (formatSpec.length)
    {
        // indrect formatting allows to take the format string from another parameter
        while (formatSpec.length && (formatSpec[0] == '?' || formatSpec[0] == '!' || formatSpec[0] == '@'))
        {
            char token = formatSpec.popFront();

//            bool varRef = false;
//            if (formatSpec.length && formatSpec[0] == '*')
//            {
//                varRef = true;
//                formatSpec.popFront();
//            }

            bool success;
            ptrdiff_t index = formatSpec.parse_int_fast(success);
//            if (varRef)
//            {
//                if (arg < 0 || !args[arg].canInt)
//                    return -2;
//                arg = args[arg].getInt;
//            }
            if (!success)
            {
                assert(false, "Invalid format string: Number expected!");
                return -2;
            }

            if (token == '?' || token == '!')
            {
                if (!args[index].canInt)
                {
                    assert(false, "Argument can not be interpreted as an integer!");
                    return -2;
                }
                ptrdiff_t condition = args[index].getInt;
                if ((token == '?' && !condition) || (token == '!' && condition))
                    return 0;
            }
            else if (token == '@')
            {
                size_t formatLen = args[index].getLength(null, null);
                // TODO: we should use a growable buffer, but for now, just assume it's short
                assert(formatLen <= indirectFormatSpec.sizeof);
//                indirectFormatSpec.reserve(formatLen);
                args[index].getString(indirectFormatSpec, null, null);
                formatSpec = indirectFormatSpec[0 .. formatLen];
            }
        }
    }

    ptrdiff_t len;
    if (immediate.ptr)
    {
        len = immediate.defToString(buffer, formatSpec, args);
    }
    else if (bIndirect)
    {
        // TODO: i think this is incorrect... i don't think the indirect format should be supplied formatSpec...
        //       i think the string should be fetched raw, and then the formatSpec applied to the resolved text?

        // interpret the arg as an indirect format string
        // TODO: make growable?
        char[128] indirectFormat = void;
//        MutableString128 indirectFormat(Reserve, bytes);
        ptrdiff_t bytes = args[arg].getString(indirectFormat[], formatSpec, args);
        if (bytes < 0)
            return -2;
        char[] t = formatImpl(buffer, indirectFormat.ptr[0 .. bytes], args);
        if (!t.ptr)
            return -1;
        len = t.length;
    }
    else
    {
        // append the arg
        len = args[arg].getString(buffer, formatSpec, args);
    }

    if (buffer.ptr && len >= 0)
        buffer = buffer.ptr[len .. buffer.length];
    return len;
}



unittest
{
    char[1024] tmp;

    char[] r = concat(tmp, "value=", 10, '!');
    assert(r == "value=10!");

    int value = 10;
    r = concat(tmp, "value=", Format(value, "04"), '!');
    assert(r == "value=0010!");
    assert(concat(tmp[0 .. 4], "value=", 10) is null);

    MutableString!0 text = MutableString!0("value");
    r = concat(tmp, text, '=', 10);
    assert(r == "value=10");

    r = format(tmp, "hello");
    assert(r == "hello");

    r = format(tmp, "hello {0}", null);
    assert(r == "hello null");

    r = format(tmp, "{0} {1}", true, false);
    assert(r == "true false");

    r = format(tmp, "{0} {1} {2,04} {3,04} {4,4} {5,+X} {6,+x}", 10, -10, 10, -10, -10, 10, -10);
    assert(r == "10 -10 0010 -010  -10 +A -a");// TODO!!!

    r = format(tmp, "{'?',?0}{'!',!0}", true);
    assert(r == "?");
    r = format(tmp, "{'?',?0}{'!',!0}", false);
    assert(r == "!");

    r = format(tmp, "{0}", cast(void*)0xDEADBEEF);
    static if (size_t.sizeof == 4)
        assert(r == "DEADBEEF");
    else
        assert(r == "00000000DEADBEEF");

    const char *pName = "manu";
    int[3] arr = [ 1, 2, 30 ];
    r = format(tmp, "{1}, {'?',?7}{'!',!7}, {@6} {3}", "hello ", pName, 10, arr, "-*5", 10, "<{0,@4}>", false);
    assert(r == "manu, !, <hello     > [1,2,30]");

    r = format(tmp, "{0}", cast(void[])arr);
    version (LittleEndian)
        assert(r == "01 00 00 00 02 00 00 00 1E 00 00 00");
    else
        assert(r == "00 00 00 01 00 00 00 02 00 00 00 1E");

    r = format(tmp, "{0} {1} {2} {3}", byte.min, short.min, int.min, -5L);
    assert(r == "-128 -32768 -2147483648 -5");
    r = format(tmp, "{0} {1} {2} {3}", ubyte.max, ushort.max, uint.max, ulong.max);
    assert(r == "255 65535 4294967295 18446744073709551615");
    r = format(tmp, "{0,x} {1,X} {2,04x} {3,b} {4,o}", ubyte(0xAB), ushort(0xBEEF), ubyte(0xC), ubyte(5), ushort(8));
    assert(r == "ab BEEF 000c 101 10");
    r = format(tmp, "{0,x} {1,X} {2,5} {3,05} {4,+}", byte(-1), short(-10), byte(-7), short(-7), byte(7));
    assert(r == "-1 -A    -7 -0007 +7");
    r = format(tmp, "{0} {1} {2} {3}", 'c', wchar('w'), dchar('d'), true);
    assert(r == "c w d true");

    enum Small : byte { low = -1, high = 1 }
    r = format(tmp, "{0} {1} {2}", Small.low, Small.high, cast(Small)5);
    assert(r == "Small.low Small.high Small(5)");

    r = format(tmp, "{0,*1}|{0,*2}|{0,*3}|{0,*4}|{0,*5}", 42, byte(3), ubyte(4), short(5), ushort(6), 7L);
    assert(r == " 42|  42|   42|    42|     42");
    r = format(tmp, "{0,*1}|{0,-*2}", "ab", ubyte(4), 5UL);
    assert(r == "  ab|ab   ");
    r = format(tmp, "{*0} {'n',?4}{'z',!5}{'w',?6}", ubyte(2), "one", "two", "three", byte(-1), ushort(0), 1L);
    assert(r == "two nzw");

    size_t largest = ptrdiff_t.max;
    size_t too_large = largest + 1;
    ulong wide_too_large = ulong.max;
    long wide_negative = -1;
    FormatArg[4] packed = void;
    make_format_args(largest, too_large, wide_too_large, wide_negative, packed.ptr);
    auto params = expand_format_args(packed.ptr, format_layout!(size_t, size_t, ulong, long));
    assert(params[0].int_fits && !params[1].int_fits && !params[2].int_fits && params[3].int_fits);
    assert(params[0].getInt == ptrdiff_t.max && params[3].getInt == -1);

    const ubyte const_byte = 200;
    immutable short immutable_short = -200;
    const(char[]) const_text = "text";
    r = format(tmp, "{0} {1} {2}", const_byte, immutable_short, const_text);
    assert(r == "200 -200 text");
    assert(tformat("{0} {1}", const_byte, immutable_short) == "200 -200");

    r = format(tmp, "{0}{1}{2}{3}{4}{5}{6}{7}{8}{9}{10}{11}{12}{13,*14}", 0, 1, 2, 3, 4, 5, 6, 7, "a", 'b', true, ubyte(11), byte(-12), "c", 3);
    assert(r == "01234567abtrue11-12  c");

    ubyte[3] bytes = [ 1, 20, 255 ];
    r = format(tmp, "{0} {1}", bytes, bytes[1 .. $]);
    assert(r == "[1,20,255] [20,255]");
}

template EnumKeyIsDuplicate(Enum, size_t item)
{
    alias Elements = __traits(allMembers, Enum);
    enum Key = __traits(getMember, Enum, Elements[item]);
    alias Exists = void;
    static foreach (i; 0 .. item)
        static if (Key == __traits(getMember, Enum, Elements[i]))
            Exists = int;
    enum EnumKeyIsDuplicate = is(Exists == int);
}
