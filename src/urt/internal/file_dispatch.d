module urt.internal.file_dispatch;

import urt.file;
import urt.result : Result;
import urt.string : MaxStringLen, String, make_string;

version (Windows) version = NativeFilesystem;
else version (Embedded) {}
else version (Posix) version = NativeFilesystem;

version (NativeFilesystem)
    import urt.driver.fs.native : native_ops, native_queue;

nothrow @nogc:
package(urt):

alias FileExecute = Result function(ref Command, out size_t, out bool) nothrow @nogc;

version (NativeFilesystem)
    __gshared FileMountTable!() file_mounts = { _default: FileBackend(&native_queue, &native_ops) };
else
    __gshared FileMountTable!() file_mounts;

__gshared FileBackendRegistry!() file_backends;

bool mount_registered_filesystem(const(char)[] prefix, const(char)[] name)
    => file_mounts.mount(prefix, file_backends.find(name));

enum CommandKind : ubyte
{
    invalid, open, read_at, write_at, get_size, sync, close, stat, rename, remove,
    create_directory, remove_directory, sync_directory, open_directory,
    read_directory, close_directory, format,
    read, write, set_size, get_pos, set_pos, open_directory_for_create, volume_info,
}

// Submission copies the descriptor. Its paths, buffers, and output objects remain borrowed.
struct Command
{
nothrow @nogc:

    static Command open(ref File file, const(char)[] path, FileOpenMode mode, FileOpenFlags flags = FileOpenFlags.None)
    {
        auto request = Command(CommandKind.open);
        request._file = &file;
        request._path = path;
        request._mode = mode;
        request._flags = flags;
        return request;
    }

    static Command read_at(ref File file, void[] buffer, ulong offset)
    {
        auto request = Command(CommandKind.read_at);
        request._file = &file;
        request._read_buffer = buffer;
        request._offset = offset;
        return request;
    }

    static Command write_at(ref File file, const(void)[] buffer, ulong offset)
    {
        auto request = Command(CommandKind.write_at);
        request._file = &file;
        request._write_buffer = buffer;
        request._offset = offset;
        return request;
    }

    static Command read(ref File file, void[] buffer)
    {
        auto request = read_at(file, buffer, 0);
        request._kind = CommandKind.read;
        return request;
    }

    static Command write(ref File file, const(void)[] buffer)
    {
        auto request = write_at(file, buffer, 0);
        request._kind = CommandKind.write;
        return request;
    }

    static Command set_size(ref File file, ulong size)
    {
        auto request = Command(CommandKind.set_size);
        request._file = &file;
        request._offset = size;
        return request;
    }

    static Command get_pos(ref File file, ref ulong position)
    {
        auto request = get_size(file, position);
        request._kind = CommandKind.get_pos;
        return request;
    }

    static Command set_pos(ref File file, ulong position)
    {
        auto request = set_size(file, position);
        request._kind = CommandKind.set_pos;
        return request;
    }

    static Command get_size(ref File file, ref ulong size)
    {
        auto request = Command(CommandKind.get_size);
        request._file = &file;
        request._size = &size;
        return request;
    }

    static Command sync(ref File file)
    {
        auto request = Command(CommandKind.sync);
        request._file = &file;
        return request;
    }

    static Command close(ref File file)
    {
        auto request = Command(CommandKind.close);
        request._file = &file;
        return request;
    }

    static Command stat(const(char)[] path, ref FileAttributes attributes)
    {
        auto request = Command(CommandKind.stat);
        request._path = path;
        request._attributes = &attributes;
        return request;
    }

    static Command volume_info(const(char)[] path, ref FileVolumeInfo info)
    {
        auto request = Command(CommandKind.volume_info, path);
        request._volume = &info;
        return request;
    }

    static Command rename(const(char)[] source, const(char)[] destination)
        => Command(CommandKind.rename, source, destination);

    static Command remove(const(char)[] path)
        => Command(CommandKind.remove, path);

    static Command create_directory(const(char)[] path)
        => Command(CommandKind.create_directory, path);

    static Command remove_directory(const(char)[] path)
        => Command(CommandKind.remove_directory, path);

    static Command sync_directory(const(char)[] path)
        => Command(CommandKind.sync_directory, path);

    static Command format(const(char)[] mount_path = null)
        => Command(CommandKind.format, mount_path);

    static Command open_directory(ref Directory directory, const(char)[] path)
    {
        auto request = Command(CommandKind.open_directory, path);
        request._directory = &directory;
        return request;
    }

    static Command open_directory_for_create(ref Directory directory, const(char)[] path)
    {
        auto request = open_directory(directory, path);
        request._kind = CommandKind.open_directory_for_create;
        return request;
    }

    // The entry name is borrowed from the directory until its next read or close.
    static Command read_directory(ref Directory directory, ref DirEntry entry)
    {
        auto request = Command(CommandKind.read_directory);
        request._directory = &directory;
        request._entry = &entry;
        return request;
    }

    static Command close_directory(ref Directory directory)
    {
        auto request = Command(CommandKind.close_directory);
        request._directory = &directory;
        return request;
    }

    CommandKind kind() const
        => _kind;

    const(char)[] path() const
        => _path;

    const(char)[] destination() const
        => _destination;

    File* file()
        => _file;

    Directory* directory()
        => _directory;

    FileAttributes* attributes()
        => _attributes;

    FileVolumeInfo* volume()
        => _volume;

    void[] read_buffer()
        => _read_buffer;

    const(void)[] write_buffer() const
        => _write_buffer;

    DirEntry* entry()
        => _entry;

    ulong* size_output()
        => _size;

    ulong offset() const
        => _offset;

    FileOpenMode mode() const
        => _mode;

    FileOpenFlags flags() const
        => _flags;

    void release_mount(bool succeeded)
    {
        auto backend = handle_backend();
        if (!backend || !succeeded)
            return;
        if (opens_handle())
            *backend = _mount;
        else if (_kind == CommandKind.close || _kind == CommandKind.close_directory)
            *backend = null;
    }

private:

    CommandKind _kind;
    const(char)[] _path;
    const(char)[] _destination;
    union
    {
        File* _file;
        Directory* _directory;
        FileAttributes* _attributes;
        FileVolumeInfo* _volume;
    }
    union
    {
        void[] _read_buffer;
        const(void)[] _write_buffer;
        DirEntry* _entry;
        ulong* _size;
    }
    ulong _offset;
    FileOpenMode _mode;
    FileOpenFlags _flags;
    FileBackend* _mount;

    FileBackend** handle_backend()
    {
        switch (_kind)
        {
            case CommandKind.open:
            case CommandKind.read_at:
            case CommandKind.write_at:
            case CommandKind.get_size:
            case CommandKind.read:
            case CommandKind.write:
            case CommandKind.set_size:
            case CommandKind.get_pos:
            case CommandKind.set_pos:
            case CommandKind.sync:
            case CommandKind.close:
                return &_file.backend;
            case CommandKind.open_directory:
            case CommandKind.open_directory_for_create:
            case CommandKind.read_directory:
            case CommandKind.close_directory:
                return &_directory.backend;
            default:
                return null;
        }
    }

    bool opens_handle() const
        => _kind == CommandKind.open || _kind == CommandKind.open_directory ||
            _kind == CommandKind.open_directory_for_create;
}


struct FileBackendOps
{
    FileAdmission function(void*, ref FileRequest, Command) nothrow @nogc submit;
    // Runs a command on the calling thread. A backend with one takes OS paths at the root.
    FileExecute execute;
    // These hooks must be idempotent when one backend serves several mounts.
    bool function(void*) nothrow @nogc start;
    void function(void*) nothrow @nogc stop;
    FileCaps caps;
}

struct FileBackend
{
nothrow @nogc:

    void* context;
    const(FileBackendOps)* ops;

    bool available() const
        => ops !is null && ops.submit !is null;

    bool native() const
        => available() && ops.execute !is null;

    FileAdmission submit(ref FileRequest request, Command command)
        => ops.submit(context, request, command);

private:
    bool start()
        => ops.start is null || ops.start(context);

    void stop()
    {
        if (ops.stop !is null)
            ops.stop(context);
    }
}


struct FileBackendRegistry(size_t capacity = 4)
{
nothrow @nogc:

    bool register(const(char)[] name, FileBackend backend)
    {
        if (name.length == 0 || name.length > MaxStringLen || !backend.available() ||
            _used == capacity || find(name).available())
            return false;
        auto owned_name = make_string(name);
        if (!owned_name)
            return false;
        _entries[_used++] = Entry(owned_name, backend);
        return true;
    }

    FileBackend find(const(char)[] name)
    {
        foreach (ref entry; _entries[0 .. _used])
            if (entry.name == name)
                return entry.backend;
        return FileBackend.init;
    }

private:
    struct Entry
    {
        String name;
        FileBackend backend;
    }

    Entry[capacity] _entries;
    size_t _used;
}


// A single leading '/' is optional on mounted paths. A native root takes any other path as an OS path.
// The table and its backends stay at stable addresses while handles or requests are outstanding.
struct FileMountTable(size_t capacity = 4)
{
nothrow @nogc:

    @disable this(this);

    enum max_path_length = 1023;

    bool has_root() const
        => _default.available();

    const(FileBackendOps)* operations(const(char)[] path)
    {
        const(char)[] relative;
        auto backend = resolve(path, relative);
        return backend ? backend.ops : null;
    }

    void stop()
    {
        foreach_reverse (ref mount; _mounts[0 .. _used])
            mount.backend.stop();
        if (_default.available())
            _default.stop();
    }

    // An empty prefix sets the root once. A successful mount copies the prefix.
    bool mount(const(char)[] prefix, FileBackend backend)
    {
        prefix = strip_root_marker(prefix);
        if (!backend.available() || !canonical(prefix))
            return false;
        if (prefix.length == 0)
        {
            if (_default.available() || !backend.start())
                return false;
            _default = backend;
        }
        else
        {
            if (_used == capacity)
                return false;
            foreach (ref mount; _mounts[0 .. _used])
                if (mount.prefix == prefix)
                    return false;
            auto owned_prefix = make_string(prefix);
            if (!owned_prefix || !backend.start())
                return false;
            _mounts[_used++] = Mount(owned_prefix, backend);
        }
        filesystem_shutdown = &stop_file_mounts;
        return true;
    }

    FileAdmission submit(ref FileRequest request, Command command)
    {
        FileBackend* backend;
        auto admission = route(command, backend);
        return admission == FileAdmission.accepted ? backend.submit(request, command) : admission;
    }

    FileAdmission route(ref Command command, out FileBackend* backend)
    {
        const(char)[] path, destination;
        auto handle = command.handle_backend();
        if (handle && !command.opens_handle())
        {
            backend = *handle;
            if (!backend)
                return FileAdmission.invalid;
        }
        else
        {
            if (handle && *handle)
                return FileAdmission.invalid;
            backend = resolve(command.path(), path);
            if (!backend)
                return FileAdmission.invalid;
            if (command.kind() == CommandKind.format && path.length)
                return FileAdmission.invalid;
            if (command.kind() == CommandKind.rename && resolve(command.destination(), destination) !is backend)
                return FileAdmission.cross_mount;
        }

        auto required = required_cap(command.kind());
        if ((backend.ops.caps & required) != required)
            return FileAdmission.unsupported;
        command._mount = backend;
        command._path = path;
        command._destination = destination;
        return FileAdmission.accepted;
    }

private:
    struct Mount
    {
        String prefix;
        FileBackend backend;
    }

    FileBackend _default;
    Mount[capacity] _mounts;
    size_t _used;

    FileBackend* resolve(const(char)[] path, out const(char)[] backend_path)
    {
        auto mounted = strip_root_marker(path);
        if (!canonical(mounted))
        {
            if (!_default.native())
                return null;
            backend_path = path;
            return &_default;
        }

        FileBackend* backend = &_default;
        size_t best;
        foreach (ref mount; _mounts[0 .. _used])
        {
            auto n = mount.prefix.length;
            if (n > best && n <= mounted.length &&
                (n == mounted.length || mounted[n] == '/') && mount.prefix == mounted[0 .. n])
            {
                best = n;
                backend = &mount.backend;
            }
        }
        if (!backend.available())
            return null;
        if (best == 0)
            backend_path = backend.native() ? path : mounted;
        else if (best < mounted.length)
            backend_path = mounted[best + 1 .. $];
        return backend;
    }

    static FileCaps required_cap(CommandKind kind)
    {
        switch (kind)
        {
            case CommandKind.rename: return FileCaps.rename;
            case CommandKind.format: return FileCaps.format;
            case CommandKind.volume_info: return FileCaps.volume_info;
            default: return FileCaps.none;
        }
    }

    static const(char)[] strip_root_marker(const(char)[] path)
        => path.length != 0 && path[0] == '/' ? path[1 .. $] : path;

    static bool canonical(const(char)[] path)
    {
        if (path.length > max_path_length)
            return false;
        if (path.length == 0)
            return true;

        size_t start = 0;
        for (size_t i = start; i < path.length; ++i)
        {
            switch (path[i])
            {
                case '/':
                    if (!valid_component(path[start .. i]))
                        return false;
                    start = i + 1;
                    break;
                case '\\':
                case ':':
                case '\0':
                    return false;
                default:
                    break;
            }
        }
        return valid_component(path[start .. $]);
    }

    static bool valid_component(const(char)[] component)
        => component.length != 0 && component != "." && component != "..";
}

__gshared void function() nothrow @nogc filesystem_shutdown;

private:

void stop_file_mounts()
{
    file_mounts.stop();
}


unittest
{
    import urt.result : InternalResult;

    static struct Backend
    {
    nothrow @nogc:

        FileRequest* pending;
        bool started;

        static immutable FileBackendOps plain_ops = FileBackendOps(&submit_backend, null, &start_backend, null,
            cast(FileCaps)(FileCaps.format | FileCaps.volume_info));
        static immutable FileBackendOps rename_ops = FileBackendOps(&submit_backend, null, &start_backend, null,
            cast(FileCaps)(FileCaps.format | FileCaps.volume_info | FileCaps.rename | FileCaps.atomic_replace));

        FileBackend binding(bool rename = false)
            => FileBackend(&this, rename ? &rename_ops : &plain_ops);

        static FileAdmission submit_backend(void* context, ref FileRequest request, Command command)
        {
            auto self = cast(Backend*)context;
            if (self.pending)
                return FileAdmission.busy;
            if (!request.accept(command))
                return FileAdmission.invalid;
            self.pending = &request;
            return FileAdmission.accepted;
        }

        static bool start_backend(void* context)
        {
            (cast(Backend*)context).started = true;
            return true;
        }

        void dispatch()
        {
            auto request = pending;
            pending = null;
            auto command = &request.command();
            size_t count;
            auto result = Result.success;
            switch (command.kind())
            {
                case CommandKind.open:
                    if (command.path() == "missing")
                        result = InternalResult.failed;
                    else
                        command.file().user_data = &this;
                    break;
                case CommandKind.read:
                    assert(command.file().user_data is &this);
                    (cast(ubyte[])command.read_buffer())[0] = 42;
                    count = 1;
                    break;
                case CommandKind.close:
                    command.file().user_data = null;
                    break;
                case CommandKind.stat:
                    command.attributes().size = command.path().length;
                    break;
                case CommandKind.format:
                    assert(command.path().length == 0);
                    break;
                default:
                    break;
            }
            request.complete(result, count);
        }
    }

    static void notified(ref FileRequest request) nothrow @nogc
    {
        assert(!request.in_flight());
        ++*cast(size_t*)request.user_data;
    }

    Backend local, network, nested;
    FileBackendRegistry!3 backends;
    assert(backends.register("local", local.binding(true)));
    char[6] driver_name = "webdav";
    assert(backends.register(driver_name[], network.binding()));
    driver_name[] = 'x';
    assert(backends.register("nested", nested.binding()));
    assert(!backends.register("local", network.binding()));
    assert(!backends.register("extra", network.binding()));
    assert(!backends.find("missing").available());

    FileMountTable!3 table;
    assert(!table.mount("", backends.find("missing")));
    char[5] mount_path = "share";
    assert(table.mount(mount_path[], backends.find("webdav")));
    mount_path[] = 'x';
    assert(table.mount("", backends.find("local")));
    assert(local.started && network.started && !nested.started);
    assert(!table.mount("share", nested.binding()));
    assert(!table.mount("", nested.binding()));
    assert(!table.mount("bad/", nested.binding()));
    assert(table.operations("state/file").caps == Backend.rename_ops.caps);
    assert(table.operations("/share/state/file").caps == Backend.plain_ops.caps);
    assert(table.operations("/share-other/file").caps == Backend.rename_ops.caps);
    assert(table.operations("//share/file") is null);
    assert(table.operations("C:/share") is null);

    size_t completions;
    FileRequest request;
    request.user_data = &completions;
    request.callback = &notified;

    void run(ref Backend target, Command command) nothrow @nogc
    {
        auto before = completions;
        assert(table.submit(request, command) == FileAdmission.accepted);
        assert(target.pending is &request && request.in_flight());
        target.dispatch();
        assert(completions == before + 1);
    }

    assert(table.submit(request, Command.rename("share/a", "share/b")) == FileAdmission.unsupported);
    assert(table.submit(request, Command.rename("a", "/share/b")) == FileAdmission.cross_mount);
    run(local, Command.rename("stage", "image"));
    assert(table.submit(request, Command.format("/share/child")) == FileAdmission.invalid);
    run(network, Command.format("/share"));
    run(local, Command.format());

    FileAttributes attributes;
    run(network, Command.stat("share", attributes));
    assert(attributes.size == 0);
    run(local, Command.stat("/shared.txt", attributes));
    assert(attributes.size == "shared.txt".length);
    assert(table.submit(request, Command.stat("share/../local", attributes)) == FileAdmission.invalid);
    assert(table.submit(request, Command.stat("share//logs", attributes)) == FileAdmission.invalid);

    File file;
    ubyte[1] data;
    assert(table.submit(request, Command.read(file, data[])) == FileAdmission.invalid);
    run(network, Command.open(file, "share/missing", FileOpenMode.ReadExisting));
    assert(request.result().failed() && !file.is_open());
    auto open_image = Command.open(file, "share/nested/image", FileOpenMode.ReadExisting);
    assert(table.submit(request, open_image) == FileAdmission.accepted);
    assert(network.pending.command().path() == "nested/image");
    FileRequest another;
    another.callback = &notified;
    assert(table.submit(another, Command.stat("share/x", attributes)) == FileAdmission.busy);
    assert(table.mount("share/nested", backends.find("nested")));
    network.dispatch();
    assert(file.is_open());
    assert(table.submit(request, open_image) == FileAdmission.invalid);
    run(network, Command.read(file, data[]));
    assert(request.bytes_transferred() == 1 && data[0] == 42);
    run(network, Command.close(file));
    assert(!file.is_open());
    run(nested, open_image);
    run(nested, Command.close(file));

    static void resubmit(ref FileRequest request) nothrow @nogc
    {
        auto count = cast(size_t*)request.user_data;
        if (++*count == 1)
            assert(request.accept(request.command()));
    }

    completions = 0;
    request.callback = &resubmit;
    assert(table.submit(request, Command.stat("x", attributes)) == FileAdmission.accepted);
    local.dispatch();
    assert(request.in_flight() && completions == 1);
    local.pending = &request;
    local.dispatch();
    assert(!request.in_flight() && completions == 2);
}
