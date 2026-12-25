module urt.format.json;

import urt.array;
import urt.conv;
import urt.format.chunk;
import urt.lifetime;
import urt.kvp;
import urt.si.unit;
import urt.string;
import urt.string.format;
import urt.string.uni : uni_convert;

public import urt.variant;

nothrow @nogc:


enum max_json_depth = 64;

enum JsonEvent : ubyte
{
    none,
    begin_object,
    end_object,
    begin_array,
    end_array,
    key,
    text,
    number,
    boolean,
    null_,
    eof,
    error,
}

alias JsonReader = JsonTokenizer!WholeInput;
alias JsonStreamReader = JsonTokenizer!ChunkInput;

// Pull tokenizer over a complete document, or one fed in chunks. Keys, strings and numbers are slices
// valid until the next event; strings are raw (still escaped) and decode with decode_json_string or
// JsonText.
//
// JsonStreamReader returns none when it needs another chunk. It delivers a string as it arrives:
// partial() says that more of the same key or text follows, and no fragment splits an escape.
//
// Reaching eof proves the structure: balanced containers, separators in place, and nothing after the root.
// It does not prove the scalars. A malformed escape fails only when decoded, and numbers are taken as
// urt.conv takes them, which allows a leading zero or a trailing point.
struct JsonTokenizer(Input)
{
nothrow @nogc:

    static if (is(Input == WholeInput))
    {
        this(const(char)[] text) pure
        {
            _in.text = text;
        }
    }
    else
    {
        // The buffer must outlive the reader, and a number must be shorter than it.
        this(char[] buffer) pure
        {
            assert(buffer.length > max_json_escape);
            _in = ChunkInput(buffer);
        }

        // Call next() until it returns none before feeding another chunk or finishing.
        void feed(const(char)[] chunk) pure
        {
            if (_event != JsonEvent.error)
                _in.feed(chunk);
        }
        void finish() pure
        {
            _in.ended = true;
        }
    }

    JsonEvent event() const pure
        => _event;
    const(char)[] text() const pure
        => _token;
    bool escaped() const pure
        => _escaped;
    bool partial() const pure
        => _string != JsonEvent.none;
    bool boolean() const pure
        => _token.length == 4;
    int depth() const pure
        => _depth;

    JsonEvent next() pure
    {
        if (_event == JsonEvent.eof || _event == JsonEvent.error)
            return _event;
        _escaped = false;
        if (_string != JsonEvent.none)
            return take_string();

        while (true)
        {
            _in.text = _in.text.trimFront;
            if (_in.text.empty)
            {
                if (_in.more())
                    continue;
                return _in.ended && _expect == Expect.done ? set(JsonEvent.eof) : starved();
            }

            char c = _in.text[0];
            final switch (_expect)
            {
                case Expect.key:
                case Expect.key_or_end:
                    if (c == '}' && _expect == Expect.key_or_end)
                        return close(c);
                    return c == '"' ? begin_string(JsonEvent.key) : fail();

                case Expect.colon:
                    if (c != ':')
                        return fail();
                    _expect = Expect.value;
                    _in.text = _in.text[1 .. $];
                    continue;

                case Expect.value:
                case Expect.value_or_end:
                    if (c == ']' && _expect == Expect.value_or_end)
                        return close(c);
                    if (c == '{' || c == '[')
                        return open(c);
                    return c == '"' ? begin_string(JsonEvent.text) : take_scalar();

                case Expect.comma_or_end:
                    if (c == '}' || c == ']')
                        return close(c);
                    if (c != ',')
                        return fail();
                    _expect = in_object ? Expect.key : Expect.value;
                    _in.text = _in.text[1 .. $];
                    continue;

                case Expect.done:
                case Expect.nothing:
                    return fail();
            }
        }
    }

    // From a begin event, consumes through the matching end; from a partial string, its remainder. Any
    // other event is already whole. After none, call it again to continue.
    JsonEvent skip() pure
    {
        if (_skip == 0)
        {
            if (_event == JsonEvent.begin_object || _event == JsonEvent.begin_array)
                _skip = cast(ubyte)_depth;
            else if (partial)
                _skip = cast(ubyte)(_depth + 1);
            else
                return _event;
        }
        while (true)
        {
            JsonEvent e = next();
            if (e == JsonEvent.none)
                return e;
            if (e == JsonEvent.error || (_depth < _skip && !partial))
            {
                _skip = 0;
                return e;
            }
        }
    }

private:
    enum Expect : ubyte
    {
        value,
        key,
        key_or_end,
        colon,
        value_or_end,
        comma_or_end,
        done,
        nothing,
    }

    Input _in;
    const(char)[] _token;
    ulong _objects;     // bit n: the container at depth n + 1 is an object
    int _depth;
    JsonEvent _event;
    JsonEvent _string;  // the key or text event being read
    Expect _expect;
    ubyte _skip;        // skipping until the depth is less than this
    bool _escaped;

    bool in_object() const pure
        => (_objects >> (_depth - 1)) & 1;

    JsonEvent set(JsonEvent e) pure
    {
        _event = e;
        return e;
    }

    JsonEvent fail() pure
    {
        _token = null;
        _string = JsonEvent.none;
        _in.clear();
        return set(JsonEvent.error);
    }

    JsonEvent starved() pure
        => _in.ended ? fail() : set(JsonEvent.none);

    JsonEvent after_value(JsonEvent e) pure
    {
        _expect = _depth == 0 ? Expect.done : Expect.comma_or_end;
        return set(e);
    }

    JsonEvent open(char c) pure
    {
        if (_depth == max_json_depth)
            return fail();
        _in.text = _in.text[1 .. $];
        bool object = c == '{';
        if (object)
            _objects |= ulong(1) << _depth;
        else
            _objects &= ~(ulong(1) << _depth);
        ++_depth;
        _expect = object ? Expect.key_or_end : Expect.value_or_end;
        return set(object ? JsonEvent.begin_object : JsonEvent.begin_array);
    }

    JsonEvent close(char c) pure
    {
        if (c != (in_object ? '}' : ']'))
            return fail();
        _in.text = _in.text[1 .. $];
        --_depth;
        return after_value(c == '}' ? JsonEvent.end_object : JsonEvent.end_array);
    }

    JsonEvent take_scalar() pure
    {
        size_t length;
        while (true)
        {
            while (length < _in.text.length && !ends_scalar(_in.text[length]))
                ++length;
            if (length < _in.text.length)
                break;
            if (!_in.more())
            {
                if (!_in.ended)
                    return set(JsonEvent.none);
                break;
            }
        }
        if (_in.too_long(length))
            return fail();

        const(char)[] t = _in.text[0 .. length];
        JsonEvent e = JsonEvent.boolean;
        size_t taken = 4;
        if (t.startsWith("false"))
            taken = 5;
        else if (t.startsWith("null"))
            e = JsonEvent.null_;
        else if (!t.startsWith("true"))
        {
            e = JsonEvent.number;
            taken = 0;
            int exponent;
            if (length > 0 && (t[0].is_numeric || (t[0] == '-' && length > 1 && t[1].is_numeric)))
                parse_int_with_exponent(t, exponent, &taken, 10);
            if (taken == 0)
                return fail();
        }
        _token = t[0 .. taken];
        _in.text = _in.text[length .. $];
        after_value(e);
        if (taken < length)
            _expect = Expect.nothing;
        return e;
    }

    JsonEvent begin_string(JsonEvent e) pure
    {
        _in.text = _in.text[1 .. $];
        _string = e;
        return take_string();
    }

    JsonEvent take_string() pure
    {
        size_t i;
        while (true)
        {
            const(char)[] t = _in.text;
            while (i < t.length)
            {
                char c = t[i];
                if (c == '"')
                {
                    JsonEvent e = _string;
                    _string = JsonEvent.none;
                    _token = t[0 .. i];
                    _in.text = t[i + 1 .. $];
                    if (e == JsonEvent.text)
                        return after_value(e);
                    _expect = Expect.colon;
                    return set(e);
                }
                size_t taken = 1;
                if (c == '\\')
                {
                    dchar decoded;
                    if (!_in.ended && take_escape(t[i .. $], decoded) == 0)
                        break;
                    taken = 2;
                    _escaped = true;
                }
                i += taken;
            }
            if (_in.ended)
                return fail();
            if (i > 0)
            {
                _token = t[0 .. i];
                _in.text = t[i .. $];
                return set(_string);
            }
            if (!_in.more())
                return starved();
        }
    }

    static bool ends_scalar(char c) pure
        => c <= ' ' || c == ',' || c == ']' || c == '}';
}

// Decodes a string's fragments into a buffer, whose length is the longest value it keeps.
struct JsonText
{
pure nothrow @nogc:

    // length continues a value that the buffer already holds the start of
    this(char[] buffer, size_t length = 0)
    {
        _buffer = buffer;
        _length = length;
    }

    // ends on a whole character even if the cap fell inside one
    const(char)[] text() const
    {
        size_t length = _length;
        if (_truncated)
        {
            size_t i = length;
            while (i > 0 && (_buffer[i - 1] & 0xC0) == 0x80)
                --i;
            if (i > 0 && _buffer[i - 1] >= 0xC0)
            {
                char lead = _buffer[--i];
                if (i + (lead >= 0xF0 ? 4 : lead >= 0xE0 ? 3 : 2) > length)
                    length = i;
            }
        }
        return _buffer[0 .. length];
    }
    bool truncated() const
        => _truncated;

    // false for a malformed escape
    bool append(const(char)[] raw)
    {
        while (!raw.empty)
        {
            char[4] utf = void;
            utf[0] = raw[0];
            size_t length = 1, taken = 1;
            if (raw[0] == '\\')
            {
                dchar c;
                taken = take_escape(raw, c);
                if (taken == 0 || taken == malformed_escape)
                    return false;
                length = uni_convert((&c)[0 .. 1], utf[]);
            }
            raw = raw[taken .. $];
            if (_truncated)
                continue;
            if (_length + length > _buffer.length)
            {
                _truncated = true;
                continue;
            }
            _buffer[_length .. _length + length] = utf[0 .. length];
            _length += length;
        }
        return true;
    }

private:
    char[] _buffer;
    size_t _length;
    bool _truncated;
}

// returns the decoded length, or -1 for a malformed escape or a buffer that is too small;
// raw.length is always room enough
ptrdiff_t decode_json_string(const(char)[] raw, char[] buffer) pure
{
    JsonText t = JsonText(buffer);
    return t.append(raw) && !t._truncated ? t._length : -1;
}

Variant parse_json(const(char)[] text)
{
    JsonReader reader = JsonReader(text);
    Variant root;
    return read_value(reader, reader.next(), root) ? root.move : Variant();
}

ptrdiff_t write_json(ref const Variant val, char[] buffer, bool dense = false, uint level = 0, uint indent = 2)
{
    final switch (val.type)
    {
        case Variant.Type.Null:
        case Variant.Type.True:
        case Variant.Type.False:
            return val.toString(buffer, null, null);

        case Variant.Type.Map:
        case Variant.Type.Array:
            if (!buffer.ptr)
            {
                ptrdiff_t len;
                size_t itemCount = val.type == Variant.Type.Map ? val.count /2 : val.count;
                if (itemCount == 0)
                    return 2;   // "[]" / "{}"
                if (dense)
                {
                    // open/close brackets + comma-space separators
                    len = 2 + (itemCount - 1)*2;
                    if (val.type == Variant.Type.Map)
                    {
                        // colon separators
                        len += itemCount;
                    }
                }
                else
                {
                    // open/close brackets + comma separators + element newlines + final newline
                    len = 2 + (itemCount - 1) + itemCount*(1 + level + indent) + (1 + level);
                    if (val.type == Variant.Type.Map)
                    {
                        // colon-space separators
                        len += itemCount*2;
                    }
                }
                // ...and the elements
                int inc = val.type == Variant.Type.Map ? 2 : 1;
                for (uint i = 0; i < val.count; i += inc)
                {
                    len += write_json(val.value.n[i], null, dense, level + indent, indent);
                    if (val.type == Variant.Type.Map)
                        len += write_json(val.value.n[i + 1], null, dense, level + indent, indent);
                }
                return len;
            }

            ptrdiff_t written = 0;
            if (!buffer.append(written, val.type == Variant.Type.Map ? '{' : '['))
                return -1;
            if (val.count == 0)
            {
                if (!buffer.append(written, val.type == Variant.Type.Map ? '}' : ']'))
                    return -1;
                return written;
            }
            int inc = val.type == Variant.Type.Map ? 2 : 1;
            for (uint i = 0; i < val.count; i += inc)
            {
                if (i > 0)
                {
                    if (!buffer.append(written, ',') || (dense && !buffer.append(written, ' ')))
                        return -1;
                }
                if (!dense)
                {
                    if (!buffer.newline(written, level + indent))
                        return -1;
                }
                ptrdiff_t len = write_json(val.value.n[i], buffer[written .. $], dense, level + indent, indent);
                if (len < 0)
                    return -1;
                written += len;
                if (val.type == Variant.Type.Map)
                {
                    if (!buffer.append(written, ':') || (!dense && !buffer.append(written, ' ')))
                        return -1;
                    len = write_json(val.value.n[i + 1], buffer[written .. $], dense, level + indent, indent);
                    if (len < 0)
                        return -1;
                    written += len;
                }
            }
            if (!dense && !buffer.newline(written, level))
                return -1;
            if (!buffer.append(written, val.type == Variant.Type.Map ? '}' : ']'))
                return -1;
            return written;

        case Variant.Type.Buffer:
            if (!val.isString)
            {
                import urt.encoding;

                // emit raw buffer as base64
                const data = val.asBuffer();
                size_t enc_len = base64_encode_length(data.length);
                if (buffer.ptr)
                {
                    if (buffer.length < 2 + enc_len)
                        return -1;
                    buffer[0] = '"';
                    ptrdiff_t r = data.base64_encode(buffer[1 .. 1 + enc_len]);
                    if (r != enc_len)
                        return -2;
                    buffer[1 + enc_len] = '"';
                }
                return 2 + enc_len;
            }

            return write_json_string(buffer, val.asString());

        case Variant.Type.Number:
            ScaledUnit source_unit = val.isQuantity() ? val.get_unit : ScaledUnit();
            ScaledUnit unit = source_unit.printable_unit();
            float pre_scale;
            ptrdiff_t u_len = unit.pack ? unit.format_unit(null, pre_scale) : 0;
            if (u_len < 0)
                return -1;

            char[80] number = void;
            ptrdiff_t len;
            bool convert_scale = source_unit != unit && !source_unit.siScale();
            if (val.isDouble() || convert_scale)
            {
                double d = val.asDouble();
                if (convert_scale)
                    d = d * source_unit.scale() + source_unit.offset();
                if (d != d || d == double.infinity || d == -double.infinity)
                {
                    number[0 .. 4] = "null";
                    len = 4;
                }
                else if (val.isFloat() && !convert_scale)
                    len = val.asFloat().format_float_shortest(number);
                else
                    len = d.format_float_shortest(number);
            }
            else if (val.isUlong())
                len = val.asUlong().format_uint(number);
            else
                len = val.asLong().format_int(number);
            if (len < 0)
                return len;

            if (source_unit.siScale() && source_unit != unit && number[0 .. len] != "null")
            {
                int e = source_unit.exp() - unit.exp();
                size_t exponent = number[0 .. len].findFirst('e');
                if (exponent < len)
                {
                    e += cast(int)number[exponent + 1 .. len].parse_int();
                    len = exponent;
                }
                if (e != 0)
                {
                    number[len] = 'e';
                    ++len;
                    ptrdiff_t e_len = e.format_int(number[len .. $]);
                    if (e_len < 0)
                        return e_len;
                    len += e_len;
                }
            }

            size_t result_len = u_len ? 13 + len + u_len : len;
            if (!buffer.ptr)
                return result_len;
            if (buffer.length < result_len)
                return -1;
            if (!u_len)
                buffer[0 .. len] = number[0 .. len];
            else
            {
                buffer[0 .. 5] = "{\"q\":";
                buffer[5 .. 5 + len] = number[0 .. len];
                size_t offset = 5 + len;
                buffer[offset .. offset + 6] = ",\"u\":\"";
                if (unit.format_unit(buffer[offset + 6 .. result_len - 2], pre_scale) != u_len)
                    return -1;
                buffer[result_len - 2 .. result_len] = "\"}";
            }
            return result_len;

        case Variant.Type.User:
            return write_json_user(val, buffer);
    }
}

private:

ptrdiff_t write_json_user(ref const Variant val, char[] buffer)
{
    ptrdiff_t len = val.toString(null, null, null);
    if (len < 0)
        return len;
    size_t text_length = cast(size_t)len;

    if (!buffer.ptr)
    {
        import urt.mem : alloc, free;

        char[512] local = void;
        char[] text = text_length <= local.length
            ? local[0 .. text_length]
            : cast(char[])alloc(text_length, char.alignof);
        if (text_length && !text.ptr)
            return -1;
        bool allocated = text.ptr !is local.ptr;
        scope(exit) if (allocated) free(text);
        if (val.toString(text, null, null) != len)
            return -1;
        return write_json_string(null, text);
    }

    if (buffer.length < text_length + 2)
        return -1;
    if (val.toString(buffer[0 .. text_length], null, null) != len)
        return -1;
    ptrdiff_t json_length = write_json_string(null, buffer[0 .. text_length]);
    if (json_length < 0 || buffer.length < json_length)
        return -1;

    import urt.mem : memmove;

    size_t source = cast(size_t)json_length - text_length;
    memmove(buffer.ptr + source, buffer.ptr, text_length);
    return write_json_string(buffer, buffer[source .. source + text_length]);
}

ptrdiff_t write_json_string(char[] buffer, const(char)[] s)
{
    if (!buffer.ptr)
    {
        size_t len = 0;
        foreach (c; s)
        {
            if (c < 0x20)
            {
                if (c == '\n' || c == '\r' || c == '\t' || c == '\b' || c == '\f')
                    len += 2;
                else
                    len += 6;
            }
            else if (c == '"' || c == '\\')
                len += 2;
            else
                len += 1;
        }
        return len + 2;
    }

    if (buffer.length < s.length + 2)
        return -1;

    buffer[0] = '"';
    size_t offset = 1;
    foreach (c; s)
    {
        char sub = void;
        if (c < 0x20)
        {
            if (c == '\n')
                sub = 'n';
            else if (c == '\r')
                sub = 'r';
            else if (c == '\t')
                sub = 't';
            else if (c == '\b')
                sub = 'b';
            else if (c == '\f')
                sub = 'f';
            else
            {
                if (buffer.length < offset + 7)
                    return -1;
                buffer[offset .. offset + 4] = "\\u00";
                offset += 4;
                buffer[offset++] = hex_digits[c >> 4];
                buffer[offset++] = hex_digits[c & 0xF];
                continue;
            }
        }
        else if (c == '"' || c == '\\')
            sub = c;
        else
        {
            if (buffer.length < offset + 2)
                return -1;
            buffer[offset++] = c;
            continue;
        }

        if (buffer.length < offset + 3)
            return -1;
        buffer[offset++] = '\\';
        buffer[offset++] = sub;
    }
    buffer[offset++] = '"';
    return offset;
}

bool append(char[] buffer, ref ptrdiff_t offset, char c)
{
    if (offset >= buffer.length)
        return false;
    buffer[offset++] = c;
    return true;
}
ptrdiff_t newline(char[] buffer, ref ptrdiff_t offset, int level)
{
    if (offset + level >= buffer.length)
        return false;
    buffer[offset++] = '\n';
    buffer[offset .. offset + level] = ' ';
    offset += level;
    return true;
}

// malformed input fails the parse; it is never a crash, and never goes deeper than max_json_depth
bool read_value(ref JsonReader reader, JsonEvent event, out Variant node)
{
    switch (event)
    {
        case JsonEvent.begin_object:
        case JsonEvent.begin_array:
            bool object = event == JsonEvent.begin_object;
            Array!Variant items;
            while (true)
            {
                JsonEvent e = reader.next();
                if (e == JsonEvent.end_object || e == JsonEvent.end_array)
                    break;
                if (object)
                {
                    if (e != JsonEvent.key)
                        return false;
                    Variant key;
                    if (!read_string(reader, key) || !key.isString())
                        return false;
                    items ~= key.move;
                    e = reader.next();
                }
                Variant item;
                if (!read_value(reader, e, item))
                    return false;
                items ~= item.move;
            }
            node = Variant(items.move);
            if (object)
                node.flags = Variant.Flags.Map;
            return true;

        case JsonEvent.text:
            return read_string(reader, node);

        case JsonEvent.number:
            int e = void;
            long value = reader.text.parse_int_with_exponent(e, null, 10);

            // let's work out if value*10^^e is an integer?
            bool is_integer = e >= 0;
            for (; e > 0; --e)
            {
                if (value < 0 ? (value < long.min / 10) : (value > long.max / 10))
                {
                    is_integer = false;
                    break;
                }
                value *= 10;
            }
            node = is_integer ? Variant(value) : Variant(value * 10.0^^e);
            return true;

        case JsonEvent.boolean:
            node = Variant(reader.boolean);
            return true;

        case JsonEvent.null_:
            return true;

        default:
            return false;
    }
}

bool read_string(ref JsonReader reader, out Variant node)
{
    if (!reader.escaped)
    {
        node = Variant(reader.text);
        return true;
    }
    Array!char decoded;
    decoded.resize(reader.text.length);
    ptrdiff_t length = decode_json_string(reader.text, decoded[]);
    if (length < 0)
        return false;
    node = Variant(decoded[0 .. length]);
    return true;
}

enum max_json_escape = 12;
enum malformed_escape = size_t.max;

// the length of the escape that raw starts with, 0 if raw ends inside it
size_t take_escape(const(char)[] raw, out dchar c) pure
{
    enum string escapes = `"\/bfnrt`, characters = "\"\\/\b\f\n\r\t";

    if (raw.length < 2)
        return 0;
    if (raw[1] != 'u')
    {
        size_t i = escapes.findFirst(raw[1]);
        if (i == escapes.length)
            return malformed_escape;
        c = characters[i];
        return 2;
    }

    if (raw.length < 6)
        return 0;
    if (!hex4(raw[2 .. 6], c))
        return malformed_escape;
    if ((c >> 11) != 0x1B)
        return 6;

    // a high surrogate needs its low half to follow
    if (c >= 0xDC00)
        return malformed_escape;
    if (raw.length < max_json_escape)
        return 0;
    dchar low;
    if (raw[6] != '\\' || raw[7] != 'u' || !hex4(raw[8 .. 12], low) || (low >> 10) != 0x37)
        return malformed_escape;
    c = 0x10000 + ((c & 0x3FF) << 10 | (low & 0x3FF));
    return max_json_escape;
}

bool hex4(const(char)[] digits, out dchar code) pure
{
    size_t taken;
    code = cast(dchar)digits.parse_uint(&taken, 16);
    return taken == 4;
}

unittest
{
    struct JsonUserText
    {
        enum text_length = 600;

        ptrdiff_t toString(char[] buffer, const(char)[], const(FormatArg)[]) const nothrow @nogc
        {
            if (!buffer.ptr)
                return text_length;
            if (buffer.length < text_length)
                return -1;
            buffer[0] = '"';
            buffer[1] = '\\';
            buffer[2] = '\n';
            buffer[3 .. text_length] = 'x';
            return text_length;
        }
    }

    enum doc = `{
        "nothing": null,
        "name": "John Doe",
        "age": 42,
        "neg": -42,
        "sobig": 8234567890,
        "married": true,
        "worried": false,
        "children": [
            {
                "name": "Jane Doe",
                "age": 12
            },
            {
                "name": "Jack Doe",
                "age": 8
            }
        ]
    }`;

    Variant root = parse_json(doc);

    // check the data was parsed correctly...
    assert(root["nothing"].isNull);
    assert(root["name"].asString == "John Doe");
    assert(root["age"].asUint == 42);
    assert(root["neg"].asInt == -42);
    assert(root["sobig"].asLong == 8234567890);
    assert(root["married"].isTrue);
    assert(root["worried"].asBool == false);
    assert(root["children"].length == 2);
    assert(root["children"][0]["name"].asString == "Jane Doe");
    assert(root["children"][0]["age"].asInt == 12);
    assert(root["children"][1]["name"].asString == "Jack Doe");
    assert(root["children"][1]["age"].asInt == 8);

    char[1024] buffer = void;
    // check the dense writer...
    assert(root["children"].write_json(null, true) == 61);
    assert(root["children"].write_json(buffer, true) == 61);
    assert(buffer[0 .. 61] == `[{"name":"Jane Doe", "age":12}, {"name":"Jack Doe", "age":8}]`);

    // check the expanded writer
    assert(root["children"].write_json(null, false, 0, 1) == 83);
    assert(root["children"].write_json(buffer, false, 0, 1) == 83);
    assert(buffer[0 .. 83] == "[\n {\n  \"name\": \"Jane Doe\",\n  \"age\": 12\n },\n {\n  \"name\": \"Jack Doe\",\n  \"age\": 8\n }\n]");

    // check indentation works properly
    assert(root["children"].write_json(null, false, 0, 2) == 95);
    assert(root["children"].write_json(buffer, false, 0, 2) == 95);
    assert(buffer[0 .. 95] == "[\n  {\n    \"name\": \"Jane Doe\",\n    \"age\": 12\n  },\n  {\n    \"name\": \"Jack Doe\",\n    \"age\": 8\n  }\n]");

    // fabricate a JSON object
    Variant write;
    write.asArray ~= Variant(42);
    write.asArray ~= Variant(VariantKVP("wow", Variant(true)), VariantKVP("bogus", Variant(false)));

    assert(write.length == 2);
    assert(write[0].asInt == 42);
    assert(write[1]["wow"].isTrue);
    assert(write[1]["bogus"].asBool == false);
    assert(write.write_json(buffer, true) == 33);
    assert(buffer[0 .. 33] == "[42, {\"wow\":true, \"bogus\":false}]");

    Variant user = Variant(JsonUserText());
    enum user_json_length = JsonUserText.text_length + 5;
    assert(user.write_json(null) == user_json_length);
    assert(user.write_json(buffer) == user_json_length);
    assert(buffer[0] == '"');
    assert(buffer[1 .. 3] == "\\\"");
    assert(buffer[3 .. 5] == "\\\\");
    assert(buffer[5 .. 7] == "\\n");
    assert(buffer[user_json_length - 1] == '"');

    import urt.si.quantity : Quantity;

    static void check(T, ScaledUnit u = ScaledUnit())(T value, const(char)[] expected)
    {
        static bool equal_number(ref const Variant actual, ref const Variant wanted)
        {
            if (actual == wanted)
                return true;
            version (Tiny)
            {
                import urt.math : fabs;
                if (actual.isNumber && wanted.isNumber)
                    return fabs(actual.asDouble() / wanted.asDouble() - 1) < (is(T == float) ? 1e-6 : 1e-13);
            }
            return false;
        }

        Variant q = Variant(Quantity!(T, u)(value));
        char[128] output;
        ptrdiff_t len = q.write_json(null);
        assert(len == q.write_json(output));
        foreach (size; 0 .. len)
        {
            output[] = '#';
            assert(q.write_json(output[0 .. size]) == -1);
            foreach (c; output)
                assert(c == '#');
        }
        assert(q.write_json(output[0 .. len]) == len);
        static if (is(T == float) || is(T == double))
        {
            Variant actual = parse_json(output[0 .. len]);
            Variant wanted = parse_json(expected);
            if (wanted.type == Variant.Type.Map)
            {
                assert(actual.type == Variant.Type.Map, output[0 .. len]);
                assert(actual["u"].asString == wanted["u"].asString, output[0 .. len]);
                assert(equal_number(actual["q"], wanted["q"]), output[0 .. len]);
            }
            else
                assert(equal_number(actual, wanted), output[0 .. len]);
        }
        else
            assert(output[0 .. len] == expected, output[0 .. len]);
        assert(output[len] == '#');
        assert(!parse_json(output[0 .. len]).isNull || expected == "null");
    }

    check!(float, ScaledUnits.bar)(2.95f, `{"q":2.95,"u":"bar"}`);
    check!(float, ScaledUnit(Watt, 5))(2.95f, `{"q":2.95e2,"u":"kW"}`);
    check!(float, ScaledUnit(Watt, -4))(2.95f, `{"q":2.95e2,"u":"uW"}`);
    check!(int, ScaledUnit(Unit(), -1))(23302, "23302e-1");
    check!(int, ScaledUnit(Unit(), -1))(123456789, "123456789e-1");
    check!(ulong, ScaledUnit(Watt, 5))(ulong.max, `{"q":18446744073709551615e2,"u":"kW"}`);
    check!(long, ScaledUnit(Unit(), -1))(long.min, "-9223372036854775808e-1");
    check!(double, ScaledUnit(Watt, 5))(1e304, `{"q":1e306,"u":"kW"}`);
    check!(double, ScaledUnit(Watt, -4))(parse_float("1e-320"), `{"q":1e-318,"u":"uW"}`);
    check!(double, ScaledUnit(Watt, 5))(0.01, `{"q":1,"u":"kW"}`);
    check!(double, ScaledUnit(Watt, 5))(double.nan, `{"q":null,"u":"kW"}`);
    check!(double, ScaledUnit(Unit(), -1))(double.infinity, "null");
    check!(int, ScaledUnits.celsius)(20, `{"q":20,"u":"°C"}`);
    check!(int, ScaledUnit(Kilogram, 4))(2, `{"q":2e1,"u":"Mg"}`);
    check!(int, ScaledUnit(Metre ^^ 2, 5))(2, `{"q":2e5,"u":"m²"}`);
    check!(int, ScaledUnit(Second ^^ -1, 5))(2, `{"q":2e2,"u":"/ms"}`);
    check!(int, ScaledUnit(Watt, -31))(2, `{"q":2e-1,"u":"qW"}`);
    check!(int, ScaledUnit(Watt, 31))(2, `{"q":2e1,"u":"QW"}`);
    check!(int, ScaledUnit(Unit(), -2))(50, `{"q":50,"u":"%"}`);
    check!(double, Inch ^^ 2)(1, `{"q":6.4516e-4,"u":"m²"}`);
    check!double(1.2345678901234567, "1.2345678901234567");
    check!ulong(ulong.max, "18446744073709551615");

    {
        JsonReader r = JsonReader(`{"a": [1, -2.5e1, "x\ny"], "b": {"c": true, "d": null}, "e": false}`);
        assert(r.next() == JsonEvent.begin_object && r.depth == 1);
        assert(r.next() == JsonEvent.key && r.text == "a");
        assert(r.next() == JsonEvent.begin_array && r.depth == 2);
        assert(r.next() == JsonEvent.number && r.text == "1");
        assert(r.next() == JsonEvent.number && r.text == "-2.5e1");
        assert(r.next() == JsonEvent.text && r.text == `x\ny` && r.escaped);
        assert(r.next() == JsonEvent.end_array && r.depth == 1);
        assert(r.next() == JsonEvent.key && r.text == "b" && !r.escaped);
        assert(r.next() == JsonEvent.begin_object);
        assert(r.skip() == JsonEvent.end_object && r.depth == 1);
        assert(r.next() == JsonEvent.key && r.text == "e");
        assert(r.next() == JsonEvent.boolean && !r.boolean);
        assert(r.next() == JsonEvent.end_object && r.depth == 0);
        assert(r.next() == JsonEvent.eof && r.next() == JsonEvent.eof);
    }

    {
        JsonReader r = JsonReader(`{"\u0061": 1}`);
        r.next();
        assert(r.next() == JsonEvent.key && r.escaped);
        assert(r.next() == JsonEvent.number && !r.escaped);
    }

    static JsonEvent last(const(char)[] doc)
    {
        JsonReader r = JsonReader(doc);
        JsonEvent e;
        do
            e = r.next();
        while (e != JsonEvent.eof && e != JsonEvent.error);
        return e;
    }
    foreach (bad_doc; [`{"a" 1}`, `[1,]`, `{"a":1,}`, `[1}`, `{"a":1]`, `"open`, `[1] x`, `{1:2}`, `[tru]`, ``, `-`])
        assert(last(bad_doc) == JsonEvent.error, bad_doc);
    assert(last(`  [1, {"k": []}]  `) == JsonEvent.eof);
    assert(parse_json(`[1] x`).length == 1);     // parse_json has always ignored what follows the root

    // however a document is cut, it reads the same
    foreach (cut_doc; [`{"a": [1, -2.5e1, "x\ny\\"], "\u00e9 k": {"c": true, "d": null}, "e\ud83d\ude00": "", "f": false}`, `[""]`, ` -12.5 `, `"\ud83d"`,
                       `["\u12"]`, `["\q"]`, `{"\q": 1}`, `["\"]`, `["\u12`, `["\ud83dx", "y"]`, `[01]`, `[1.]`, `[truex]`, `[1x]`, `{"a" 1}`, `[1,]`, `"open`, `"\`, `[1] x`, `[tru`])
    {
        uint whole = digest(cut_doc, cut_doc.length, cut_doc.length);
        foreach (i; 0 .. cut_doc.length + 1)
        {
            assert(digest(cut_doc, i, cut_doc.length) == whole, cut_doc);
            assert(digest(cut_doc, i, 1) == whole, cut_doc);
        }
    }

    // a skipped subtree resumes, and so does the rest of a string
    {
        char[32] carry = void;
        JsonStreamReader r = JsonStreamReader(carry[]);
        r.feed(`{"a": {"b": [1, "tex`);
        assert(r.next() == JsonEvent.begin_object && r.next() == JsonEvent.key);
        assert(r.next() == JsonEvent.begin_object && r.skip() == JsonEvent.none);
        r.feed(`t"]`);
        assert(r.skip() == JsonEvent.none);
        r.feed(`}, "long k`);
        assert(r.skip() == JsonEvent.end_object && r.depth == 1);
        assert(r.next() == JsonEvent.key && r.partial && r.skip() == JsonEvent.none);
        r.feed(`ey": 1}`);
        assert(r.skip() == JsonEvent.key && !r.partial && r.next() == JsonEvent.number && r.text == "1");
    }

    // a number the buffer cannot hold fails wherever it is cut
    {
        enum long_number = `[12345678901234567890123456789012]`;
        foreach (i; 0 .. long_number.length)
        {
            char[32] carry = void;
            JsonStreamReader r = JsonStreamReader(carry[]);
            r.feed(long_number[0 .. i]);
            JsonEvent e;
            while ((e = r.next()) != JsonEvent.none && e != JsonEvent.error) {}
            r.feed(long_number[i .. $]);
            while ((e = r.next()) != JsonEvent.none && e != JsonEvent.error) {}
            assert(e == JsonEvent.error);
        }
    }

    // a captured string stops at its cap, on a whole character
    {
        char[4] small = void;
        JsonText t = JsonText(small[]);
        assert(t.append(`ab`) && t.append(`\n`) && !t.truncated);
        assert(t.append("\xC3\xA9") && t.append(`z`) && t.truncated && t.text == "ab\n");
        assert(!t.append(`\q`));
        t = JsonText(small[]);
        assert(t.append(`abc\u00e9d`) && t.truncated && t.text == "abc");
        t = JsonText(small[]);
        assert(t.append(`abcd`) && !t.truncated && t.text == "abcd");
    }

    // nesting stops at max_json_depth
    {
        char[max_json_depth * 2 + 2] deep = void;
        deep[0 .. max_json_depth] = '[';
        deep[max_json_depth .. max_json_depth * 2] = ']';
        assert(last(deep[0 .. max_json_depth * 2]) == JsonEvent.eof);
        deep[0 .. max_json_depth + 1] = '[';
        deep[max_json_depth + 1 .. max_json_depth * 2 + 2] = ']';
        assert(last(deep[]) == JsonEvent.error && parse_json(deep[]).isNull);
    }
    {
        // objects and arrays by turns, the innermost holding a scalar
        char[max_json_depth * 4 + 8] mixed = void;
        foreach (depth; [max_json_depth, max_json_depth + 1])
        {
            size_t n;
            foreach (i; 0 .. depth)
            {
                const(char)[] open = i & 1 ? `[` : `{"":`;
                mixed[n .. n + open.length] = open[];
                n += open.length;
            }
            mixed[n++] = '1';
            foreach_reverse (i; 0 .. depth)
                mixed[n++] = i & 1 ? ']' : '}';
            assert(last(mixed[0 .. n]) == (depth == max_json_depth ? JsonEvent.eof : JsonEvent.error));
            JsonReader r = JsonReader(mixed[0 .. n]);
            r.next();
            assert(r.skip() == (depth == max_json_depth ? JsonEvent.end_object : JsonEvent.error));
        }
    }
    foreach (lax; [`["\q"]`, `["\u12"]`, `{"\q": 1}`, `[01]`, `[1.]`])
    {
        assert(last(lax) == JsonEvent.eof, lax);
        JsonReader r = JsonReader(lax);
        r.next();
        assert(r.skip() != JsonEvent.error && r.next() == JsonEvent.eof, lax);
    }
    foreach (cut; [`["\`, `["\"`, `["\"]`, `{"\`, `["\u12`])
    {
        assert(last(cut) == JsonEvent.error, cut);
        JsonReader r = JsonReader(cut);
        r.next();
        assert(r.skip() == JsonEvent.error, cut);
    }

    {
        char[64] out_;
        ptrdiff_t n = decode_json_string(`a\nb\t\"\\\/\u00e9\ud83d\ude00`, out_[]);
        assert(n >= 0 && out_[0 .. n] == "a\nb\t\"\\/\xC3\xA9\xF0\x9F\x98\x80");
        foreach (bad; [`\x`, `\`, `\u12`, `\u12g4`, `\udc00`, `\ud83d`, `\ud83dx`, `\ud83d\u0041`])
            assert(decode_json_string(bad, out_[]) < 0, bad);
        foreach (text; [``, `abc`, `a\n`, `a\u0041`, `a\u00e9`, `a\u20ac`, `a\ud83d\ude00`])
        {
            n = decode_json_string(text, out_[]);
            assert(n >= 0 && n <= text.length && decode_json_string(text, out_[0 .. n]) == n, text);
            foreach (size; 0 .. n)
            {
                out_[] = '#';
                assert(decode_json_string(text, out_[0 .. size]) == -1, text);
                foreach (c; out_[size .. $])
                    assert(c == '#');
            }
        }
        assert(parse_json(`"\u00e9"`).asString == "\xC3\xA9");
        assert(parse_json(`["\q"]`).isNull);
    }

    {
        Variant text = Variant("line\nbreak\t\"quoted\" back\\slash");
        ptrdiff_t n = text.write_json(buffer);
        assert(n > 0 && parse_json(buffer[0 .. n]).asString == text.asString);
    }
}

version (unittest)
{
    // a hash of the events of a document fed as its first 'cut' bytes and then in steps, with the
    // fragments of each string joined
    uint digest(const(char)[] doc, size_t cut, size_t step)
    {
        import urt.hash : fnv1a;

        char[32] carry = void;
        JsonStreamReader r = JsonStreamReader(carry[]);
        uint h = fnv1a(null);
        bool joining, malformed;
        while (true)
        {
            JsonEvent e = r.next();
            if (e == JsonEvent.none)
            {
                if (doc.empty)
                    r.finish();
                else
                {
                    size_t n = cut ? cut : step;
                    cut = 0;
                    r.feed(doc.takeFront(n < doc.length ? n : doc.length));
                }
                continue;
            }
            if (e == JsonEvent.error || e == JsonEvent.eof)
                return malformed ? e : h * 31 + e;
            if (!joining)
                h = h * 31 + e;
            joining = r.partial;
            if (e >= JsonEvent.key)
            {
                char[128] decoded = void;
                ptrdiff_t n = decode_json_string(r.text, decoded[]);
                malformed |= n < 0;
                if (n > 0)
                    h = fnv1a(cast(const(ubyte)[])decoded[0 .. n], h);
            }
        }
    }
}
