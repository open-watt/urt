module urt.typereg;

// One record per registered type. Identity is the NAME; type_id is a process-local
// accelerator - never persisted, never wired.

import urt.attribute : fast_data, fast_rodata;
import urt.conv;
import urt.endian : can_reverse_endian, reverse_endian;
import urt.hash : fnv1a;
import urt.internal.traits : hasIndirections, hasElaborateAssign, hasElaborateMove;
import urt.lifetime;
import urt.string.format : FormatArg, formatValue, has_custom_stringifier;
import urt.traits : is_trivial, Unqual;
import urt.variant : EmbedUserType, ValidUserType, Variant;

nothrow @nogc:


struct TypeDetails
{
    const(char)[] name;
    uint type_id;
    uint super_type_id;
    ushort size;
    ubyte alignment;
    bool embedded;          // registrar's contract: type_id is 16-bit folded and Variant may store inline
                            // (not derivable from size/align: registry-native ids are unfolded hashes)
    bool pod;
    bool text_round_trip;   // stringify works in both directions, so the value survives a text wire
    void function(void* src, void* dst, bool move) nothrow @nogc copy_emplace;
    void function(void* val) nothrow @nogc destroy;
    ptrdiff_t function(void* val, char[] buffer, bool do_format, const(char)[] format_spec, const(FormatArg)[] format_args) nothrow @nogc stringify;
    int function(const void* a, const void* b, int type) pure nothrow @nogc cmp;
    ptrdiff_t function(void* val, void[] buffer, bool do_serialise) nothrow @nogc serialise;
    bool function(void* val, ref Variant var, bool to_variant) nothrow @nogc variant;   // null = structural boxing (type_id + payload)
    void function(const(void)* src, void* dst) nothrow @nogc byte_reverse;              // src == dest is allowed
}

bool binary_representable(ref const TypeDetails td) pure
    => td.pod || td.serialise !is null;

// aggregates name themselves with `enum type_name = "..."`; these appear in schema and containers
template type_name_of(T)
{
    static if (is(typeof(T.type_name) : const(char)[]))
        enum type_name_of = T.type_name;
    else
        enum type_name_of = T.stringof;
}

// LDC can fold registration into static initializers. Beken's fast data is cleared at boot.
version (Beken)
    private enum registry_data;
else
    private alias registry_data = fast_data;

@registry_data __gshared immutable(TypeDetails)*[32] g_type_details;
@registry_data __gshared ushort g_num_type_details = 0;

typeof(g_type_details)* type_details() => &g_type_details;
ushort num_type_details() => g_num_type_details;

ushort register_type_record(TypeDetails td)
{
    static __gshared TypeDetails[g_type_details.length] records;
    ushort index = g_num_type_details;
    assert(index < records.length, "Too many user types!");
    records[index] = td;
    return register_type_details(cast(immutable(TypeDetails)*)&records[index]);
}


ref immutable(TypeDetails) find_type_details(uint type_id) pure
{
    auto tds = (cast(immutable(typeof(g_type_details)*) function() pure nothrow @nogc)&type_details)();
    ushort count = (cast(ushort function() pure nothrow @nogc)&num_type_details)();
    foreach (td; (*tds)[0 .. count])
    {
        if (td.type_id == type_id)
            return *td;
    }
    assert(false, "TypeDetails not found!");
}

immutable(TypeDetails)* find_type_by_name(const(char)[] name) pure
{
    auto tds = (cast(immutable(typeof(g_type_details)*) function() pure nothrow @nogc)&type_details)();
    ushort count = (cast(ushort function() pure nothrow @nogc)&num_type_details)();
    foreach (td; (*tds)[0 .. count])
    {
        if (td.name == name)
            return td;
    }
    return null;
}

ref immutable(TypeDetails) get_type_details(uint index) pure
{
    auto tds = (cast(immutable(typeof(g_type_details)*) function() pure nothrow @nogc)&type_details)();
    debug assert(index < g_num_type_details);
    return *(*tds)[index];
}

// Module constructors force ModuleInfo; CRT constructors register without it.
template register_type(T, string type_name = type_name_of!T)
{
    pragma(crt_constructor)
    void register()
    {
        @fast_rodata static immutable details = TypeRecordFor!(T, fnv1a(cast(const(ubyte)[])type_name), 0, false, type_name);
        register_type_details(&details);
    }
    alias register_type = void;
}

// identity for Variant-integrated types: embeddable types fold to 16 bits so Variant can
// store the id inline (the registrar's contract on TypeDetails.embedded)
template UserTypeId(T)
{
    enum uint Hash = fnv1a(cast(const(ubyte)[])T.stringof); // maybe this isn't a good enough hash?
    static if (!EmbedUserType!T)
        enum uint UserTypeId = Hash;
    else
        enum ushort UserTypeId = cast(ushort)Hash ^ (Hash >> 16);
}

template TypeDetailsFor(T)
    if (is(Unqual!T == T) && (is(T == struct) || is(T == class)))
{
    static if (is(T == class) && is(T S == super))
    {
        alias Super = Unqual!S;
        static if (!is(Super == Object))
        {
            alias dummy = MakeTypeDetails!Super;
            enum SuperTypeId = UserTypeId!Super;
        }
        else
            enum ushort SuperTypeId = 0;
    }
    else
        enum ushort SuperTypeId = 0;

    enum TypeDetailsFor = TypeRecordFor!(T, UserTypeId!T, SuperTypeId, EmbedUserType!T);
}

// instantiate anywhere to register T's Variant-integrated details at startup
template MakeTypeDetails(T)
{
    static assert(is(Unqual!T == T), "Only instantiate for mutable types");

    // TODO: we can probably NOT do this for class types, and just use RTTI instead...
    pragma(crt_constructor)
    void register()
    {
        @fast_rodata static immutable details = TypeDetailsFor!T;
        register_type_details(&details);
    }

    alias MakeTypeDetails = void;
}

ushort type_detail_index(T)() pure
    if (ValidUserType!T)
{
    ushort count = (cast(ushort function() pure nothrow @nogc)&num_type_details)();
    foreach (ushort i; 0 .. count)
        if (get_type_details(i).type_id == UserTypeId!T)
            return i;
    assert(false, "Why wasn't the type registered?");
}

template TypeRecordFor(T, uint type_id, uint super_type_id, bool embedded, string type_name = type_name_of!T)
    if (is(Unqual!T == T) && (is(T == struct) || is(T == class)))
{
    static if (!is(T == class))
    {
        static void move_emplace_impl(void* src, void* dst, bool move) nothrow @nogc
        {
            if (move)
                moveEmplace(*cast(T*)src, *cast(T*)dst);
            else
            {
                static if (is_trivial!T)
                    *cast(T*)dst = *cast(T*)src;
                else static if (__traits(compiles, emplace(cast(T*)dst, *cast(T*)src)))
                    emplace(cast(T*)dst, *cast(T*)src);
                else
                    assert(false, "Can't copy " ~ T.stringof);
            }
        }
        enum move_emplace = &move_emplace_impl;
    }
    else
        enum move_emplace = null;

    static if (!is_trivial!T && is(typeof(destroy!(false, T))))
    {
        static void destroy_impl(void* val) nothrow @nogc
        {
            destroy!false(*cast(T*)val);
        }
        enum destroy_fun = &destroy_impl;
    }
    else
        enum destroy_fun = null;

    static if (has_custom_stringifier!T && __traits(hasMember, T, "fromString") && is(typeof(parse!T)))
        enum text_round_trip = true;
    else
        enum text_round_trip = false;

    static ptrdiff_t stringify(void* val, char[] buffer, bool do_format, const(char)[] format_spec, const(FormatArg)[] format_args) nothrow @nogc
    {
        if (do_format)
        {
            static if (__traits(compiles, { formatValue(*cast(const T*)val, buffer, format_spec, format_args); }))
                return formatValue(*cast(const T*)val, buffer, format_spec, format_args);
            else
                return -1;
        }
        else
        {
            static if (is(typeof(parse!T)))
                return buffer.parse!T(*cast(T*)val);
            else
                return -1;
        }
    }

    int compare(const void* pa, const void* pb, int type) pure nothrow @nogc
    {
        ref const T a = *cast(const T*)pa;
        ref const T b = *cast(const T*)pb;
        switch (type)
        {
            case 0:
                static if (is(T == class) || is(T == U*, U) || is(T == V[], V))
                {
                    if (pa is pb)
                        return 0;
                }
                static if (__traits(compiles, { a.opCmp(b); }))
                    return a.opCmp(b);
                else static if (__traits(compiles, { b.opCmp(a); }))
                    return -b.opCmp(a);
                else static if (is(T == class))
                {
                    ptrdiff_t r = cast(ptrdiff_t)pa - cast(ptrdiff_t)pb;
                    return r < 0 ? -1 : r > 0 ? 1 : 0;
                }
                else
                    assert(false, "No comparison!"); // TODO: hash or stringify the values and order that way?
            case 1:
                static if (is(T == class) || is(T == U*, U) || is(T == V[], V))
                {
                    if (pa is pb)
                        return 1;
                }
                static if (__traits(compiles, { a.opEquals(b); }))
                    return a.opEquals(b);
                else static if (__traits(compiles, { b.opEquals(a); }))
                    return b.opEquals(a);
                else static if (!is(T == class) && !is(T == U*, U) && !is(T == V[], V))
                    return a == b ? 1 : 0;
                else
                    return 0;
            case 2:
                return pa is pb ? 1 : 0;
            default:
                assert(false);
        }
    }

    enum pod = !is(T == class) && is_trivial!T && !hasIndirections!T;

    static if (__traits(hasMember, T, "serialise") && __traits(hasMember, T, "deserialise"))
    {
        static ptrdiff_t serialise_impl(void* val, void[] buffer, bool do_serialise) nothrow @nogc
            => do_serialise ? (cast(const(T)*)val).serialise(buffer)
                            : (cast(T*)val).deserialise(buffer);
        enum ser_fun = &serialise_impl;
    }
    else
        enum ser_fun = null;

    static if (__traits(hasMember, T, "to_variant") && __traits(hasMember, T, "from_variant"))
    {
        static bool variant_impl(void* val, ref Variant var, bool to_variant) nothrow @nogc
        {
            if (to_variant)
            {
                var = (cast(const(T)*)val).to_variant();
                return true;
            }
            return T.from_variant(var, *cast(T*)val);
        }
        enum var_fun = &variant_impl;
    }
    // the guard must not instantiate Variant machinery: records are built from inside
    // Variant's own ctor, and an eager compiles-check on it collapses under the cycle
    else static if (!is(T == class) && ValidUserType!T && !hasIndirections!T &&
                    __traits(compiles, (ref T a, ref T b) nothrow @nogc { b = a; }))
    {
        static bool variant_default(void* val, ref Variant var, bool to_variant) nothrow @nogc
        {
            import urt.time : DateTime, MonoTime;
            static if (pod && EmbedUserType!T && !hasElaborateAssign!T && !hasElaborateMove!T &&
                       !is(T == DateTime) && !is(T == MonoTime))
            {
                alias registered = MakeTypeDetails!T;
                return convert_embedded_pod(val, var, UserTypeId!T, T.sizeof, to_variant);
            }
            else
            {
                if (to_variant)
                {
                    var = Variant(*cast(T*)val);
                    return true;
                }
                if (!var.isUser!T)
                    return false;
                *cast(T*)val = var.asUser!T;
                return true;
            }
        }
        enum var_fun = &variant_default;
    }
    else
        enum var_fun = null;

    static if (pod && ser_fun is null && can_reverse_endian!T)
    {
        static void byte_swap_impl(const(void)* src, void* dst) nothrow @nogc
        {
            reverse_endian(*cast(const(T)*)src, *cast(T*)dst);
        }
        enum swap_fun = &byte_swap_impl;
    }
    else
        enum swap_fun = null;

    enum TypeRecordFor = TypeDetails(type_name, type_id, super_type_id, T.sizeof, T.alignof,
                                     embedded, pod, text_round_trip, move_emplace, destroy_fun,
                                     &stringify, &compare, ser_fun, var_fun, swap_fun);
}


private:

bool convert_embedded_pod(void* value, ref Variant variant, ushort id, size_t size, bool to_variant)
{
    import urt.mem : memcpy;
    if (to_variant)
    {
        Variant boxed;
        boxed.alloc = id;
        boxed.flags = Variant.Flags.User;
        boxed.flags |= Variant.Flags.Embedded;
        memcpy(boxed.embed.ptr, value, size);
        move(boxed, variant);
        return true;
    }
    if (!variant.isUserType || variant.alloc != id)
        return false;
    debug
    {
        size_t dst = cast(size_t)value;
        size_t src = cast(size_t)variant.embed.ptr;
        assert((dst < src ? src - dst : dst - src) >= size, "Embedded POD unboxing requires separate storage");
    }
    memcpy(value, variant.embed.ptr, size);
    return true;
}


unittest
{
    static struct Vec2 { int x, y; }
    static struct Boxed { int* p; }

    enum r = TypeRecordFor!(Vec2, fnv1a(cast(const(ubyte)[])"vec2"), 0, false, "vec2");
    static assert(r.pod && r.size == 8 && r.name == "vec2");
    static assert(!TypeRecordFor!(Boxed, 1, 0, false).pod);

    ushort i = register_type_record(r);
    assert(&get_type_details(i) is &find_type_details(r.type_id));
    assert(find_type_by_name("vec2") !is null);
    assert(find_type_by_name("vec2").size == 8);
    assert(find_type_by_name("no-such-type") is null);

    // memcpy-is-canonical for pods: no serialise handler, no destructor, trivial copy
    assert(r.serialise is null && r.destroy is null);
    assert(binary_representable(r));

    static assert(!r.text_round_trip);

    static struct Stamp
    {
        int v;
        ptrdiff_t toString(char[] buffer, const(char)[], const(FormatArg)[]) const nothrow @nogc
            => formatValue(v, buffer, null, null);
        ptrdiff_t fromString(const(char)[] s) nothrow @nogc
            => s.parse!int(v);
    }
    static assert(TypeRecordFor!(Stamp, 2, 0, false).text_round_trip);

    static struct InvalidStamp
    {
        int v;
        const(char)[] toString() const nothrow @nogc => null;
        ptrdiff_t fromString(const(char)[] s) nothrow @nogc
            => s.parse!int(v);
    }
    static assert(!TypeRecordFor!(InvalidStamp, 3, 0, false).text_round_trip);

    // a non-pod without a serialise pair has no binary form; declaring the pair restores it
    // and a `type_name` member names the type without registration-site strings
    static struct Blob
    {
    nothrow @nogc:
        enum type_name = "blob";
        int* data;
        ptrdiff_t serialise(void[] buffer) const { return 0; }
        ptrdiff_t deserialise(const(void)[] buffer) { return 0; }
    }
    enum b = TypeRecordFor!(Blob, 2, 0, false);
    static assert(b.name == "blob");
    static assert(!b.pod && b.serialise !is null);
    assert(binary_representable(b));
    assert(!binary_representable(TypeRecordFor!(Boxed, 1, 0, false)));

    // byte_reverse: synthesised member-recursive flip for pods; encoding owners get null
    static assert(r.byte_reverse !is null);
    static assert(b.byte_reverse is null);                                   // serialise pair owns encoding
    static assert(TypeRecordFor!(Boxed, 1, 0, false).byte_reverse is null);  // not a pod
    Vec2 v2 = Vec2(0x01020304, 0x0A0B0C0D);
    r.byte_reverse(&v2, &v2);
    assert(v2.x == 0x04030201 && v2.y == 0x0D0C0B0A);
    Vec2 v2out;
    r.byte_reverse(&v2, &v2out);
    assert(v2out == Vec2(0x01020304, 0x0A0B0C0D));

    // variant marshal override: boxed surface differs from payload
    static struct Ident
    {
    nothrow @nogc:
        uint id;
        Variant to_variant() const
            => Variant(long(id));
        static bool from_variant(ref const Variant v, out Ident result)
        {
            if (!v.isNumber)
                return false;
            result.id = cast(uint)v.asLong;
            return true;
        }
    }
    enum idr = TypeRecordFor!(Ident, 3, 0, false, "ident");
    static assert(idr.variant !is null);

    // no override: a synthesised structural marshal boxes the payload as itself
    static assert(r.variant !is null);
    Vec2 vv = Vec2(3, 4);
    Variant vb;
    assert(r.variant(&vv, vb, true));
    assert(vb.isUser!Vec2);
    assert(find_type_details(vb.userType).size == Vec2.sizeof);
    assert(r.variant(vb.user_ptr, vb, true));
    Vec2 vback;
    assert(r.variant(&vback, vb, false) && vback == vv);
    vb = Variant(42);
    assert(!r.variant(&vback, vb, false) && vback == vv);

    Ident src = Ident(42);
    Variant boxed;
    assert(idr.variant(&src, boxed, true));
    assert(boxed.isNumber && boxed.asLong == 42);
    Ident back;
    assert(idr.variant(&back, boxed, false));
    assert(back.id == 42);
}


private:

ushort register_type_details(immutable(TypeDetails)* td)
{
    assert(g_num_type_details < g_type_details.length, "Too many user types!");
    g_type_details[g_num_type_details] = td;
    return g_num_type_details++;
}
