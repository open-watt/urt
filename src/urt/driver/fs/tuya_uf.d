module urt.driver.fs.tuya_uf;

version (UseTuyaUF):

import urt.driver.bk7231.alloc : malloc, free;
import urt.file : EmbeddedFileWorkerSupported;
import urt.log : log_warning;
import urt.sync.mutex : Mutex;

nothrow @nogc:

static if (EmbeddedFileWorkerSupported)
{
    bool register_tuya_uf_filesystem()
    {
        import urt.driver.fs.preempt_worker : register_embedded_filesystem;
        return register_embedded_filesystem!TuyaUfBackend("uf");
    }
}

struct TuyaUfBackend
{
static nothrow @nogc:
    enum flat = true;
    enum supports_rename = false;

    bool available()
    {
        auto lock = _mutex.acquire();
        return mount();
    }

    bool exists(const(char)[] path)
    {
        ulong size;
        return stat(path, size);
    }

    bool stat(const(char)[] path, out ulong size)
    {
        char[name_capacity] name = void;
        if (!copy_name(path, name[]))
            return false;
        auto lock = _mutex.acquire();
        uint length;
        if (!mount() || uf_get_size(_volume, name.ptr, &length) != 0)
            return false;
        size = length;
        return true;
    }

    bool remove(const(char)[] path)
    {
        char[name_capacity] name = void;
        if (!copy_name(path, name[]))
            return false;
        auto lock = _mutex.acquire();
        return mount() && uf_delete(_volume, name.ptr) == 0;
    }

    bool mkdir(const(char)[] path) => available();
    bool rename(const(char)[] from, const(char)[] to) => false;

    int open(const(char)[] path, bool write, bool truncate)
    {
        char[name_capacity] name = void;
        if (!copy_name(path, name[]))
            return -1;
        auto lock = _mutex.acquire();
        if (!mount())
            return -1;

        auto mode = Mode.read;
        if (write)
        {
            uint length;
            mode = !truncate && uf_get_size(_volume, name.ptr, &length) == 0
                ? Mode.update : Mode.create;
        }
        Handle* file;
        return uf_open(_volume, name.ptr, mode, &file) == 0 ? descriptor(file) : -1;
    }

    ptrdiff_t read(int fd, void[] buffer)
    {
        if (!buffer.length)
            return 0;
        auto lock = _mutex.acquire();
        uint length;
        return uf_read(_volume, handle(fd), buffer.ptr, cast(uint)buffer.length, &length) == 0 ? length : -1;
    }

    ptrdiff_t write(int fd, const(void)[] data)
    {
        if (!data.length)
            return 0;
        auto lock = _mutex.acquire();
        uint length;
        return uf_write(_volume, handle(fd), data.ptr, cast(uint)data.length, &length) == 0 ? length : -1;
    }

    void close(int fd)
    {
        auto lock = _mutex.acquire();
        auto file = handle(fd);
        uf_close(&file);
    }

    ulong size(int fd)
    {
        auto lock = _mutex.acquire();
        return handle(fd).entry.size;
    }

    long seek(int fd, long offset, int whence)
    {
        auto lock = _mutex.acquire();
        auto file = handle(fd);
        if (whence == 1)
            offset += file.position;
        else if (whence == 2)
            offset += file.entry.size;
        if (offset < 0 || offset > file.entry.size)
            return -1;
        file.position = cast(uint)offset;
        return offset;
    }

    bool set_size(int fd, ulong length) => size(fd) == length;
    bool sync(int fd) => true; // UF commits mutations through synchronous flash callbacks.

    int scan_open()
    {
        auto lock = _mutex.acquire();
        if (!mount())
            return -1;
        auto snapshot = cast(DirectorySnapshot*)malloc(DirectorySnapshot.sizeof);
        if (!snapshot)
            return -1;
        if (!read_directory(uf_start, &snapshot.directory))
        {
            free(snapshot);
            return -1;
        }
        // A malformed entry must fail the snapshot, rather than terminate iteration early.
        foreach (ref entry; snapshot.directory.entries[0 .. snapshot.directory.count])
        {
            if (!entry.name[0])
            {
                free(snapshot);
                return -1;
            }
        }
        snapshot.next = 0;
        return descriptor(snapshot);
    }

    ptrdiff_t scan_read(int fd, char[] buffer, out ulong size)
    {
        auto snapshot = cast(DirectorySnapshot*)cast(size_t)fd;
        if (snapshot.next == snapshot.directory.count)
            return 0;
        auto entry = &snapshot.directory.entries[snapshot.next++];
        size_t length;
        while (length < entry.name.length && entry.name[length])
            ++length;
        if (!length || length > buffer.length)
            return -1;
        buffer[0 .. length] = entry.name[0 .. length];
        size = entry.size;
        return length;
    }

    void scan_close(int fd) => free(cast(DirectorySnapshot*)cast(size_t)fd);
}


private:

enum sector_size = 4096;
// Tuya's BK7231N platform 0.0.28 storage adapter describes a single 96 KiB volume.
enum uf_start = 0x1D2000;
enum uf_end = 0x1EA000;
enum name_capacity = 32;
enum directory_magic = 0x98764321;
enum Mode : ubyte { create = 1, read = 2, update = 3 }

// ABI of the UF core shipped in the Tuya BK7231N SDK.
struct Entry
{
    char[name_capacity] name;
    uint size;
    ushort[32] sectors;
}

struct Handle
{
    Mode mode;
    uint position;
    Entry entry;
}

struct Directory
{
    uint magic, checksum, revision;
    ushort sector, count;
    Entry[40] entries;
    ubyte[80] padding;
}

struct DirectorySnapshot
{
    uint next;
    Directory directory;
}

alias ReadFlash = extern(C) int function(uint, void*, uint) nothrow @nogc;
alias WriteFlash = extern(C) int function(uint, const(void)*, uint) nothrow @nogc;
alias EraseFlash = extern(C) int function(uint, uint) nothrow @nogc;
alias Checksum = extern(C) uint function(const(void)*, uint) nothrow @nogc;

struct Range { uint start, length; }
struct Geometry
{
    uint sector_bytes;
    ReadFlash read;
    WriteFlash write;
    EraseFlash erase;
    Checksum checksum;
    ushort ranges;
    Range[3] extents;
}

static assert(Directory.sizeof == sector_size && Handle.sizeof == 108 && Geometry.sizeof == 48);
__gshared void* _volume;
__gshared Mutex _mutex;

bool mount()
{
    if (_volume)
        return true;

    auto directory = cast(Directory*)malloc(Directory.sizeof);
    if (!directory)
        return false;
    // UF can initialize an unknown volume. Only let it mount recognized metadata.
    bool recognized = read_directory(uf_start, directory) || read_directory(uf_start + sector_size, directory);
    free(directory);
    if (!recognized)
        return false;

    const Geometry geometry = {
        sector_size, &read_flash, &write_flash, &erase_flash, null, 1,
        [Range(uf_start, uf_end - uf_start), Range.init, Range.init]
    };
    return uf_init(&_volume, &geometry) == 0;
}

bool read_directory(uint address, Directory* directory)
{
    if (read_flash(address, directory, Directory.sizeof) != 0 ||
        directory.magic != directory_magic || directory.count > directory.entries.length)
        return false;
    uint checksum;
    foreach (byte_; (cast(const(ubyte)*)directory)[8 .. Directory.sizeof])
        checksum += byte_;
    return checksum == directory.checksum;
}

bool copy_name(const(char)[] path, char[] name)
{
    while (path.length && path[0] == '/')
        path = path[1 .. $];
    if (!path.length || path.length >= name.length)
        return false;
    foreach (ch; path)
        if (ch == '\0')
            return false;
    name[0 .. path.length] = path[];
    name[path.length] = '\0';
    return true;
}

int descriptor(void* p) => cast(int)cast(size_t)p;
Handle* handle(int fd) => cast(Handle*)cast(size_t)fd;

bool in_volume(uint address, uint length)
    => address >= uf_start && address <= uf_end && length <= uf_end - address;

extern(C) int read_flash(uint address, void* buffer, uint length)
    => in_volume(address, length) ? cast(int)flash_read(buffer, length, address) : -1;

extern(C) int write_flash(uint address, const(void)* buffer, uint length)
    => in_volume(address, length) ? urt_beken_flash_change(address, buffer, length) : -1;

extern(C) int erase_flash(uint address, uint length)
    => in_volume(address, length) && length == sector_size && address % sector_size == 0
        ? urt_beken_flash_change(address, null, length) : -1;

extern(C)
{
    int uf_init(void** volume, const(Geometry)* geometry);
    int uf_open(void* volume, const(char)* name, Mode mode, Handle** file);
    void uf_close(Handle** file);
    int uf_read(void* volume, Handle* file, void* buffer, uint length, uint* transferred);
    int uf_write(void* volume, Handle* file, const(void)* buffer, uint length, uint* transferred);
    int uf_get_size(void* volume, const(char)* name, uint* size);
    int uf_delete(void* volume, const(char)* name);

    uint flash_read(void* buffer, uint length, uint address);
    int urt_beken_flash_change(uint address, const(void)* buffer, uint length);

    void* Malloc(uint bytes) => malloc(bytes);
    void Free(void* p) => free(p);
    void urt_beken_uf_log(const(char)* message, size_t length)
    {
        const(char)[] text = message[0 .. length];
        log_warning("uf", text);
    }
}
