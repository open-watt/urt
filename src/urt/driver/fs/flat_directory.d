module urt.driver.fs.flat_directory;

nothrow @nogc:

// Synthesize directory entries from slash-separated names in a flat backend.
// Backend supplies scan_open, scan_read and scan_close.
package(urt) struct FlatDirectory
{
nothrow @nogc:

    int open(alias Backend, bool virtual_prefix = false)(const(char)[] path)
    {
        size_t begin = 0, end = path.length;
        while (begin < end && path[begin] == '/')
            ++begin;
        while (end > begin && path[end - 1] == '/')
            --end;
        const(char)[] relative = path[begin .. end];
        if (relative == ".")
            relative = null;
        if (relative.length >= _prefix.length)
            return -1;

        static if (!virtual_prefix)
            if (relative.length && !exists!Backend(relative))
                return -1;

        int fd = Backend.scan_open();
        if (fd < 0)
            return fd;
        _prefix[0 .. relative.length] = relative[];
        _prefix_length = cast(ubyte)relative.length;
        if (relative.length)
        {
            _prefix[relative.length] = '/';
            ++_prefix_length;
        }
        _seen_count = 0;
        return fd;
    }

    bool read(alias Backend)(int fd, char[] buffer, out const(char)[] name, out ulong size, out bool is_dir)
    {
        const(char)[] prefix = _prefix[0 .. _prefix_length];
        for (;;)
        {
            ptrdiff_t length = Backend.scan_read(fd, buffer, size);
            if (length <= 0)
                return false;

            const(char)[] path = buffer[0 .. length];
            if (path.length <= prefix.length || path[0 .. prefix.length] != prefix)
                continue;
            const(char)[] child = path[prefix.length .. $];

            size_t slash = 0;
            while (slash < child.length && child[slash] != '/')
                ++slash;
            if (slash == child.length)
            {
                name = child;
                return true;
            }

            child = child[0 .. slash];
            if (seen(child))
                continue;
            name = child;
            size = 0;
            is_dir = true;
            return true;
        }
    }

private:
    ubyte _prefix_length;
    ubyte _seen_count;
    char[64] _prefix = void;
    // Uncached child names can occur again after the cache fills.
    char[32][8] _seen = void;
    ubyte[8] _seen_lengths = void;

    static bool exists(alias Backend)(const(char)[] path)
    {
        int fd = Backend.scan_open();
        if (fd < 0)
            return false;
        scope (exit)
            Backend.scan_close(fd);

        char[256] buffer = void;
        for (;;)
        {
            ulong size;
            ptrdiff_t length = Backend.scan_read(fd, buffer[], size);
            if (length <= 0)
                return false;
            const(char)[] name = buffer[0 .. length];
            if (name.length > path.length && name[0 .. path.length] == path && name[path.length] == '/')
                return true;
        }
    }

    bool seen(const(char)[] child)
    {
        foreach (i; 0 .. _seen_count)
        {
            if (_seen_lengths[i] == child.length && _seen[i][0 .. child.length] == child)
                return true;
        }
        if (child.length <= _seen[0].length && _seen_count < _seen.length)
        {
            _seen[_seen_count][0 .. child.length] = child[];
            _seen_lengths[_seen_count] = cast(ubyte)child.length;
            ++_seen_count;
        }
        return false;
    }
}
