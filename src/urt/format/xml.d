module urt.format.xml;

import urt.array : takeFront;
import urt.conv;
import urt.format.chunk;
import urt.string;
import urt.string.uni : uni_convert;

nothrow @nogc:


enum max_xml_depth = 32;

enum XmlEvent : ubyte
{
    none,
    start,
    end,
    text,
    eof,
    error,
}

struct XmlAttr
{
    const(char)[] prefix;
    const(char)[] name;
    const(char)[] value;
}

alias XmlReader = XmlTokenizer!WholeInput;
alias XmlStreamReader = XmlTokenizer!ChunkInput;

// Pull tokenizer over a complete document, or one fed in chunks. Names and values are slices valid until
// the next event; text and attribute values are raw (still escaped) and decode with decode_xml.
//
// XmlStreamReader returns none when it needs another chunk. It delivers text as it arrives: partial() says
// that more of the same text follows, and no fragment splits a reference that is shorter than the buffer.
struct XmlTokenizer(Input)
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
        // Both must outlive the reader. A tag, or the whitespace that follows one, fails unless it is
        // shorter than buffer. names holds the name of every open element, and a byte more for each.
        this(char[] buffer, char[] names) pure
        {
            assert(buffer.length > cdata_start.length);
            _in = ChunkInput(buffer);
            _names = names;
        }

        // Call next() until it returns none before feeding another chunk or finishing.
        void feed(const(char)[] chunk) pure
        {
            if (_event != XmlEvent.error)
                _in.feed(chunk);
        }
        void finish() pure
        {
            _in.ended = true;
        }
    }

    XmlEvent event() const pure
        => _event;
    const(char)[] prefix() const pure
        => _prefix;
    const(char)[] name() const pure
        => _name;
    const(char)[] text() const pure
        => _content;
    bool cdata() const pure
        => _cdata;
    bool partial() const pure
        => _in_text || !_until.empty;
    int depth() const pure
        => _depth;

    XmlEvent next()
    {
        if (_event == XmlEvent.eof || _event == XmlEvent.error)
            return _event;
        if (_empty_element)
        {
            _empty_element = false;
            return end_element(_name, _prefix);
        }

        while (true)
        {
            const(char)[] t = _in.text;
            if (!_until.empty)
            {
                size_t length = t.findFirst(_until);
                bool found = length < t.length;
                if (found)
                {
                    _in.text = t[length + _until.length .. $];
                    _until = null;
                }
                else
                {
                    if (_in.ended)
                        return fail();
                    length -= overlap(t, _until);
                    _in.text = t[length .. $];
                }
                if (_cdata && (found || length > 0))
                {
                    _content = t[0 .. length];
                    return set(XmlEvent.text);
                }
                if (found || _in.more())
                    continue;
                return starved();
            }

            if (t.empty)
            {
                if (_in.more())
                    continue;
                return _in.ended && _depth == 0 ? set(XmlEvent.eof) : starved();
            }

            if (_in_text || t[0] != '<')
            {
                size_t length = t.findFirst('<');
                bool cut = length == t.length && !_in.ended;
                size_t space = _in_text ? 0 : length - t[0 .. length].trimFront.length;
                bool blank = !_in_text && space == length;
                if (_depth > 0 && _in.too_long(space))
                    return fail();
                if (_depth > 0 && cut)
                {
                    length = whole_references(t);
                    if (_in.too_long(t.length - length))
                        length = t.length;
                }
                if (_depth > 0 && cut && (blank || length == 0))
                {
                    if (_in.more())
                        continue;
                    return starved();
                }
                _in.text = t[length .. $];
                if (_depth == 0 || blank)
                    continue;
                _content = t[0 .. length];
                _cdata = false;
                _in_text = cut;
                return set(XmlEvent.text);
            }

            _cdata = t.startsWith(cdata_start);
            if (_cdata)
            {
                skip_to("]]>", cdata_start.length);
                continue;
            }
            if (t.startsWith("<!--"))
            {
                skip_to("-->", 4);
                continue;
            }
            if (t.startsWith("<?"))
            {
                skip_to("?>", 2);
                continue;
            }

            size_t end = t.length;
            if (!cdata_start.startsWith(t) && !"<!--".startsWith(t))
            {
                if (t[1] == '!')
                {
                    skip_to(">", 2);
                    continue;
                }
                end = tag_end(t);
            }
            if (end == t.length)
            {
                if (_in.more())
                    continue;
                return starved();
            }
            if (_in.too_long(end + 1))
                return fail();

            _in.text = t[end + 1 .. $];
            if (t[1] == '/')
            {
                const(char)[] tag = t[2 .. end];
                const(char)[] prefix, name;
                if (!take_name(tag, prefix, name) || !tag.trimFront.empty)
                    return fail();
                return end_element(name, prefix);
            }

            _empty_element = t[end - 1] == '/';
            _attrs = t[1 .. _empty_element ? end - 1 : end];
            if (!take_name(_attrs, _prefix, _name) || !push_name(_name))
                return fail();
            return set(XmlEvent.start);
        }
    }

    // Attributes of the current start element, lazily scanned.
    auto attributes() const pure
    {
        static struct Range
        {
        nothrow @nogc:
            const(char)[] text;
            XmlAttr front;
            bool empty = true;

            this(const(char)[] attrs) pure
            {
                text = attrs;
                popFront();
            }
            void popFront() pure
            {
                text = text.trimFront;
                empty = text.empty;
                if (empty)
                    return;
                size_t i = 0;
                while (i < text.length && text[i] != '=' && !text[i].is_space)
                    ++i;
                split_name(text[0 .. i], front.prefix, front.name);
                text = text[i .. $].trimFront;
                if (text.empty || text[0] != '=')
                {
                    text = null;
                    empty = true;
                    return;
                }
                text = text[1 .. $].trimFront;
                if (text.empty || (text[0] != '"' && text[0] != '\''))
                {
                    text = null;
                    empty = true;
                    return;
                }
                char quote = text[0];
                text = text[1 .. $];
                size_t q = text.findFirst(quote);
                if (q == text.length)
                {
                    text = null;
                    empty = true;
                    return;
                }
                front.value = text.takeFront(q);
                text = text[1 .. $];
            }
        }
        return Range(_event == XmlEvent.start ? _attrs : null);
    }

    const(char)[] attribute(const(char)[] name) const pure
    {
        foreach (ref a; attributes)
        {
            if (a.name == name)
                return a.value;
        }
        return null;
    }

    static if (is(Input == WholeInput))
    {
        const(char)[] element_text()
        {
            if (_event != XmlEvent.start)
                return null;
            int target = _depth - 1;
            const(char)[] result;
            while (true)
            {
                XmlEvent e = next();
                if (e == XmlEvent.text)
                {
                    if (result.ptr)
                    {
                        fail();
                        return null;
                    }
                    result = _content;
                }
                else if (e == XmlEvent.start)
                    skip();
                else if (e == XmlEvent.end && _depth == target)
                    return result;
                else if (e != XmlEvent.end)
                    return null;
            }
        }

        long element_int()
        {
            const(char)[] t = element_text().trim;
            size_t taken;
            long r = t.parse_int(&taken);
            return taken == t.length && taken > 0 ? r : 0;
        }

        ulong element_uint(uint base = 10)
        {
            const(char)[] t = element_text().trim;
            size_t taken;
            ulong r = t.parse_uint(&taken, base);
            return taken == t.length && taken > 0 ? r : 0;
        }

        bool element_bool()
        {
            const(char)[] t = element_text().trim;
            return t == "true" || t == "1";
        }
    }

    // Skip the remainder of the current element's subtree. After none, call it again to continue.
    XmlEvent skip()
    {
        if (_skip == 0)
        {
            if (_event != XmlEvent.start)
                return _event;
            _skip = cast(ubyte)_depth;
        }
        while (true)
        {
            XmlEvent e = next();
            if (e == XmlEvent.none)
                return e;
            if (e == XmlEvent.error || _depth < _skip)
            {
                _skip = 0;
                return e;
            }
        }
    }

private:
    enum string cdata_start = "<![CDATA[";

    Input _in;
    const(char)[] _attrs;
    const(char)[] _prefix;
    const(char)[] _name;
    const(char)[] _content;
    string _until;                  // reading CDATA, or discarding markup, up to this
    static if (is(Input == WholeInput))
        const(char)[][max_xml_depth] _names;
    else
    {
        char[] _names;              // each ends with a zero, which no name contains
        size_t _names_length;
    }
    int _depth;
    XmlEvent _event;
    ubyte _skip;                    // skipping until the depth is less than this
    bool _empty_element;
    bool _cdata;
    bool _in_text;

    XmlEvent set(XmlEvent e) pure
    {
        _event = e;
        return e;
    }

    XmlEvent fail() pure
    {
        _until = null;
        _in_text = false;
        _in.clear();
        return set(XmlEvent.error);
    }

    XmlEvent starved() pure
        => _in.ended ? fail() : set(XmlEvent.none);

    XmlEvent end_element(const(char)[] name, const(char)[] prefix) pure
    {
        if (_depth == 0 || !pop_name(name))
            return fail();
        _name = name;
        _prefix = prefix;
        return set(XmlEvent.end);
    }

    void skip_to(string terminator, size_t from) pure
    {
        _in.text = _in.text[from .. $];
        _until = terminator;
    }

    bool push_name(const(char)[] name) pure
    {
        if (_depth == max_xml_depth)
            return false;
        static if (is(Input == WholeInput))
            _names[_depth] = name;
        else
        {
            size_t end = _names_length + name.length;
            if (end >= _names.length)
                return false;
            _names[_names_length .. end] = name[];
            _names[end] = 0;
            _names_length = end + 1;
        }
        ++_depth;
        return true;
    }

    bool pop_name(const(char)[] name) pure
    {
        static if (is(Input == WholeInput))
        {
            if (_names[_depth - 1] != name)
                return false;
        }
        else
        {
            if (_names_length <= name.length)
                return false;
            size_t start = _names_length - 1 - name.length;
            if (_names[start .. _names_length - 1] != name || (start > 0 && _names[start - 1] != 0))
                return false;
            _names_length = start;
        }
        --_depth;
        return true;
    }

    // how much of the terminator text ends with
    static size_t overlap(const(char)[] text, const(char)[] terminator) pure
    {
        size_t n = terminator.length - 1;
        if (n > text.length)
            n = text.length;
        while (n > 0 && text[$ - n .. $] != terminator[0 .. n])
            --n;
        return n;
    }

    // the length of text up to a reference that it ends inside
    static size_t whole_references(const(char)[] text) pure
    {
        for (size_t i = text.length; i > 0; --i)
        {
            if (text[i - 1] == ';')
                break;
            if (text[i - 1] == '&')
                return i - 1;
        }
        return text.length;
    }

    // the index of the '>' that closes a tag, or text.length
    static size_t tag_end(const(char)[] text) pure
    {
        for (size_t i = 0; i < text.length; ++i)
        {
            char c = text[i];
            if (c == '>')
                return i;
            if (c == '"' || c == '\'')
                i += 1 + text[i + 1 .. $].findFirst(c);
        }
        return text.length;
    }

    static bool take_name(ref const(char)[] text, out const(char)[] prefix, out const(char)[] name) pure
    {
        size_t i = 0;
        while (i < text.length && is_name_char(text[i]))
            ++i;
        if (i == 0)
            return false;
        split_name(text.takeFront(i), prefix, name);
        return true;
    }

    static void split_name(const(char)[] qname, out const(char)[] prefix, out const(char)[] name) pure
    {
        name = qname;
        prefix = name.split!(':', false, false);
        if (name.empty)
        {
            name = prefix;
            prefix = null;
        }
    }

    static bool is_name_char(char c) pure
        => c.is_alpha || c.is_numeric || c == '_' || c == '-' || c == '.' || c == ':' || c >= 0x80;
}

// Expand entity and character references. A null dst returns the decoded length; dst never needs to be
// longer than src.
ptrdiff_t decode_xml(const(char)[] src, char[] dst) pure
{
    size_t len = 0;
    size_t i = 0;
    while (i < src.length)
    {
        char c = src[i++];
        if (c == '&')
        {
            size_t semi = i;
            while (semi < src.length && src[semi] != ';')
                ++semi;
            if (semi == src.length)
                return -1;
            const(char)[] ent = src[i .. semi];
            i = semi + 1;
            dchar code;
            if (ent == "amp")
                code = '&';
            else if (ent == "lt")
                code = '<';
            else if (ent == "gt")
                code = '>';
            else if (ent == "quot")
                code = '"';
            else if (ent == "apos")
                code = '\'';
            else if (ent.length > 1 && ent[0] == '#')
            {
                size_t taken;
                bool hex = ent[1] == 'x';
                ulong v = ent[(hex ? 2 : 1) .. $].parse_uint(&taken, hex ? 16 : 10);
                if (taken != ent.length - (hex ? 2 : 1))
                    return -1;
                code = cast(dchar)v;
            }
            else
                return -1;

            char[4] utf = void;
            size_t n = uni_convert((&code)[0 .. 1], utf);
            if (n == 0)
                return -1;
            if (dst.ptr)
            {
                if (len + n > dst.length)
                    return -1;
                dst[len .. len + n] = utf[0 .. n];
            }
            len += n;
            continue;
        }
        if (dst.ptr)
        {
            if (len == dst.length)
                return -1;
            dst[len] = c;
        }
        ++len;
    }
    return len;
}

// Serialiser into a caller buffer. length always reports the bytes the document needs, so a null buffer
// measures and an overflowed one is retried larger. Element names must outlive the writer.
struct XmlWriter
{
nothrow @nogc:

    this(char[] buffer) pure
    {
        _buffer = buffer;
    }

    size_t length() const pure
        => _length;
    bool overflow() const pure
        => _length > _buffer.length;
    char[] result() pure
        => overflow ? null : _buffer[0 .. _length];

    void declaration() pure
    {
        put(`<?xml version="1.0" encoding="UTF-8"?>`);
    }

    void open(const(char)[] name) pure
    {
        close_start_tag();
        put('<');
        put(name);
        if (_depth < max_xml_depth)
            _stack[_depth] = name;
        ++_depth;
        _open = true;
    }

    void close() pure
    {
        if (_depth == 0)
            return;
        --_depth;
        if (_open)
        {
            put("/>");
            _open = false;
            return;
        }
        put("</");
        put(_depth < max_xml_depth ? _stack[_depth] : "");
        put('>');
    }

    void element(T)(const(char)[] name, T value) pure
    {
        open(name);
        text(value);
        close();
    }

    void attr(const(char)[] name, const(char)[] value) pure
    {
        if (!_open)
            return;
        put(' ');
        put(name);
        put(`="`);
        escape(value, true);
        put('"');
    }
    void attr(const(char)[] name, long value) pure
    {
        char[24] tmp = void;
        attr(name, tmp[0 .. value.format_int(tmp)]);
    }
    void attr(const(char)[] name, ulong value, uint base = 10) pure
    {
        char[64] tmp = void;
        attr(name, tmp[0 .. value.format_uint(tmp, base)]);
    }
    void attr(const(char)[] name, bool value) pure
    {
        attr(name, value ? "true" : "false");
    }

    void text(const(char)[] value) pure
    {
        close_start_tag();
        escape(value, false);
    }
    void text(long value) pure
    {
        char[24] tmp = void;
        text(tmp[0 .. value.format_int(tmp)]);
    }
    void text(ulong value, uint base = 10) pure
    {
        char[64] tmp = void;
        text(tmp[0 .. value.format_uint(tmp, base)]);
    }
    void text(bool value) pure
    {
        text(value ? "true" : "false");
    }
    void text(double value) pure
    {
        char[32] tmp = void;
        ptrdiff_t n = value.format_float(tmp);
        text(n > 0 ? tmp[0 .. n] : "0");
    }

    void raw(const(char)[] value) pure
    {
        close_start_tag();
        put(value);
    }

private:
    char[] _buffer;
    size_t _length;
    const(char)[][max_xml_depth] _stack;
    int _depth;
    bool _open;

    void close_start_tag() pure
    {
        if (_open)
        {
            put('>');
            _open = false;
        }
    }

    void put(char c) pure
    {
        if (_length < _buffer.length)
            _buffer[_length] = c;
        ++_length;
    }

    void put(const(char)[] s) pure
    {
        if (_length + s.length <= _buffer.length)
            _buffer[_length .. _length + s.length] = s[];
        _length += s.length;
    }

    void escape(const(char)[] s, bool in_attr) pure
    {
        foreach (c; s)
        {
            switch (c)
            {
                case '&':  put("&amp;");  break;
                case '<':  put("&lt;");   break;
                case '>':  put("&gt;");   break;
                case '"':  in_attr ? put("&quot;") : put(c); break;
                default:   put(c);        break;
            }
        }
    }
}


unittest
{
    enum doc = `<?xml version="1.0" encoding="UTF-8"?>
<!-- a DERControl, roughly -->
<DERControl xmlns="urn:ieee:std:2030.5:ns" xmlns:csipaus="https://csipaus.org/ns" href="/derp/1/derc/3" responseRequired='07'>
  <mRID>0123456789ABCDEF0123456789ABCDEF</mRID>
  <description>Export &amp; import &lt;limits&gt; &#x41;&#66;</description>
  <interval><duration>3600</duration><start>1700000000</start></interval>
  <DERControlBase>
    <opModExpLimW><multiplier>3</multiplier><value>1500</value></opModExpLimW>
    <csipaus:opModImpLimW><value>-5</value></csipaus:opModImpLimW>
    <opModEnergize>true</opModEnergize>
  </DERControlBase>
  <note><![CDATA[raw <text> & stuff]]></note>
  <empty/>
</DERControl>`;

    auto r = XmlReader(doc);
    assert(r.next() == XmlEvent.start && r.name == "DERControl" && r.depth == 1);
    assert(r.attribute("href") == "/derp/1/derc/3");
    assert(r.attribute("responseRequired") == "07");
    assert(r.attribute("missing") is null);
    size_t attrs = 0;
    foreach (ref a; r.attributes)
    {
        ++attrs;
        if (a.name == "csipaus")
            assert(a.prefix == "xmlns" && a.value == "https://csipaus.org/ns");
    }
    assert(attrs == 4);

    assert(r.next() == XmlEvent.start && r.name == "mRID");
    assert(r.element_text() == "0123456789ABCDEF0123456789ABCDEF");
    assert(r.event == XmlEvent.end && r.name == "mRID" && r.depth == 1);

    assert(r.next() == XmlEvent.start && r.name == "description");
    const(char)[] raw = r.element_text();
    char[64] buf = void;
    ptrdiff_t n = decode_xml(raw, buf);
    assert(decode_xml(raw, null) == n);
    assert(buf[0 .. n] == "Export & import <limits> AB");

    assert(r.next() == XmlEvent.start && r.name == "interval");
    assert(r.next() == XmlEvent.start && r.name == "duration");
    assert(r.element_int() == 3600);
    assert(r.next() == XmlEvent.start && r.name == "start");
    assert(r.element_uint() == 1700000000);
    assert(r.next() == XmlEvent.end && r.name == "interval");

    assert(r.next() == XmlEvent.start && r.name == "DERControlBase" && r.depth == 2);
    assert(r.next() == XmlEvent.start && r.name == "opModExpLimW");
    r.skip();
    assert(r.event == XmlEvent.end && r.name == "opModExpLimW" && r.depth == 2);
    assert(r.next() == XmlEvent.start && r.prefix == "csipaus" && r.name == "opModImpLimW");
    assert(r.next() == XmlEvent.start && r.name == "value");
    assert(r.element_int() == -5);
    assert(r.next() == XmlEvent.end && r.prefix == "csipaus" && r.name == "opModImpLimW");
    assert(r.next() == XmlEvent.start && r.name == "opModEnergize");
    assert(r.element_bool());
    assert(r.next() == XmlEvent.end && r.name == "DERControlBase");

    assert(r.next() == XmlEvent.start && r.name == "note");
    assert(r.next() == XmlEvent.text && r.cdata && r.text == "raw <text> & stuff");
    assert(r.next() == XmlEvent.end);
    assert(r.next() == XmlEvent.start && r.name == "empty");
    assert(r.next() == XmlEvent.end && r.name == "empty");
    assert(r.next() == XmlEvent.end && r.name == "DERControl" && r.depth == 0);
    assert(r.next() == XmlEvent.eof);
    assert(r.next() == XmlEvent.eof);

    // however the document is cut, it reads the same
    foreach (cut_doc; [doc, "<a> x &amp;&#x41; <![CDATA[]]]]>]<!-->-- --->y<!DOCTYPE z>\n</a>", "<a><b c='>/'/></a >", "<a>]]<![CDATA[x]]</a>", "<a><b></a>", "<a>\n", "<ab><b></ab></b>", "<a> &", "<a>  &amp; & b"])
    {
        uint whole = digest(cut_doc, cut_doc.length, cut_doc.length);
        foreach (i; 0 .. cut_doc.length + 1)
        {
            assert(digest(cut_doc, i, cut_doc.length) == whole);
            assert(digest(cut_doc, i, 1) == whole);
        }
    }

    // a skipped subtree resumes too, and what the buffers cannot hold fails wherever it is cut
    {
        char[32] carry = void;
        char[16] names = void;
        auto s = XmlStreamReader(carry, names);
        s.feed("<a><b><c>text");
        assert(s.next() == XmlEvent.start && s.next() == XmlEvent.start && s.skip() == XmlEvent.none);
        s.feed("</c></b");
        assert(s.skip() == XmlEvent.none);
        s.feed("><d/></a>");
        assert(s.skip() == XmlEvent.end && s.name == "b" && s.depth == 1);
        assert(s.next() == XmlEvent.start && s.name == "d");

        static struct Limit
        {
            string doc;
            bool fits;
        }
        enum space = "                                        ";
        static immutable Limit[17] limits = [
            Limit("<a b='01234567890123456789012'/>", false),
            Limit("<a b='0123456789012345678901'/>", true),
            Limit("<a>" ~ space[0 .. 32] ~ "x</a>", false),
            Limit("<a>" ~ space ~ "x</a>", false),
            Limit("<a>" ~ space[0 .. 31] ~ "x</a>", true),
            Limit("<a>" ~ space[0 .. 31] ~ "&amp;</a>", true),
            Limit("<a>" ~ space[0 .. 32] ~ "</a>", false),
            Limit("<a>" ~ space ~ "</a>", false),
            Limit("<a>" ~ space[0 .. 31] ~ "</a>", true),
            Limit("<a>x" ~ space ~ "</a>", true),
            Limit("<a>&#x0000000000000000000000000000000041; &amp</a>", true),
            Limit(space ~ "<a/>" ~ space, true),
            Limit("<abcdefghijklmno/>", true),
            Limit("<abcdefghijklmnop/>", false),
            Limit("<abcdefg><abcdefg/></abcdefg>", true),
            Limit("<abcdefg><abcdefgh/></abcdefg>", false),
            Limit("<a><b/><b/><b/><b/><b/><b/><b/><b/></a>", true),
        ];
        foreach (ref limit; limits)
        {
            uint uncut = digest(limit.doc, limit.doc.length, 1, carry, names);
            assert((uncut == digest(limit.doc, limit.doc.length, 1)) == limit.fits, limit.doc);
            foreach (i; 0 .. limit.doc.length)
            {
                assert(digest(limit.doc, i, limit.doc.length, carry, names) == uncut, limit.doc);
                assert(digest(limit.doc, i, 1, carry, names) == uncut, limit.doc);
            }
        }
    }

    // two names with the same 32-bit FNV-1a hash
    assert(XmlReader("<costarring></liquid>").skip_all() == XmlEvent.error);
    assert(digest("<costarring></liquid>", 4, 1) == digest("<costarring></l>", 4, 1));

    // malformed documents fail rather than crash
    assert(XmlReader("<a><b></a>").skip_all() == XmlEvent.error);
    assert(XmlReader("<a>").skip_all() == XmlEvent.error);
    assert(XmlReader("<a x='1></a>").skip_all() == XmlEvent.error);
    assert(XmlReader("<!-- unterminated").skip_all() == XmlEvent.error);
    assert(XmlReader("<a><![CDATA[x]]</a>").skip_all() == XmlEvent.error);
    assert(XmlReader("junk before <a/>").skip_all() == XmlEvent.eof);
    assert(decode_xml("&bogus;", null) == -1);
    assert(decode_xml("&#x110000;", null) == -1);
    assert(decode_xml("a&amp", null) == -1);

    char[3 * (max_xml_depth + 1)] deep = void;
    foreach (i; 0 .. max_xml_depth + 1)
        deep[i * 3 .. i * 3 + 3] = "<a>";
    assert(XmlReader(deep[]).skip_all() == XmlEvent.error);

    // writer
    char[256] out_buf = void;
    auto w = XmlWriter(out_buf);
    w.declaration();
    w.open("Response");
    w.attr("xmlns", "urn:ieee:std:2030.5:ns");
    w.attr("count", 2L);
    w.element("subject", "0123ABCD");
    w.open("status");
    w.text(ulong(255), 16);
    w.close();
    w.element("ok", true);
    w.element("note", `a<b>&"c"`);
    w.open("empty");
    w.attr("q", `x"y`);
    w.close();
    w.close();
    enum expect = `<?xml version="1.0" encoding="UTF-8"?><Response xmlns="urn:ieee:std:2030.5:ns" count="2"><subject>0123ABCD</subject><status>FF</status><ok>true</ok><note>a&lt;b&gt;&amp;"c"</note><empty q="x&quot;y"/></Response>`;
    assert(!w.overflow && w.result == expect);

    auto measure = XmlWriter(null);
    measure.open("a");
    measure.element("b", 1L);
    measure.close();
    assert(measure.overflow && measure.length == `<a><b>1</b></a>`.length);

    // round trip
    auto rt = XmlReader(w.result);
    assert(rt.next() == XmlEvent.start && rt.name == "Response" && rt.attribute("count") == "2");
    assert(rt.next() == XmlEvent.start && rt.name == "subject" && rt.element_text() == "0123ABCD");
    assert(rt.next() == XmlEvent.start && rt.element_uint(16) == 255);
    assert(rt.next() == XmlEvent.start && rt.element_bool());
    assert(rt.next() == XmlEvent.start && rt.name == "note");
    n = decode_xml(rt.element_text(), buf);
    assert(buf[0 .. n] == `a<b>&"c"`);

    foreach (split_doc; ["<value>12<!--x-->34</value>", "<value>12<?pi x?>34</value>", "<value>12<![CDATA[34]]></value>"])
    {
        auto scalar = XmlReader(split_doc);
        assert(scalar.next() == XmlEvent.start);
        assert(scalar.element_int() == 0);
        assert(scalar.event == XmlEvent.error && scalar.next() == XmlEvent.error);
    }

    foreach (base; 2 .. 37)
    {
        char[64] digits = void;
        auto count = ulong.max.format_uint(digits, base);
        auto numbers = XmlWriter(out_buf);
        numbers.open("n");
        numbers.attr("v", ulong.max, base);
        numbers.text(ulong.max, base);
        numbers.close();
        assert(!numbers.overflow);
        auto parsed = XmlReader(numbers.result);
        assert(parsed.next() == XmlEvent.start);
        assert(parsed.attribute("v") == digits[0 .. count]);
        assert(parsed.element_uint(base) == ulong.max);
    }
}

version (unittest)
{
    XmlEvent skip_all(ref XmlReader r)
    {
        XmlEvent e;
        do
            e = r.next();
        while (e != XmlEvent.eof && e != XmlEvent.error);
        return e;
    }

    // a hash of the events of a document fed as its first 'cut' bytes and then in steps, with the
    // fragments of each text joined
    uint digest(const(char)[] doc, size_t cut, size_t step)
    {
        char[128] carry = void;
        char[64] names = void;
        return digest(doc, cut, step, carry, names);
    }

    uint digest(const(char)[] doc, size_t cut, size_t step, char[] carry, char[] names)
    {
        import urt.hash : fnv1a;

        auto r = XmlStreamReader(carry, names);
        uint h = fnv1a(null);
        void add(const(char)[] s)
        {
            h = fnv1a(cast(const(ubyte)[])s, h);
        }
        bool joining;
        while (true)
        {
            XmlEvent e = r.next();
            if (e == XmlEvent.none)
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
            if (e == XmlEvent.error || e == XmlEvent.eof)
                return h * 31 + e;
            if (!joining)
                h = h * 31 + e;
            joining = r.partial;
            if (e == XmlEvent.text)
            {
                add(r.text);
                if (!joining)
                    add(r.cdata ? "c" : "t");
                continue;
            }
            add(r.prefix);
            add(r.name);
            foreach (ref a; r.attributes)
            {
                add(a.name);
                add(a.value);
            }
        }
    }
}
