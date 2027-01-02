module urt.array;

import urt.lifetime : move, emplace, moveEmplace;
import urt.mem : memcpy, memmove, memset;
import urt.mem.alloc;
import urt.traits : is_some_char, is_primitive, is_trivial, Unqual;

nothrow @nogc:

// TODO: remove these, the tree still calls them
alias beginsWith = begins_with;
alias endsWith = ends_with;
alias findFirst = find_first;
alias findLast = find_last;
alias popBack = pop_back;
alias popFront = pop_front;
alias takeBack = take_back;
alias takeFront = take_front;


enum Alloc_T { Value }
alias Alloc = Alloc_T.Value;
enum Concat_T { Value }
alias Concat = Concat_T.Value;
enum Reserve_T { Value }
alias Reserve = Reserve_T.Value;


bool begins_with(T, U)(const(T)[] arr, U[] rh) pure
    => rh.length <= arr.length && arr[0 .. rh.length] == rh[];

bool ends_with(T, U)(const(T)[] arr, U[] rh) pure
    => rh.length <= arr.length && arr[$ - rh.length .. $] == rh[];

//Slice<T> take(ptrdiff_t n)
//Slice<T> drop(ptrdiff_t n)

bool empty(T)(const T[] arr) pure
{
    return arr.length == 0;
}

bool empty(T, K)(ref const T[K] arr) pure
{
    return arr.length == 0;
}

ref inout(T) pop_front(T)(ref inout(T)[] arr) pure
{
    debug assert(arr.length > 0);
    arr = arr.ptr[1..arr.length];
    return arr.ptr[-1];
}

ref inout(T) pop_back(T)(ref inout(T)[] arr) pure
{
    debug assert(arr.length > 0);
    arr = arr.ptr[0..arr.length - 1];
    return arr.ptr[arr.length];
}

inout(T)[] take_front(T)(ref inout(T)[] arr, size_t count) pure
{
    debug assert(count <= arr.length);
    inout(T)[] t = arr.ptr[0 .. count];
    arr = arr.ptr[count .. arr.length];
    return t;
}

ref inout(T)[N] take_front(size_t N, T)(ref inout(T)[] arr) pure
{
    debug assert(N <= arr.length);
    inout(T)* t = arr.ptr;
    arr = arr.ptr[N .. arr.length];
    return t[0..N];
}

inout(T)[] take_back(T)(ref inout(T)[] arr, size_t count) pure
{
    debug assert(count <= arr.length);
    inout(T)[] t = arr.ptr[arr.length - count .. arr.length];
    arr = arr.ptr[0 .. arr.length - count];
    return t;
}

ref inout(T)[N] take_back(size_t N, T)(ref inout(T)[] arr) pure
{
    debug assert(N <= arr.length);
    inout(T)* t = arr.ptr + arr.length - N;
    arr = arr.ptr[0 .. arr.length - N];
    return t[0..N];
}

// TODO: I'd like it if these only had one arg (T) somehow...
size_t find_first(T, U)(const(T)[] arr, auto ref const U el)
    if (!is_some_char!T)
{
    size_t i = 0;
    while (i < arr.length && !arr[i].el_cmp(el))
        ++i;
    return i;
}

// TODO: I'd like it if these only had one arg (T) somehow...
size_t find_last(T, U)(const(T)[] arr, auto ref const U el)
    if (!is_some_char!T)
{
    ptrdiff_t last = arr.length-1;
    while (last >= 0 && !arr[last].el_cmp(el))
        --last;
    return last < 0 ? arr.length : last;
}

// TODO: I'd like it if these only had one arg (T) somehow...
size_t find_first(T, U)(const(T)[] arr, U[] seq)
    if (!is_some_char!T)
{
    if (seq.length == 0)
        return 0;
    if (arr.length < seq.length)
        return arr.length;
    size_t i = 0;
    for (; i <= arr.length - seq.length; ++i)
    {
        if (arr[i .. i + seq.length] == seq[])
            return i;
    }
    return arr.length;
}

// TODO: I'd like it if these only had one arg (T) somehow...
size_t find_last(T, U)(const(T)[] arr, U[] seq)
    if (!is_some_char!T)
{
    if (seq.length == 0)
        return arr.length;
    if (arr.length < seq.length)
        return arr.length;
    ptrdiff_t i = arr.length - seq.length;
    for (; i >= 0; --i)
    {
        if (arr[i .. i + seq.length] == seq[])
            return i;
    }
    return arr.length;
}

size_t find_first(T)(const(T)[] arr, bool delegate(ref const T) nothrow @nogc pred)
    if (!is_some_char!T)
{
    size_t i = 0;
    while (i < arr.length && !pred(arr[i]))
        ++i;
    return i;
}

bool contains(T, U)(const(T)[] arr, auto ref const U el, size_t *index = null)
    if (!is_some_char!T)
{
    size_t i = find_first(arr, el);
    if (i == arr.length)
        return false;
    if (index)
        *index = i;
    return true;
}

bool contains(T, U)(const(T)[] arr, U[] seq, size_t *index = null)
    if (!is_some_char!T)
{
    size_t i = find_first(arr, seq);
    if (i == arr.length)
        return false;
    if (index)
        *index = i;
    return true;
}

bool contains(T)(const(T)[] arr, bool delegate(ref const T) nothrow @nogc pred, size_t *index = null)
    if (!is_some_char!T)
{
    size_t i = find_first(arr, pred);
    if (i == arr.length)
        return false;
    if (index)
        *index = i;
    return true;
}

ptrdiff_t index_of_element(T, U)(const(T)[] arr, const(U)* el)
{
    if (el < arr.ptr || el >= arr.ptr + arr.length)
        return -1;
    return el - arr.ptr;
}

inout(T)* search(T)(inout(T)[] arr, bool delegate(ref const T) nothrow @nogc pred)
{
    foreach (ref e; arr)
    {
        if (pred(e))
            return &e;
    }
    return null;
}

private enum is_byte_copy_type(T) = is(T == ubyte) || is(T == byte) || is(T == char) || is(T == void);
private enum byte_copy_compatible(T, U) = is_byte_copy_type!(Unqual!T) && is_byte_copy_type!U;

pragma(inline, true)
U[] copy_to(T, U)(T[] arr, U[] dest)
{
    static assert(!is(T == shared) && !is(U == shared), "shared memory cannot be copied");
    assert(dest.length >= arr.length);
    U[] prefix = dest.ptr[0 .. arr.length];
    static if (is(Unqual!T == U))
        _d_arrayassign_unchecked(prefix, arr);
    else
    {
        static if (byte_copy_compatible!(T, U))
        {
            if (!__ctfe)
            {
                memcpy(prefix.ptr, arr.ptr, arr.length);
                return prefix;
            }
        }
        foreach (i, ref e; arr)
            prefix[i] = e;
    }
    return prefix;
}

U[] move_to(T, U)(T[] arr, U[] dest)
{
    static assert(!is(T == shared) && !is(U == shared), "shared memory cannot be moved");
    static if (!is(T == U) && ((is_trivial!T && is(Unqual!T == U)) || byte_copy_compatible!(T, U)))
    {
        pragma(inline, true);
        return copy_to(arr, dest);
    }
    else
    {
        static assert(is(T == U) && !is(T == const) && !is(T == immutable), "move requires a mutable source of the destination's element type");
        assert(dest.length >= arr.length);
        U[] prefix = dest.ptr[0 .. arr.length];
        static if (is_trivial!T)
            pragma(inline, true);
        else if (arr.ptr < prefix.ptr && prefix.ptr < arr.ptr + arr.length)
        {
            foreach_reverse (i; 0 .. arr.length)
                move(arr.ptr[i], prefix.ptr[i]);
            return prefix;
        }
        return _d_arraymove!true(prefix, arr);
    }
}

void emplace_all(bool move = false, T, U)(T[] arr, U[] dest)
{
    assert(!__ctfe, "emplace_all should not be called at compile time");

    static if (is(Unqual!T == U) && (!move || is_trivial!T))
    {
        pragma(inline, true);
        assert(dest.length >= arr.length);
        _d_arrayctor_unchecked(dest.ptr[0 .. arr.length], arr);
    }
    else static if (move)
    {
        foreach (i, ref e; arr)
            moveEmplace(e, dest[i]);
    }
    else static if (byte_copy_compatible!(T, U))
    {
        pragma(inline, true);
        copy_to(arr, dest);
    }
    else
    {
        foreach (i, ref e; arr)
            emplace!U(&dest[i], e);
    }
}
pragma(inline, true)
void move_emplace_all(T, U)(T[] arr, U[] dest)
    => emplace_all!(true, T, U)(arr, dest);

void destroy_all(bool initialize = true, T)(T[] arr) nothrow @nogc
{
    assert(!__ctfe, "destroy_all should not be called at compile time");

    static if (is_trivial!T)
    {
        static if (initialize)
            init_all(arr);
    }
    else
    {
        for (uint i = 0; i < arr.length; ++i)
            destroy!initialize(arr[i]);
    }
}

void init_all(T)(T[] arr)
{
    assert(!__ctfe, "init_all should not be called at compile time");

    static if (is_trivial!T)
    {
        static if (__traits(isZeroInit, T))
            memset(arr.ptr, 0, arr.length * T.sizeof);
        else
            arr[] = T.init;
    }
    else for (size_t i = 0; i < arr.length; ++i)
        emplace!T(&arr[i]);
}

T[] duplicate(T)(const T[] src) nothrow @nogc
{
    T[] r = cast(T[])alloc(src.length * T.sizeof);
    emplace_all(src, r);
    return r;
}

// Array introduces static-sized and/or stack-based ownership. this is useful anywhere that fixed-length arrays are appropriate
// Array will fail-over to an allocated buffer if the contents exceed the fixed size
struct Array(T, size_t EmbedCount = 0)
{
    // TODO: remove these, the tree still calls them
    alias emplaceBack = emplace_back;
    alias insertEmplace = insert_emplace;
    alias popBack = pop_back;
    alias popFront = pop_front;
    alias pushBack = push_back;
    alias pushFront = push_front;
    alias removeFirst = remove_first;
    alias removeFirstSwapLast = remove_first_swap_last;
    alias removeSwapLast = remove_swap_last;
    alias takeFront = take_front;

    static assert(EmbedCount == 0, "Not without move semantics!");

    alias This = typeof(this);

    T* ptr;

    // constructors

    // TODO: DELETE POSTBLIT!
    this(this)
    {
        T[] t = this[];

        ptr = null;
        _length = 0;
        this = t[];
    }

    this(ref This val)
    {
        this(val[]);
    }
    this(size_t EC)(ref Array!(T, EC) val)
        if (EC != EmbedCount)
    {
        this(val[]);
    }

    this(typeof(null)) {}

    this(U)(scope U[] arr...)
        if (is(U : T))
    {
        debug assert(arr.length <= uint.max);
        reserve(arr.length);
        emplace_all(arr[], ptr[0..arr.length]);
        _length = cast(uint)arr.length;
    }

    this(U, size_t N)(ref U[N] arr)
        if (is(U : T))
    {
        this(arr[]);
    }

    this(Alloc_T, size_t count)
    {
        resize(count);
    }

    this(Reserve_T, size_t count)
    {
        reserve(count);
    }

    this(Things...)(Concat_T, auto ref Things things)
    {
        concat(forward!things);
    }

    ~this() nothrow @nogc
    {
        static if (is_trivial!T && EmbedCount == 0)
        {
            pragma(inline, true);
            array_release(ptr, element_traits!T);
        }
        else
        {
            clear();
            if (has_allocation())
            {
                enum prefix = T.alignof < 4 ? 4 : T.alignof;
                array_free(ptr, T.sizeof, prefix);
            }
        }
    }

nothrow @nogc:

    // assignment

    void opAssign(ref typeof(this) val)
    {
        opAssign(val[]);
    }
    void opAssign(size_t EC)(ref Array!(T, EC) val)
        if (EC != EmbedCount)
    {
        opAssign(val[]);
    }

    void opAssign(typeof(null))
    {
        clear();
    }

    void opAssign(U)(U[] arr)
        if (is(U : T))
    {
        // TODO: WHAT IF arr IS A SLICE OF THIS?!!?

        debug assert(arr.length <= uint.max);
        clear();
        reserve(arr.length);
        emplace_all(arr[], ptr[0 .. arr.length]);
        _length = cast(uint)arr.length;
    }

    void opAssign(U, size_t N)(U[N] arr)
        if (is(U : T))
    {
        opAssign(arr[]);
    }

    // manipulation
    static if (!is_some_char!T)
    {
        alias concat = append; // TODO: REMOVE THIS ALIAS, we phase out the old name...

        ref Array!(T, EmbedCount) append(Things...)(auto ref Things things)
        {
            pragma(inline, true);
            size_t ext_len = 0;
            static foreach (i; 0 .. things.length)
            {
                static if (is(Things[i] == U[], U) && is(U : T))
                    ext_len += things[i].length;
                else static if (is(Things[i] == U[N], U, size_t N) && is(U : T))
                    ext_len += N;
                else static if (is(Things[i] : T))
                    ext_len += 1;
                else
                    static assert(false, "Invalid type for concat");
            }
            grow(_length + ext_len);
            static foreach (i; 0 .. things.length)
            {
                static if (is(Things[i] == V[], V) && is(V : T))
                {
                    emplace_all(things[i][], ptr[_length .. _length + things[i].length]);
                    _length += cast(uint)things[i].length;
                }
                else static if (is(Things[i] == V[M], V, size_t M) && is(V : T))
                {
                    emplace_all(things[i][], ptr[_length .. _length + M]);
                    _length += cast(uint)M;
                }
                else static if (is(Things[i] : T))
                {
                    static if (is_trivial!T)
                        ptr[_length++] = things[i];
                    else
                        emplace!T(&ptr[_length++], forward!(things[i]));
                }
            }
            return this;
        }
    }
    else
    {
        // char arrays are really just a string buffer, and so we'll expand the capability of concat to match what `MutableString` accepts...
        static assert(is(T == char), "TODO: wchar and dchar"); // needs buffer length counting helpers

        private import urt.string.format : ConcatArg, ConcatArgLayout;

        // TODO: string's have this function `concat` which clears the string first, and that's different than Array
        //       we need to tighten this up!
        ref Array!(T, EmbedCount) concat(Things...)(auto ref Things things)
        {
            pragma(inline, true);
            clear();
            return append(forward!things);
        }

        ref Array!(T, EmbedCount) append(Things...)(auto ref Things things)
        {
            import urt.string.format : make_concat_args;
            ConcatArg[Things.length] args = void;
            auto layout = make_concat_args(things, args.ptr);
            return append_packed(args.ptr, layout);
        }

        private ref Array!(T, EmbedCount) append_packed(const(ConcatArg)* args, ConcatArgLayout layout)
        {
            import urt.string.format : concat_impl;
            size_t ext_len = concat_impl(null, 0, args, layout).length;
            grow(_length + ext_len);
            concat_impl(ptr + _length, ext_len, args, layout);
            _length += ext_len;
            return this;
        }

        ref Array!(T, EmbedCount) append_format(Things...)(const(char)[] format, auto ref Things args)
        {
            import urt.string.format : _format = format;

            size_t ext_len = _format(null, format, args).length;
            grow(_length + ext_len);
            _format(ptr[_length .. _length + ext_len], format, forward!args);
            _length += ext_len;
            return this;
        }
    }

    T[] extend(bool do_init = true)(size_t length)
    {
        assert(_length + length <= uint.max);

        size_t old_len = _length;
        grow(_length + length);
        static if (do_init)
            init_all(ptr[_length .. _length + length]);
        _length += cast(uint)length;
        return ptr[old_len .. _length];
    }

    bool empty() const
        => _length == 0;
    size_t length() const
        => _length;
    size_t capacity() const
        => alloc_count();

    ref inout(T) front() inout
    {
        debug assert(_length > 0, "Range error");
        return ptr[0];
    }
    ref inout(T) back() inout
    {
        debug assert(_length > 0, "Range error");
        return ptr[_length - 1];
    }

    ref T push_front()()
    {
        static if (is(T == class) || is(T == interface))
            return push_front(null);
        else
            return push_front(T.init);
    }
    ref T push_front(U)(auto ref U item)
        if (is(U : T))
        => insert(0, forward!item);
    ref T emplace_front(Args...)(auto ref Args args)
        if (!is(T == class) && !is(T == interface))
        => insert_emplace(0, forward!args);

    ref T push_back()()
    {
        static if (is(T == class) || is(T == interface))
            return push_back(null);
        else
            return push_back(T.init);
    }
    ref T push_back(U)(auto ref U item)
        if (is(U : T))
    {
        reserve(_length + 1);
        static if (is(T == class) || is(T == interface))
            return (ptr[_length++] = item);
        else
            return *emplace!T(&ptr[_length++], forward!item);
    }
    ref T emplace_back(Args...)(auto ref Args args)
        if (!is(T == class) && !is(T == interface))
    {
        reserve(_length + 1);
        return *emplace!T(&ptr[_length++], forward!args);
    }

    ref T insert(U)(size_t pos, auto ref U item)
        if (is(U : T))
    {
        assert(pos <= _length, "Insert position out of range");
        reserve(_length + 1);
        uint old_length = _length++;
        move_emplace_up(ptr[pos .. old_length], ptr[pos + 1 .. old_length + 1]);
        static if (is(T == class) || is(T == interface))
            return (ptr[pos] = item);
        else
            return *emplace!T(&ptr[pos], forward!item);
    }

    ref T insert_emplace(Args...)(size_t pos, auto ref Args args)
        if (!is(T == class) && !is(T == interface))
    {
        assert(pos <= _length, "Insert position out of range");
        reserve(_length + 1);
        uint old_length = _length++;
        move_emplace_up(ptr[pos .. old_length], ptr[pos + 1 .. old_length + 1]);
        return *emplace!T(&ptr[pos], forward!args);
    }

    T pop_front()
    {
        debug assert(_length > 0, "Range error");
        T r = ptr[0].move;
        remove(0);
        return r;
    }

    T pop_back()
    {
        debug assert(_length > 0, "Range error");
        T r = ptr[_length - 1].move;
        --_length;
        destroy_all!false(ptr[_length .. _length + 1]);
        return r;
    }

    Array!T take_front()(size_t count)
    {
        auto r = Array!T(Reserve, count);
        move_emplace_all(ptr[0 .. count], r.ptr[0 .. count]);
        r._length = cast(uint)count;
        remove(0, count);
        return r;
    }

    Array!T take_back()(size_t count)
    {
        auto r = Array!T(Reserve, count);
        move_emplace_all(ptr[_length - count .. _length], r.ptr[0 .. count]);
        r._length = cast(uint)count;
        remove(_length - count, count);
        return r;
    }

    void remove(size_t i, size_t count = 1)
    {
        debug assert(i + count <= _length, "Range error");
        static if (is_trivial!T)
        {
            pragma(inline, true);
            array_shift_down(ptr, _length, i, count, T.sizeof);
        }
        else
        {
            if (i < _length - count)
                _d_arraymove!true(ptr[i .. _length - count], ptr[i + count .. _length]);
            destroy_all!false(ptr[_length - count .. length]);
        }
        _length -= cast(uint)count;
    }
    void remove(const(T)* pItem)                    { remove(ptr[0 .. _length].index_of_element(pItem)); }
    void remove_first(U)(ref const U item)           { remove(ptr[0 .. _length].find_first(item)); }

    void remove_swap_last(size_t i, size_t count = 1)
    {
        debug assert(i + count <= _length, "Range error");
        static if (is_trivial!T)
        {
            pragma(inline, true);
            array_swap_last(ptr, _length, i, count, T.sizeof);
        }
        else
        {
            if (i < _length - count)
                _d_arraymove!true(ptr[i .. i + count], ptr[_length - count .. _length]);
            destroy_all!false(ptr[_length - count .. length]);
        }
        _length -= cast(uint)count;
    }
    void remove_swap_last(const(T)* pItem)            { remove_swap_last(ptr[0 .. _length].index_of_element(pItem)); }
    void remove_first_swap_last(U)(ref const U item)   { remove_swap_last(ptr[0 .. _length].find_first(item)); }

    void sort(alias pred = void)()
    {
        import urt.algorithm : qsort;
        qsort!(pred)(ptr[0.._length]);
    }

    inout(void)[] get_buffer() inout
    {
        static if (EmbedCount > 0)
            return ptr ? ptr[0 .. alloc_count()] : embed[];
        else
            return ptr ? ptr[0 .. alloc_count()] : null;
    }

    bool opCast(T : bool)() const pure
        => _length != 0;

    size_t opDollar() const pure
        => _length;

    // full slice: arr[]
    inout(T)[] opIndex() inout pure
        => ptr[0 .. _length];

    void opIndexAssign(U)(U[] rh)
    {
        debug assert(rh.length == _length, "Range error");
        ptr[0 .. _length] = rh[];
    }

    // array indexing: arr[i]
    ref inout(T) opIndex(size_t i) inout pure
    {
        debug assert(i < _length, "Range error");
        return ptr[i];
    }

    // array slicing: arr[x .. y]
    inout(T)[] opIndex(size_t[2] i) inout pure
        => ptr[i[0] .. i[1]];

    void opIndexAssign(U)(U[] rh, size_t[2] i)
    {
        debug assert(i[1] <= _length && i[1] - i[0] == rh.length, "Range error");
        ptr[i[0] .. i[1]] = rh[];
    }

    size_t[2] opSlice(size_t dim : 0)(size_t x, size_t y) const pure
    {
        debug assert(y <= _length, "Range error");
        return [x, y];
    }

    void opOpAssign(string op : "~", U)(auto ref U rh)
    {
        append(forward!rh);
    }

    void reserve(size_t count)
    {
        static if (is_trivial!T && EmbedCount == 0)
        {
            pragma(inline, true);
            ptr = cast(T*)array_reserve(ptr, _length, count, element_traits!T);
        }
        else static if (is_trivial!T)
        {
            if (count <= alloc_count())
                return;
            ptr = cast(T*)array_reserve_trivial(ptr, _length, cast(uint)count, element_traits!T, has_allocation());
        }
        else
        {
            if (count <= alloc_count())
                return;
            enum alignment = T.alignof < 4 ? 4 : T.alignof;
            enum prefix = alignment;

            T* new_array = cast(T*)array_allocate(cast(uint)count, T.sizeof, alignment, prefix);
            move_emplace_all(ptr[0 .. _length], new_array[0 .. _length]);
            destroy_all!false(ptr[0 .. _length]);
            if (has_allocation())
                array_free(ptr, T.sizeof, prefix);
            ptr = new_array;
        }
    }

    void resize(size_t count)
    {
        if (count == _length)
            return;
        if (count < _length)
        {
            destroy_all!false(ptr[count .. _length]);
            _length = cast(uint)count;
        }
        else
        {
            reserve(count);
            init_all(ptr[_length .. count]);
            _length = cast(uint)count;
        }
    }

    void clear()
    {
        pragma(inline, true);
        static if (!is_trivial!T)
            destroy_all!false(ptr[0 .. _length]);
        _length = 0;
    }

    import urt.string.format : FormatArg, formatValue;
    ptrdiff_t toString()(char[] buffer, const(char)[] format, const(FormatArg)[] formatArgs) const
        => formatValue(ptr[0 .. _length], buffer, format, formatArgs);

    ptrdiff_t fromString()(const(char)[] s)
    {
        assert(false, "TODO");
    }

private:
    uint _length;

    static if (EmbedCount > 0)
        T[EmbedCount] embed = void;

    bool has_allocation() const pure
    {
        static if (EmbedCount > 0)
            return ptr && ptr != embed.ptr;
        else
            return ptr !is null;
    }
    uint alloc_count() const pure
        => has_allocation() ? (cast(uint*)ptr)[-1] : EmbedCount;

    void grow(size_t target)
    {
        static if (is_trivial!T && EmbedCount == 0)
        {
            pragma(inline, true);
            ptr = cast(T*)array_grow(ptr, _length, target, element_traits!T);
        }
        else static if (is_trivial!T)
        {
            ptr = cast(T*)array_grow_trivial(ptr, _length, alloc_count(), target, element_traits!T, has_allocation());
        }
        else
        {
            size_t cap = alloc_count();
            size_t new_cap = array_growth(cap, target);
            if (new_cap != cap)
                reserve(new_cap);
        }
    }

    version (Windows)
    {
        auto __debugExpanded() const pure => ptr[0 .. _length];
    }
}

// SharedArray is a ref-counted array which can be distributed
struct SharedArray(T)
{
    // TODO: DELETE POSTBLIT!
    this(this)
    {
        if (ptr)
            inc_ref();
    }

    this(typeof(null)) {}

    this(ref typeof(this) val)
    {
        ptr = val.ptr;
        _length = val._length;
        if (ptr)
            inc_ref();
    }

    this(U)(U[] arr)
        if (is(U : T))
    {
        this = arr[];
    }

    this(U, size_t N)(ref U[N] arr)
        if (is(U : T))
    {
        this = arr[];
    }

    ~this()
    {
        clear();
    }

nothrow @nogc:

    void opAssign(ref typeof(this) val)
    {
        clear();

        ptr = val.ptr;
        _length = val._length;
        if (ptr)
            inc_ref();
    }

    void opAssign(U)(U[] arr)
        if (is(U : T))
    {
        debug assert(arr.length <= uint.max);
        _length = cast(uint)arr.length;

        clear();

        if (len > 0)
        {
            ptr = allocate(_length);
            emplace_all(arr[], ptr[0 .. _length]);
        }
        else
            ptr = null;
    }

    void opAssign(U, size_t N)(U[N] arr)
        if (is(U : T))
    {
        this = arr[];
    }

    bool empty() const
        => _length == 0;
    size_t length() const
        => _length;

    ref inout(T) front() inout
    {
        debug assert(_length > 0, "Range error");
        return ptr[0];
    }
    ref inout(T) back() inout
    {
        debug assert(_length > 0, "Range error");
        return ptr[_length - 1];
    }

//    inout(void)[] get_buffer() inout
//    {
//        static if (EmbedCount > 0)
//            return ptr ? ptr[0 .. alloc_count()] : embed[];
//        else
//            return ptr ? ptr[0 .. alloc_count()] : null;
//    }

    bool opCast(T : bool)() const
        => _length != 0;

    size_t opDollar() const
        => _length;

    // full slice: arr[]
    inout(T)[] opIndex() inout
        => ptr[0 .. _length];

    // array indexing: arr[i]
    ref inout(T) opIndex(size_t i) inout
    {
        debug assert(i < _length, "Range error");
        return ptr[i];
    }

    // array slicing: arr[x .. y]
    inout(T)[] opIndex(uint[2] i) inout
        => ptr[i[0] .. i[1]];

    uint[2] opSlice(size_t dim : 0)(size_t x, size_t y)
    {
        debug assert(y <= _length, "Range error");
        return [cast(uint)x, cast(uint)y];
    }

    void clear()
    {
        destroy_all!false(ptr[0 .. _length]);
        if (ptr)
            dec_ref();
        ptr = null;
        _length = 0;
    }

private:
    T* ptr;
    uint _length;

    void inc_ref()
    {
        ++(cast(uint*)ptr)[-1];
    }

    void dec_ref()
    {
        uint* rc = cast(uint*)ptr - 1;
        if (*rc == 0)
            free();
        else
            --*rc;
    }

    T* allocate(uint count)
    {
        enum AllocAlignment = T.alignof < uint.alignof ? uint.alignof : T.alignof;

        void[] mem = .alloc(AllocAlignment + T.sizeof * count, AllocAlignment);
        T* array = cast(T*)(mem.ptr + AllocPrefixBytes);
        (cast(uint*)array)[-1] = 0;
        return array;
    }
    void free()
    {
        enum AllocAlignment = T.alignof < uint.alignof ? uint.alignof : T.alignof;

        .free((cast(void*)ptr - AllocAlignment)[0 .. AllocAlignment + T.sizeof * alloc_count()]);
    }
}


private:

void move_emplace_up(T)(T[] arr, T[] dest)
{
    static if (is_trivial!T)
    {
        pragma(inline, true);
        _d_arraymove!true(dest, arr);
    }
    else
    {
        foreach_reverse (i, ref e; arr)
            moveEmplace(e, dest[i]);
    }
}

pragma(inline, false)
void* array_allocate(uint count, size_t element_size, size_t alignment, size_t prefix) pure
{
    void[] mem = .alloc(prefix + element_size * count, alignment);
    void* array = mem.ptr + prefix;
    (cast(uint*)array)[-1] = count;
    return array;
}

pragma(inline, false)
void array_free(void* ptr, size_t element_size, size_t prefix) pure
{
    uint count = (cast(uint*)ptr)[-1];
    .free((ptr - prefix)[0 .. prefix + element_size * count]);
}

pragma(inline, false)
void* array_reserve_trivial(void* ptr, uint length, uint count, size_t traits, bool allocated) pure
{
    size_t element_size = traits >> 2;
    size_t prefix = 4 << (traits & 3);
    void* result = array_allocate(count, element_size, prefix, prefix);
    if (length)
        memcpy(result, ptr, length * element_size);
    if (allocated)
        array_free(ptr, element_size, prefix);
    return result;
}

pragma(inline, false)
size_t array_growth(size_t capacity, size_t target) pure
{
    if (target <= capacity)
        return capacity;
    assert(target <= uint.max && capacity < uint.max);
    size_t result = capacity * 2;
    if (result < target)
        result = target;
    if (result > uint.max)
        result = uint.max;
    return result;
}

// alignment code in the low two bits so the mask is an immediate and the size is one shift;
// the capacity and whether the buffer is heap-allocated are recoverable from the pointer
enum element_traits(T) = (T.sizeof << 2) | (T.alignof <= 4 ? 0 : T.alignof == 8 ? 1 : 2);

void array_shift_down(void* ptr, uint length, size_t i, size_t count, size_t element_size) pure
{
    pragma(inline, false);
    if (i < length - count)
        memmove(ptr + i*element_size, ptr + (i + count)*element_size, (length - i - count)*element_size);
}

void array_swap_last(void* ptr, uint length, size_t i, size_t count, size_t element_size) pure
{
    pragma(inline, false);
    if (i < length - count)
        memcpy(ptr + i*element_size, ptr + (length - count)*element_size, count*element_size);
}

void array_release(void* ptr, size_t traits) pure
{
    if (!ptr)
        return;
    size_t element_size = traits >> 2;
    array_free(ptr, element_size, 4 << (traits & 3));
}

void* array_reserve(void* ptr, uint length, size_t count, size_t traits) pure
{
    if (ptr && count <= (cast(uint*)ptr)[-1])
        return ptr;
    return array_reserve_trivial(ptr, length, cast(uint)count, traits, ptr !is null);
}

void* array_grow(void* ptr, uint length, size_t target, size_t traits) pure
{
    size_t capacity = ptr ? (cast(uint*)ptr)[-1] : 0;
    size_t count = array_growth(capacity, target);
    if (count == capacity)
        return ptr;
    return array_reserve_trivial(ptr, length, cast(uint)count, traits, ptr !is null);
}

pragma(inline, false)
void* array_grow_trivial(void* ptr, uint length, size_t capacity, size_t target, size_t traits, bool allocated) pure
{
    size_t count = array_growth(capacity, target);
    if (count == capacity)
        return ptr;
    return array_reserve_trivial(ptr, length, cast(uint)count, traits, allocated);
}

pragma(inline, true)
bool el_cmp(T)(const T a, const T b)
    if (is(T == class) || is(T == interface))
{
    return a is b;
}

pragma(inline, true)
bool el_cmp(T)(const T a, const T b)
    if (is(T == U[], U))
{
    return a[] == b[];
}

pragma(inline, true)
bool el_cmp(T)(auto ref const T a, auto ref const T b)
    if (!is(T == class) && !is(T == interface) && !is(T == U[], U))
{
    return a == b;
}

unittest
{
    int[4] overlapping = [1, 2, 3, 4];
    move_to(overlapping[0 .. 3], overlapping[1 .. 4]);
    assert(overlapping == [1, 1, 2, 3]);

    static struct Owned
    {
        int value;
        ~this() nothrow @nogc {}
    }
    Owned[4] owned = [Owned(1), Owned(2), Owned(3), Owned(4)];
    move_to(owned[0 .. 3], owned[1 .. 4]);
    assert(owned[1].value == 1 && owned[2].value == 2 && owned[3].value == 3);
    move_to(owned[1 .. 4], owned[0 .. 3]);
    assert(owned[0].value == 1 && owned[1].value == 2 && owned[2].value == 3);

    char[3] text = ['a', 'b', 'c'];
    ubyte[3] bytes;
    copy_to(text[], bytes[]);
    assert(bytes == [cast(ubyte)'a', cast(ubyte)'b', cast(ubyte)'c']);

    Array!int integers;
    integers.append(1, 2, 3, 4);
    integers.insert(1, 5);
    assert(integers[] == [1, 5, 2, 3, 4]);
    integers.remove(1, 2);
    assert(integers[] == [1, 3, 4]);
    integers.remove_swap_last(1);
    assert(integers[] == [1, 4]);

    static struct Item
    {
        int value;
        this(this) nothrow @nogc {}
        ~this() nothrow @nogc {}
    }

    Array!Item values;
    values.emplace_back(1);
    values.emplace_back(3);
    values.insert_emplace(1, 2);
    assert(values.length == 3 && values[0].value == 1 && values[1].value == 2 && values[2].value == 3);
    values.remove(1);
    assert(values.length == 2 && values[0].value == 1 && values[1].value == 3);

    static class Owner
    {
        bool destroyed;
        ~this() nothrow @nogc
        {
            destroyed = true;
        }
    }
    import urt.mem : alloc, free;
    Owner owner = alloc!Owner();
    Array!Owner owners;
    owners ~= owner;
    assert(owners.pop_back() is owner && owners.empty && !owner.destroyed);
    owners ~= owner;
    assert(owners.pop_front() is owner && owners.empty && !owner.destroyed);
    free(owner);
}

version (unittest)
{
    struct SelfOwner
    {
        int id;
        ~this() nothrow @nogc { if (id) ++freed; }
        this(ref typeof(this) rh) nothrow @nogc { id = rh.id; }
        this(int id) nothrow @nogc { this.id = id; }
        __gshared uint freed;
    }
    struct SelfBranch
    {
        this(this) @disable;
        SelfOwner owner;
        SelfOwner[2] pair;
        Array!SelfBranch branches;
        this(ref typeof(this) rh) nothrow @nogc { owner = rh.owner; branches = rh.branches[]; }
    }
    struct SelfMarked
    {
        this(this) @disable;
        int id;
        Array!SelfMarked marks;
        ~this() nothrow @nogc { if (id) ++SelfOwner.freed; }
        this(ref typeof(this) rh) nothrow @nogc { id = rh.id; marks = rh.marks[]; }
    }
}

// A struct that holds an array of itself: the array must not decide how to destroy one before the struct is complete.
unittest
{
    {
        SelfBranch tree;
        tree.branches.resize(1);
        tree.branches[0].branches.resize(2);
        tree.branches[0].branches[0].owner.id = 1;
        tree.branches[0].branches[1].owner.id = 2;
        tree.branches[0].branches[1].pair[1].id = 3;
        SelfOwner.freed = 0;
    }
    assert(SelfOwner.freed == 3);

    {
        SelfMarked tree;
        tree.marks.resize(1);
        tree.marks[0].id = 1;
        tree.marks[0].marks.resize(1);
        tree.marks[0].marks[0].id = 2;
        SelfOwner.freed = 0;
    }
    assert(SelfOwner.freed == 2);
}
