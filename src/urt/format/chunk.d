module urt.format.chunk;

import urt.array : empty;
import urt.mem : memmove;

nothrow @nogc:


// The unread text of a tokenizer that has its whole document. It answers as a spent ChunkInput does, so
// the resuming paths of a tokenizer compile away.
struct WholeInput
{
pure nothrow @nogc:

    const(char)[] text;
    enum ended = true;

    bool more() const
        => false;
    bool too_long(size_t) const
        => false;
    void clear()
    {
        text = null;
    }
}

// The unread text of a tokenizer whose document arrives in chunks. Text is read in place; the buffer
// only assembles a token that a chunk boundary cut, so it bounds how long such a token can be.
struct ChunkInput
{
pure nothrow @nogc:

    const(char)[] text;
    bool ended;     // nothing follows text

    this(char[] buffer)
    {
        _buffer = buffer;
    }

    void feed(const(char)[] chunk)
    {
        assert(_next.empty, "the previous chunk has not been read");
        if (text.empty)
            text = chunk;
        else
            _next = chunk;
    }

    // Extends text, which a token has outrun. False when the chunk is spent, with text safe to keep
    // until the next one, or when the token outgrew the buffer, which ends the input.
    bool more()
    {
        if (text.empty)
        {
            text = _next;
            _next = null;
            return !text.empty;
        }
        if (too_long(text.length))
            ended = true;
        if (ended)
            return false;

        size_t kept = text.length;
        size_t taken = _buffer.length - kept;
        if (taken > _next.length)
            taken = _next.length;
        memmove(_buffer.ptr, text.ptr, kept);
        _buffer[kept .. kept + taken] = _next[0 .. taken];
        _next = _next[taken .. $];
        text = _buffer[0 .. kept + taken];
        return taken > 0;
    }

    // whether a token could not be assembled if it were cut, so that where the cuts fall never matters
    bool too_long(size_t length) const
        => length >= _buffer.length;

    void clear()
    {
        text = null;
        _next = null;
    }

private:
    const(char)[] _next;
    char[] _buffer;
}
