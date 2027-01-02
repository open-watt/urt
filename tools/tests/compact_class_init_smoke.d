module compact_class_init_smoke;

import urt.lifetime : emplace;

class Empty
{
    size_t value;
    size_t get() nothrow @nogc { return value; }
}

class Defaults
{
    size_t value = 0x1234;
    const(char)* text = "compact".ptr;
    ubyte[0x900] gap;
    size_t distant = 0x4321;
    ubyte tail = 0x57;

    this() nothrow @nogc
    {
        if (value == 0x1234 && tail == 0x57 && text[0] == 'c')
            value += 1;
    }

    size_t get() nothrow @nogc { return value; }
}

pragma(inline, false)
size_t read_default(Defaults object) nothrow @nogc
{
    return object.get();
}

extern(C) int main() nothrow @nogc
{
    enum size = __traits(classInstanceSize, Defaults);
    align(__traits(classInstanceAlignment, Defaults)) ubyte[size + 1] buf = void;
    buf[size] = 0xa5;
    auto object = emplace!Defaults(cast(Defaults) buf.ptr);
    if (buf[size] != 0xa5 || object.tail != 0x57 || object.distant != 0x4321 || read_default(object) != 0x1235)
        return 1;

    enum empty_size = __traits(classInstanceSize, Empty);
    align(__traits(classInstanceAlignment, Empty)) ubyte[empty_size] empty = void;
    auto zeros = emplace!Empty(cast(Empty) empty.ptr);
    return zeros.get() != 0;
}
