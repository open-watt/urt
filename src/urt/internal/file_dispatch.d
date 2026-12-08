module urt.internal.file_dispatch;

import urt.atomic : MemoryOrder, atomicStore, cas;
import urt.file;
import urt.string : MaxStringLen, String, make_string;

nothrow @nogc:
package(urt):

alias FileBackendCall = void delegate() nothrow @nogc;

__gshared FileBackendRegistry!() file_backends;
__gshared FileMountTable!() file_mounts;

bool mount_registered_filesystem(const(char)[] prefix, const(char)[] name)
{
    if (!file_mounts.mount(prefix, file_backends.find(name)))
        return false;
    filesystem_shutdown = &stop_file_mounts;
    return true;
}

FileAdmission submit_file(ref FileRequest request, Command command, bool native_path = false)
{
    if (!native_path)
        return file_mounts.submit(request, command);
    auto backend = file_backends.find_backend("native");
    return backend ? file_mounts.submit(request, command, backend) : FileAdmission.unsupported;
}

enum RequestState : uint
{
    idle,
    queued,
    cancel_requested,
    running,
    finishing,
    complete,
    cancelled,
}

enum CommandKind : ubyte
{
    invalid, open, read_at, write_at, get_size, sync, close, stat, rename, replace, remove,
    create_directory, remove_directory, sync_directory, open_directory,
    read_directory, close_directory, backend_call, format,
    read, write, set_size, get_pos, set_pos, open_directory_for_create, volume_info,
}

// Submission copies the descriptor. Its paths, buffers, and output objects
// remain borrowed. Only one queue may own a file or directory at a time.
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

    // Uses the native rename operation. Atomic replacement is a separate
    // capability, and namespace durability may require sync_directory.
    static Command rename(const(char)[] source, const(char)[] destination)
        => Command(CommandKind.rename, source, destination);

    static Command replace(const(char)[] source, const(char)[] destination)
        => Command(CommandKind.replace, source, destination);

    static Command remove(const(char)[] path)
        => Command(CommandKind.remove, path);

    static Command create_directory(const(char)[] path)
        => Command(CommandKind.create_directory, path);

    static Command remove_directory(const(char)[] path)
        => Command(CommandKind.remove_directory, path);

    static Command sync_directory(const(char)[] path)
        => Command(CommandKind.sync_directory, path);

    // Format the volume at an exact mount point. An empty path selects the root.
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


package(urt):
    static Command backend_call(FileBackendCall* call)
    {
        auto request = Command(CommandKind.backend_call);
        request._call = call;
        return request;
    }

    FileBackendCall* callback_work()
        => _call;


    bool is_mounted() const
        => _mount !is null && !_native_path;

    HandleBinding* handle_binding()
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
                return &_file.binding;
            case CommandKind.open_directory:
            case CommandKind.open_directory_for_create:
            case CommandKind.read_directory:
            case CommandKind.close_directory:
                return &_directory.binding;
            default:
                return null;
        }
    }

    bool opens_handle() const
        => _kind == CommandKind.open || _kind == CommandKind.open_directory ||
            _kind == CommandKind.open_directory_for_create;

    bool handle_has_data() const
        => _kind == CommandKind.open ? _file.user_data !is null : _directory.user_data !is null;

    bool uses_external_mount()
    {
        auto binding = handle_binding();
        if (binding && !opens_handle())
            return binding.backend && !binding.backend.ops.native_descriptors;

        const path = _path == "." ? null : _path;
        if (path.length && path[0] == '/')
            return false;
        auto ops = file_mounts.operations(path);
        if (!ops || ops.native_descriptors)
            return false;
        _path = path;
        return true;
    }

    void set_mount(FileBackend* backend, const(char)[] path, const(char)[] destination, bool native_path = false)
    {
        _mount = backend;
        _native_path = native_path;
        _path = path;
        _destination = destination;
    }

    void release_mount(bool succeeded)
    {
        if (_mount is null)
            return;
        auto binding = handle_binding();
        if (binding is null)
            return;
        if (succeeded)
        {
            if (opens_handle())
                binding.backend = _mount;
            else if (_kind == CommandKind.close || _kind == CommandKind.close_directory)
                binding.backend = null;
        }
        atomicStore!(MemoryOrder.release)(binding.busy, 0u);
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
        FileBackendCall* _call;
    }
    ulong _offset;
    FileOpenMode _mode;
    FileOpenFlags _flags;
    bool _native_path;
    FileBackend* _mount;
}


struct FileBackendOps
{
    FileAdmission function(void*, ref FileRequest, Command) nothrow @nogc submit;
    // These hooks must be idempotent when one backend serves several mounts.
    bool function(void*) nothrow @nogc start;
    void function(void*) nothrow @nogc stop;
    FileCaps caps;
    bool native_descriptors;
}

struct FileBackend
{
nothrow @nogc:

    void* context;
    const(FileBackendOps)* ops;

    bool available() const
        => ops !is null && ops.submit !is null;

    FileAdmission submit(ref FileRequest operation, Command request)
    {
        auto required = required_cap(request.kind());
        if (!available() || (ops.caps & required) != required)
            return FileAdmission.unsupported;
        return ops.submit(context, operation, request);
    }

private:
    static FileCaps required_cap(CommandKind kind)
    {
        switch (kind)
        {
            case CommandKind.rename: return FileCaps.rename;
            case CommandKind.replace: return FileCaps.atomic_replace;
            case CommandKind.format: return FileCaps.format;
            case CommandKind.volume_info: return FileCaps.volume_info;
            default: return FileCaps.none;
        }
    }

    bool start()
        => ops is null || ops.start is null || ops.start(context);

    void stop()
    {
        if (ops !is null && ops.stop !is null)
            ops.stop(context);
    }
}


// Drivers register ready backend instances by name. The application can look
// them up while processing boot configuration or later console commands.
// Registration copies names supplied by drivers or commands.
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
        auto backend = find_backend(name);
        return backend ? *backend : FileBackend.init;
    }

    FileBackend* find_backend(const(char)[] name)
    {
        foreach (ref entry; _entries[0 .. _used])
            if (entry.name == name)
                return &entry.backend;
        return null;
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


// Paths are relative to the filesystem root. A single leading '/' is
// optional and stripped before dispatch. Backends receive an empty path for their root.
// The table stays at a stable address until its handles and requests have
// finished. The owning reactor registers mounts and submits requests.
// Each backend instance must outlive the table's use of it.
struct FileMountTable(size_t capacity = 4)
{
nothrow @nogc:

    @disable this(this);

    enum max_path_length = 1023;

    bool has_root() const
        => _default.available();

    const(FileBackendOps)* operations(const(char)[] path)
    {
        path = strip_root_marker(path);
        const(char)[] relative;
        return canonical(path) ? resolve(path, relative).ops : null;
    }

    // Run after all open handles and outstanding operations are finished.
    void stop()
    {
        foreach_reverse (ref mount; _mounts[0 .. _used])
            mount.backend.stop();
        _default.stop();
    }

    // Existing mounts never move. An empty prefix sets the default once and uses its own
    // slot. A successful mount copies the prefix.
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
            return true;
        }
        if (_used == capacity)
            return false;
        foreach (ref mount; _mounts[0 .. _used])
            if (mount.prefix == prefix)
                return false;
        auto owned_prefix = make_string(prefix);
        if (!owned_prefix || !backend.start())
            return false;
        _mounts[_used++] = Mount(owned_prefix, backend);
        return true;
    }

    FileAdmission submit(ref FileRequest operation, Command request, FileBackend* native_backend = null)
    {
        if (request.kind() == CommandKind.invalid || request.kind() == CommandKind.backend_call ||
            !operation.callback ||
            operation.state() != RequestState.idle)
            return FileAdmission.invalid;

        FileBackend* backend;
        const(char)[] path, destination;

        // Open and path-only requests resolve a path. Open handles already know their backend.
        auto binding = request.handle_binding();
        if (native_backend)
        {
            backend = native_backend;
            path = request.path();
            destination = request.destination();
        }
        else if (binding is null || request.opens_handle())
        {
            auto source = strip_root_marker(request.path());
            if (!canonical(source))
                return FileAdmission.invalid;
            backend = resolve(source, path);
            if (request.kind() == CommandKind.format && path.length)
                return FileAdmission.invalid;

            if (request.kind() == CommandKind.rename || request.kind() == CommandKind.replace)
            {
                auto target = strip_root_marker(request.destination());
                if (!canonical(target))
                    return FileAdmission.invalid;
                if (resolve(target, destination) !is backend)
                    return FileAdmission.cross_mount;
            }
        }

        if (binding !is null)
        {
            if (!cas(&binding.busy, 0u, 1u))
                return FileAdmission.busy;
            const opening = request.opens_handle();
            if ((binding.backend is null) != opening || (opening && request.handle_has_data()))
            {
                atomicStore!(MemoryOrder.release)(binding.busy, 0u);
                return FileAdmission.invalid;
            }
            if (!opening)
                backend = binding.backend;
        }

        request.set_mount(backend, path, destination, native_backend !is null);
        auto admission = backend.submit(operation, request);
        if (admission != FileAdmission.accepted && binding !is null)
            atomicStore!(MemoryOrder.release)(binding.busy, 0u);
        return admission;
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
        FileBackend* backend = &_default;
        size_t best;
        foreach (ref mount; _mounts[0 .. _used])
        {
            auto n = mount.prefix.length;
            if (n > best && n <= path.length &&
                (n == path.length || path[n] == '/') && mount.prefix == path[0 .. n])
            {
                best = n;
                backend = &mount.backend;
            }
        }
        if (best == 0)
            backend_path = path;
        else if (best == path.length)
            backend_path = null;
        else
            backend_path = path[best + 1 .. $];
        return backend;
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

struct HandleBinding
{
    shared uint busy;
    FileBackend* backend;
}

__gshared void function() nothrow @nogc filesystem_shutdown;

private:

void stop_file_mounts()
{
    file_mounts.stop();
}

unittest
{
    import urt.result : InternalResult, Result;

    static struct Backend
    {
    nothrow @nogc:

        FileRequest* pending;
        size_t calls;

        static immutable FileBackendOps normal_ops =
            FileBackendOps(&submit_backend, &start_backend, null, cast(FileCaps)(FileCaps.format | FileCaps.volume_info));
        static immutable FileBackendOps replace_ops = FileBackendOps(&submit_backend, &start_backend, null,
            cast(FileCaps)(FileCaps.format | FileCaps.volume_info | FileCaps.rename | FileCaps.atomic_replace));
        bool started;

        FileBackend binding(bool replace = false)
            => FileBackend(&this, replace ? &replace_ops : &normal_ops);

        static FileAdmission submit_backend(void* context, ref FileRequest operation, Command request)
            => (cast(Backend*)context).submit(operation, request);

        static bool start_backend(void* context)
        {
            (cast(Backend*)context).started = true;
            return true;
        }

        FileAdmission submit(ref FileRequest operation, Command request)
        {
            if (pending)
                return FileAdmission.busy;
            if (!operation.accept(request))
                return FileAdmission.invalid;
            pending = &operation;
            ++calls;
            return FileAdmission.accepted;
        }

        void dispatch()
        {
            auto operation = pending;
            assert(operation);
            pending = null;
            bool wake;
            if (!operation.begin_execution(FileCallbackContext.thread, wake))
                return;
            auto request = operation.request();
            size_t count;
            bool at_end;
            auto result = Result.success;
            final switch (request.kind())
            {
                case CommandKind.invalid:
                case CommandKind.backend_call:
                    assert(0);
                case CommandKind.open:
                    if (request.path() == "missing")
                        result = InternalResult.failed;
                    else
                        request.file().user_data = &this;
                    break;
                case CommandKind.read_at:
                case CommandKind.read:
                    assert(request.file().user_data is &this);
                    auto bytes = cast(ubyte[])request.read_buffer();
                    bytes[0] = 42;
                    count = 1;
                    break;
                case CommandKind.close:
                    assert(request.file().user_data is &this);
                    request.file().user_data = null;
                    break;
                case CommandKind.stat:
                    request.attributes().size = request.path().length;
                    break;
                case CommandKind.volume_info:
                    request.volume().total = request.path().length;
                    break;
                case CommandKind.open_directory:
                case CommandKind.open_directory_for_create:
                    request.directory().user_data = &this;
                    break;
                case CommandKind.read_directory:
                    assert(request.directory().user_data is &this);
                    at_end = true;
                    break;
                case CommandKind.close_directory:
                    assert(request.directory().user_data is &this);
                    request.directory().user_data = null;
                    break;
                case CommandKind.get_size:
                case CommandKind.get_pos:
                    assert(request.file().user_data is &this);
                    *request.size_output() = 1;
                    break;
                case CommandKind.write_at:
                case CommandKind.write:
                case CommandKind.set_size:
                case CommandKind.set_pos:
                case CommandKind.sync:
                case CommandKind.rename:
                case CommandKind.replace:
                case CommandKind.remove:
                case CommandKind.create_directory:
                case CommandKind.remove_directory:
                case CommandKind.sync_directory:
                    break;
                case CommandKind.format:
                    assert(request.path().length == 0);
                    break;
            }
            operation.complete(result, FileCallbackContext.thread, count, at_end);
        }
    }

    static bool notified(ref FileRequest operation, FileCallbackContext context) nothrow @nogc
    {
        assert(operation.is_done());
        assert(context == FileCallbackContext.thread);
        ++*cast(size_t*)operation.user_data;
        return false;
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
    assert(!local.started && !network.started && !nested.started);

    FileMountTable!3 table;
    assert(!table.mount("", backends.find("missing")));
    char[5] mount_path = "share";
    assert(table.mount(mount_path[], backends.find("webdav")));
    mount_path[] = 'x';
    assert(table.mount("", backends.find("local")));
    assert(table.operations("state/file").caps == Backend.replace_ops.caps);
    assert(table.operations("/share/state/file").caps == (FileCaps.format | FileCaps.volume_info));
    assert(table.operations("/share-other/state/file").caps == Backend.replace_ops.caps);
    assert(table.operations("//share/state/file") is null);
    FileRequest declined;
    declined.callback = &notified;
    assert(table.submit(declined, Command.rename("share/old", "share/new")) == FileAdmission.unsupported);
    assert(local.started && network.started && !nested.started);
    assert(!table.mount("share", nested.binding()));
    assert(!table.mount("", nested.binding()));
    assert(!table.mount("//relative", nested.binding()));
    assert(!table.mount("bad/", nested.binding()));

    size_t completions;
    FileRequest operation, another;
    operation.user_data = &completions;
    operation.callback = &notified;
    another.user_data = &completions;
    another.callback = &notified;

    void run(ref Backend target, Command request) nothrow @nogc
    {
        auto before = completions;
        assert(table.submit(operation, request) == FileAdmission.accepted);
        assert(target.pending is &operation);
        target.dispatch();
        assert(completions == before + 1);
    }

    assert(table.submit(operation, Command.format("/share/child")) == FileAdmission.invalid);
    run(network, Command.format("/share"));
    operation.reset();
    run(local, Command.format());
    operation.reset();

    FileAttributes attributes;
    run(local, Command.stat("", attributes));
    assert(attributes.size == 0);
    operation.reset();
    run(network, Command.stat("/share", attributes));
    assert(attributes.size == 0);
    operation.reset();
    assert(table.submit(operation, Command.stat("//share", attributes)) == FileAdmission.invalid);
    assert(table.submit(operation, Command.stat("C:/share", attributes)) == FileAdmission.invalid);
    run(local, Command.stat("shared.txt", attributes));
    assert(attributes.size == "shared.txt".length);
    operation.reset();
    run(network, Command.stat("share", attributes));
    assert(attributes.size == 0);
    operation.reset();
    FileVolumeInfo volume;
    run(network, Command.volume_info("share/child", volume));
    assert(volume.total == "child".length);
    operation.reset();
    assert(table.submit(operation, Command.stat("share/../local", attributes)) == FileAdmission.invalid);
    assert(table.submit(operation, Command.stat("share//logs", attributes)) == FileAdmission.invalid);
    assert(table.submit(operation, Command.stat("share/a\\b", attributes)) == FileAdmission.invalid);

    File file;
    auto request = Command.open(file, "share/nested/image", FileOpenMode.ReadExisting);
    assert(table.submit(operation, request) == FileAdmission.accepted);
    assert(network.pending is &operation);
    assert(network.pending.request().path() == "nested/image");
    assert(table.submit(another, request) == FileAdmission.busy);
    assert(table.mount("share/nested", backends.find("nested")));
    network.dispatch();
    assert(operation.result().succeeded());
    assert(table.submit(another, request) == FileAdmission.invalid);
    operation.reset();

    ubyte[1] data;
    run(network, Command.read_at(file, data[], 0));
    assert(operation.bytes_transferred() == 1 && data[0] == 42);
    operation.reset();
    assert(file.is_open());
    run(network, Command.read(file, data[]));
    assert(operation.bytes_transferred() == 1);
    operation.reset();
    ulong position;
    run(network, Command.get_pos(file, position));
    assert(position == 1);
    operation.reset();
    ulong opened_size;
    run(network, Command.get_size(file, opened_size));
    assert(opened_size == 1);
    operation.reset();
    run(network, Command.close(file));
    operation.reset();
    assert(table.submit(operation, Command.read_at(file, data[], 0)) == FileAdmission.invalid);
    run(nested, request);
    operation.reset();
    run(nested, Command.close(file));
    operation.reset();

    assert(table.submit(operation, Command.open(file, "share/missing", FileOpenMode.ReadExisting)) == FileAdmission.accepted);
    assert(operation.cancel());
    network.dispatch();
    assert(operation.state() == RequestState.cancelled);
    operation.reset();
    run(network, Command.open(file, "share/missing", FileOpenMode.ReadExisting));
    assert(operation.result().failed());
    operation.reset();
    run(local, Command.open(file, "image", FileOpenMode.ReadExisting));
    operation.reset();
    run(local, Command.close(file));
    operation.reset();

    assert(table.mount("mirror", network.binding()));
    assert(!table.mount("extra", network.binding()));
    assert(table.submit(operation, Command.rename("share/a", "/mirror/b")) == FileAdmission.cross_mount);
    assert(table.submit(operation, Command.rename("share/a", "share/nested/b")) == FileAdmission.cross_mount);
    assert(table.submit(operation, Command.replace("share/a", "share/b")) == FileAdmission.unsupported);
    assert(table.submit(operation, Command.replace("stage", "image")) == FileAdmission.accepted);
    assert(local.pending.request().destination() == "image");
    local.dispatch();
    assert(operation.result().succeeded());
    operation.reset();

    Directory directory;
    DirEntry entry;
    run(network, Command.open_directory_for_create(directory, "share/logs"));
    assert(directory.is_open());
    operation.reset();
    run(network, Command.read_directory(directory, entry));
    assert(operation.end_of_directory());
    operation.reset();
    run(network, Command.close_directory(directory));
    operation.reset();

    assert(table.submit(operation, Command.stat("share/a", attributes)) == FileAdmission.accepted);
    assert(table.submit(another, Command.open(file, "share/b", FileOpenMode.ReadExisting)) == FileAdmission.busy);
    assert(another.state() == RequestState.idle);
    network.dispatch();
    operation.reset();
    run(network, Command.open(file, "share/b", FileOpenMode.ReadExisting));
    operation.reset();
    run(network, Command.close(file));
}
