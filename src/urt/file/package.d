module urt.file;

import urt.atomic : MemoryOrder, atomicLoad, atomicStore, cas;
import urt.string : MaxStringLen, String, make_string;
import urt.time : SysTime;

static import native = urt.driver.fs.native;

public import urt.result;
// Existing callers can keep importing urt.file while they migrate to requests.
public import urt.file.sync;

nothrow @nogc:

__gshared FileBackendRegistry!() file_backends;
__gshared FileMountTable!() file_mounts;

bool mount_file_backend(const(char)[] prefix, const(char)[] name)
{
    if (!file_mounts.mount(prefix, file_backends.find(name)))
        return false;
    filesystem_shutdown = &stop_file_mounts;
    return true;
}

enum FileResult
{
    Success,
    Failure,
    AccessDenied,
    AlreadyExists,
    DiskFull,
    NotFound,
    NoData
}

FileResult file_result(Result result)
    => map_file_result(result);

enum FileOpenMode
{
    Write,
    ReadWrite,
    ReadExisting,
    ReadWriteExisting,
    WriteTruncate,
    ReadWriteTruncate,
    WriteAppend,
    ReadWriteAppend
}

enum FileOpenFlags
{
    None            = 0,
    NoBuffering     = (1 << 1), // The file or device is being opened with no system caching for data reads and writes.
    RandomAccess    = (1 << 2), // Access is intended to be random. The system can use this as a hint to optimize file caching. Mutually exclusive with `SequentialScan`.
    Sequential      = (1 << 3), // Access is intended to be sequential from beginning to end. The system can use this as a hint to optimize file caching. Mutually exclusive with `RandomAccess`.
}

enum FileAttributeFlag
{
    None            = 0,
    Directory       = (1 << 0),
    Hidden          = (1 << 1),
    ReadOnly        = (1 << 2),
    Symlink         = (1 << 3),
}

struct FileAttributes
{
    FileAttributeFlag attributes;
    ulong size;

    SysTime createTime;
    SysTime accessTime;
    SysTime writeTime;
}

struct FileVolumeInfo
{
    const(char)[] name;
    ulong total;
    ulong used;
    int open_handles = -1;
    int backend_error;
}

// One entry from a Directory walk. `name` points at storage owned by the
// Directory, so it lives only until the next read or the close.
struct DirEntry
{
    const(char)[] name;
    ulong size;
    FileAttributeFlag attributes;

    bool is_directory() const pure nothrow @nogc
        => (attributes & FileAttributeFlag.Directory) != 0;
    bool is_symlink() const pure nothrow @nogc
        => (attributes & FileAttributeFlag.Symlink) != 0;
}

enum FileAdmission : ubyte
{
    accepted,
    busy,
    invalid,
    unsupported,
    cross_mount,
}

enum FileCallbackContext : ubyte
{
    thread,
    interrupt,
}

enum FileOperationState : uint
{
    idle,
    queued,
    cancel_requested,
    running,
    finishing,
    complete,
    cancelled,
}

// Keep the operation, context, and all referenced storage alive until the
// callback hands ownership back. The state can become terminal before delivery.
// A callback must finish using the request before it signals another context.
// A fibre can await a latched callback notification through its own scheduler,
// then read the terminal state. The callback must never resume the fibre itself.
struct FileOperation
{
nothrow @nogc:
    alias Callback = bool function(ref FileOperation, FileCallbackContext) nothrow @nogc;

    @disable this(this);

    Callback callback;
    void* user_data;

    FileOperationState state() const
        => atomicLoad!(MemoryOrder.acquire)(_state);

    bool is_done() const
    {
        const current = state();
        return current == FileOperationState.complete || current == FileOperationState.cancelled;
    }

    // Only valid once an acquire read has observed a terminal state.
    Result result() const
        => _result;

    size_t bytes_transferred() const
        => _bytes;

    bool end_of_directory() const
        => _end_of_directory;

    // A successful cancellation prevents execution and still delivers the
    // callback. Once running, the backend owns the outcome.
    bool cancel()
        => cas(&_state, FileOperationState.queued, FileOperationState.cancel_requested);

    // Call after callback delivery (or as the callback takes ownership).
    void reset()
    {
        assert(is_done());
        atomicStore!(MemoryOrder.release)(_state, FileOperationState.idle);
    }

    // A backend calls accept only when it can enqueue the request. Once
    // accepted, it must publish the queued operation to its executor.
    bool accept(FileRequest request)
    {
        if (!callback || !cas(&_state, FileOperationState.idle, FileOperationState.queued))
            return false;
        _request = request;
        return true;
    }

    // Call after the executor acquires the accepted request from its queue.
    // Cancellation is completed here before it can have storage side effects.
    bool begin_execution(FileCallbackContext context, out bool wake)
    {
        if (cas(&_state, FileOperationState.queued, FileOperationState.running))
            return true;
        if (cas(&_state, FileOperationState.cancel_requested, FileOperationState.finishing))
            wake = finish(FileOperationState.cancelled, InternalResult.aborted, 0, false, context);
        return false;
    }

    // Available to the executor after it acquires the operation.
    FileRequest request()
        => _request;

    // Return true if the callback requested a scheduler wake.
    bool complete(Result result, FileCallbackContext context, size_t bytes = 0, bool end_of_directory = false)
    {
        if (!cas(&_state, FileOperationState.running, FileOperationState.finishing))
            return false;
        return finish(FileOperationState.complete, result, bytes, end_of_directory, context);
    }


private:
    FileRequest _request;
    shared FileOperationState _state;
    Result _result;
    size_t _bytes;
    bool _end_of_directory;
    package(urt) bool blocking;

    bool finish(FileOperationState terminal, Result result, size_t bytes, bool end_of_directory, FileCallbackContext context)
    {
        auto notify = callback;
        _result = result;
        _bytes = bytes;
        _end_of_directory = end_of_directory;
        _request.release_mount(terminal == FileOperationState.complete && result.succeeded());
        atomicStore!(MemoryOrder.release)(_state, terminal);
        return notify(this, context);
    }
}

enum FileRequestKind : ubyte
{
    invalid, open, read_at, write_at, get_size, sync, close, stat, rename, replace, remove,
    create_directory, remove_directory, sync_directory, open_directory,
    read_directory, close_directory, backend_call, format,
    read, write, set_size, get_pos, set_pos, open_directory_for_create, volume_info,
}

// The backend owns user_data while the handle is open. It can use a pointer
// to its own descriptor or connection state.
struct FileHandle
{
    @disable this(this);
    void* user_data;

    bool is_open() const nothrow @nogc
        => _binding.backend !is null;

    private FileHandleBinding _binding;

    static if (FileQueueSupported)
        package(urt) native.File _native;
}

struct DirectoryHandle
{
    @disable this(this);
    void* user_data;

    bool is_open() const nothrow @nogc
        => _binding.backend !is null;

    private FileHandleBinding _binding;

    static if (FileQueueSupported)
        package(urt) native.Directory _native;
}

// Submission copies the descriptor. Its paths, buffers, and output objects
// remain borrowed. Only one queue may own a file or directory at a time.
struct FileRequest
{
nothrow @nogc:
    static FileRequest open(ref FileHandle file, const(char)[] path, FileOpenMode mode, FileOpenFlags flags = FileOpenFlags.None)
    {
        auto request = FileRequest(FileRequestKind.open);
        request._file = &file;
        request._path = path;
        request._mode = mode;
        request._flags = flags;
        return request;
    }

    static FileRequest read_at(ref FileHandle file, void[] buffer, ulong offset)
    {
        auto request = FileRequest(FileRequestKind.read_at);
        request._file = &file;
        request._read_buffer = buffer;
        request._offset = offset;
        return request;
    }

    static FileRequest write_at(ref FileHandle file, const(void)[] buffer, ulong offset)
    {
        auto request = FileRequest(FileRequestKind.write_at);
        request._file = &file;
        request._write_buffer = buffer;
        request._offset = offset;
        return request;
    }

    static FileRequest read(ref FileHandle file, void[] buffer)
    {
        auto request = read_at(file, buffer, 0);
        request._kind = FileRequestKind.read;
        return request;
    }

    static FileRequest write(ref FileHandle file, const(void)[] buffer)
    {
        auto request = write_at(file, buffer, 0);
        request._kind = FileRequestKind.write;
        return request;
    }

    static FileRequest set_size(ref FileHandle file, ulong size)
    {
        auto request = FileRequest(FileRequestKind.set_size);
        request._file = &file;
        request._offset = size;
        return request;
    }

    static FileRequest get_pos(ref FileHandle file, ref ulong position)
    {
        auto request = get_size(file, position);
        request._kind = FileRequestKind.get_pos;
        return request;
    }

    static FileRequest set_pos(ref FileHandle file, ulong position)
    {
        auto request = set_size(file, position);
        request._kind = FileRequestKind.set_pos;
        return request;
    }

    static FileRequest get_size(ref FileHandle file, ref ulong size)
    {
        auto request = FileRequest(FileRequestKind.get_size);
        request._file = &file;
        request._size = &size;
        return request;
    }


    static FileRequest sync(ref FileHandle file)
    {
        auto request = FileRequest(FileRequestKind.sync);
        request._file = &file;
        return request;
    }

    static FileRequest close(ref FileHandle file)
    {
        auto request = FileRequest(FileRequestKind.close);
        request._file = &file;
        return request;
    }

    static FileRequest stat(const(char)[] path, ref FileAttributes attributes)
    {
        auto request = FileRequest(FileRequestKind.stat);
        request._path = path;
        request._attributes = &attributes;
        return request;
    }

    static FileRequest volume_info(const(char)[] path, ref FileVolumeInfo info)
    {
        auto request = FileRequest(FileRequestKind.volume_info, path);
        request._volume = &info;
        return request;
    }

    // Uses the native rename operation. Atomic replacement is a separate
    // capability, and namespace durability may require sync_directory.
    static FileRequest rename(const(char)[] source, const(char)[] destination)
        => FileRequest(FileRequestKind.rename, source, destination);

    static FileRequest replace(const(char)[] source, const(char)[] destination)
        => FileRequest(FileRequestKind.replace, source, destination);

    static FileRequest remove(const(char)[] path)
        => FileRequest(FileRequestKind.remove, path);

    static FileRequest create_directory(const(char)[] path)
        => FileRequest(FileRequestKind.create_directory, path);

    static FileRequest remove_directory(const(char)[] path)
        => FileRequest(FileRequestKind.remove_directory, path);

    static FileRequest sync_directory(const(char)[] path)
        => FileRequest(FileRequestKind.sync_directory, path);

    // Format the volume at an exact mount point. An empty path selects the root.
    static FileRequest format(const(char)[] mount_path = null)
        => FileRequest(FileRequestKind.format, mount_path);

    static FileRequest open_directory(ref DirectoryHandle directory, const(char)[] path)
    {
        auto request = FileRequest(FileRequestKind.open_directory, path);
        request._directory = &directory;
        return request;
    }

    static FileRequest open_directory_for_create(ref DirectoryHandle directory, const(char)[] path)
    {
        auto request = open_directory(directory, path);
        request._kind = FileRequestKind.open_directory_for_create;
        return request;
    }

    // The entry name is borrowed from the directory until its next read or close.
    static FileRequest read_directory(ref DirectoryHandle directory, ref DirEntry entry)
    {
        auto request = FileRequest(FileRequestKind.read_directory);
        request._directory = &directory;
        request._entry = &entry;
        return request;
    }

    static FileRequest close_directory(ref DirectoryHandle directory)
    {
        auto request = FileRequest(FileRequestKind.close_directory);
        request._directory = &directory;
        return request;
    }

    FileRequestKind kind() const
        => _kind;

    const(char)[] path() const
        => _path;

    const(char)[] destination() const
        => _destination;

    FileHandle* file()
        => _file;

    DirectoryHandle* directory()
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
    static FileRequest backend_call(FileBackendCall* call)
    {
        auto request = FileRequest(FileRequestKind.backend_call);
        request._call = call;
        return request;
    }

    FileBackendCall* callback_work()
        => _call;


    bool is_mounted() const
        => _mount !is null;

private:
    FileHandleBinding* handle_binding()
    {
        switch (_kind)
        {
            case FileRequestKind.open:
            case FileRequestKind.read_at:
            case FileRequestKind.write_at:
            case FileRequestKind.get_size:
            case FileRequestKind.read:
            case FileRequestKind.write:
            case FileRequestKind.set_size:
            case FileRequestKind.get_pos:
            case FileRequestKind.set_pos:
            case FileRequestKind.sync:
            case FileRequestKind.close:
                return &_file._binding;
            case FileRequestKind.open_directory:
            case FileRequestKind.open_directory_for_create:
            case FileRequestKind.read_directory:
            case FileRequestKind.close_directory:
                return &_directory._binding;
            default:
                return null;
        }
    }

    bool opens_handle() const
        => _kind == FileRequestKind.open || _kind == FileRequestKind.open_directory ||
            _kind == FileRequestKind.open_directory_for_create;

    void set_mount(FileBackend* backend, const(char)[] path, const(char)[] destination)
    {
        _mount = backend;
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
            else if (_kind == FileRequestKind.close || _kind == FileRequestKind.close_directory)
                binding.backend = null;
        }
        atomicStore!(MemoryOrder.release)(binding.busy, 0u);
    }

    FileRequestKind _kind;
    const(char)[] _path;
    const(char)[] _destination;
    union
    {
        FileHandle* _file;
        DirectoryHandle* _directory;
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
    FileBackend* _mount;
}


struct FileBackendOps
{
    FileAdmission function(void*, ref FileOperation, FileRequest) nothrow @nogc submit;
    // These hooks must be idempotent when one backend serves several mounts.
    bool function(void*) nothrow @nogc start;
    void function(void*) nothrow @nogc stop;
    bool atomic_replace;
}

struct FileBackend
{
nothrow @nogc:
    void* context;
    const(FileBackendOps)* ops;

    bool available() const
        => ops !is null && ops.submit !is null;

    bool atomic_replace() const
        => available() && ops.atomic_replace;

    FileAdmission submit(ref FileOperation operation, FileRequest request)
        => available() ? ops.submit(context, operation, request) : FileAdmission.unsupported;

private:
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

    FileAdmission submit(ref FileOperation operation, FileRequest request)
    {
        if (request.kind() == FileRequestKind.invalid || request.kind() == FileRequestKind.backend_call ||
            !operation.callback ||
            operation.state() != FileOperationState.idle)
            return FileAdmission.invalid;

        FileBackend* backend;
        const(char)[] path, destination;

        // Open and path-only requests resolve a path. Open handles already know their backend.
        auto binding = request.handle_binding();
        if (binding is null || request.opens_handle())
        {
            auto source = strip_root_marker(request.path());
            if (!canonical(source))
                return FileAdmission.invalid;
            backend = resolve(source, path);
            if (request.kind() == FileRequestKind.format && path.length)
                return FileAdmission.invalid;

            if (request.kind() == FileRequestKind.rename || request.kind() == FileRequestKind.replace)
            {
                auto target = strip_root_marker(request.destination());
                if (!canonical(target))
                    return FileAdmission.invalid;
                if (resolve(target, destination) !is backend)
                    return FileAdmission.cross_mount;
                if (request.kind() == FileRequestKind.replace && !backend.atomic_replace())
                    return FileAdmission.unsupported;
            }
        }

        if (binding !is null)
        {
            if (!cas(&binding.busy, 0u, 1u))
                return FileAdmission.busy;
            if ((binding.backend is null) != request.opens_handle())
            {
                atomicStore!(MemoryOrder.release)(binding.busy, 0u);
                return FileAdmission.invalid;
            }
            if (!request.opens_handle())
                backend = binding.backend;
        }

        request.set_mount(backend, path, destination);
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

private FileResult map_file_result(Result result)
{
    version (Windows)
    {
        import urt.internal.sys.windows;

        switch (result.system_code)
        {
            case ERROR_SUCCESS:         return FileResult.Success;
            case ERROR_DISK_FULL:       return FileResult.DiskFull;
            case ERROR_ACCESS_DENIED:   return FileResult.AccessDenied;
            case ERROR_ALREADY_EXISTS:  return FileResult.AlreadyExists;
            case ERROR_FILE_NOT_FOUND:  return FileResult.NotFound;
            case ERROR_PATH_NOT_FOUND:  return FileResult.NotFound;
            case ERROR_NO_DATA:         return FileResult.NoData;
            default:                    return FileResult.Failure;
        }
    }
    else version (Posix)
    {
        import urt.internal.stdc.errno;

        static assert(EAGAIN == EWOULDBLOCK);
        switch (result.system_code)
        {
            case 0:         return FileResult.Success;
            case ENOSPC:    return FileResult.DiskFull;
            case EACCES:    return FileResult.AccessDenied;
            case EEXIST:    return FileResult.AlreadyExists;
            case ENOENT:    return FileResult.NotFound;
            case EAGAIN:    return FileResult.NoData;
            default:        return FileResult.Failure;
        }
    }
    else
        return FileResult.Failure;
}


version (FreeRTOS)
{
    version (FreeStanding)
    {
        version (UseLittleFS) version = EmbeddedFileWorker;
        else version (UseSpiffs) version = EmbeddedFileWorker;
        else version (UseTuyaUF) version = EmbeddedFileWorker;
    }
}
version (Beken)
{
    version (UseTuyaUF) version = EmbeddedFileWorker;
    else version (UseLittleFS) version = EmbeddedFileWorker;
}
version (EmbeddedFileWorker) enum EmbeddedFileWorkerSupported = true;
else enum EmbeddedFileWorkerSupported = false;

version (Windows) enum FileQueueSupported = true;
else version (linux) enum FileQueueSupported = true;
else enum FileQueueSupported = false;

package(urt) alias FileBackendCall = void delegate() nothrow @nogc;

version (Windows) version = NativeFileCompatibility;
else version (Posix) version = NativeFileCompatibility;

version (NativeFileCompatibility)
    package(urt) alias LegacyStorage = native;
else
{
    static import shim = urt.file.sync;
    package(urt) alias LegacyStorage = shim.MountedStorage;
}

// The old API exposed a build-time default used by existing config formats.
version (NativeFileCompatibility) package(urt) enum LegacyFileRenameSupported = true;
else version (UseLittleFS) package(urt) enum LegacyFileRenameSupported = true;
else version (UseSpiffs) package(urt) enum LegacyFileRenameSupported = true;
else package(urt) enum LegacyFileRenameSupported = false;

package(urt) FileAdmission wait_for_file_call(FileBackendCall* call)
{
    static if (FileQueueSupported)
        return native.wait_for_file_call(call);
    else
    {
        (*call)();
        return FileAdmission.accepted;
    }
}

package(urt) FileAdmission wait_for_mounted_file(ref FileOperation operation, FileRequest request)
{
    static if (EmbeddedFileWorkerSupported)
    {
        static import worker = urt.driver.fs.preempt_worker;
        return worker.wait_for_mounted_file(operation, request);
    }
    else
        return FileAdmission.unsupported;
}


private struct FileHandleBinding
{
    shared uint busy;
    FileBackend* backend;
}


package(urt) __gshared void function() nothrow @nogc filesystem_shutdown;

private void stop_file_mounts()
{
    file_mounts.stop();
}


unittest
{
    import urt.result : InternalResult, Result;

    static struct Backend
    {
    nothrow @nogc:
        FileOperation* pending;
        size_t calls;

        static immutable FileBackendOps normal_ops = FileBackendOps(&submit_backend, &start_backend);
        static immutable FileBackendOps replace_ops = FileBackendOps(&submit_backend, &start_backend, null, true);
        bool started;

        FileBackend binding(bool replace = false)
            => FileBackend(&this, replace ? &replace_ops : &normal_ops);

        static FileAdmission submit_backend(void* context, ref FileOperation operation, FileRequest request)
            => (cast(Backend*)context).submit(operation, request);

        static bool start_backend(void* context)
        {
            (cast(Backend*)context).started = true;
            return true;
        }

        FileAdmission submit(ref FileOperation operation, FileRequest request)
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
                case FileRequestKind.invalid:
                case FileRequestKind.backend_call:
                    assert(0);
                case FileRequestKind.open:
                    if (request.path() == "missing")
                        result = InternalResult.failed;
                    else
                        request.file().user_data = &this;
                    break;
                case FileRequestKind.read_at:
                case FileRequestKind.read:
                    assert(request.file().user_data is &this);
                    auto bytes = cast(ubyte[])request.read_buffer();
                    bytes[0] = 42;
                    count = 1;
                    break;
                case FileRequestKind.close:
                    assert(request.file().user_data is &this);
                    request.file().user_data = null;
                    break;
                case FileRequestKind.stat:
                    request.attributes().size = request.path().length;
                    break;
                case FileRequestKind.volume_info:
                    request.volume().total = request.path().length;
                    break;
                case FileRequestKind.open_directory:
                case FileRequestKind.open_directory_for_create:
                    request.directory().user_data = &this;
                    break;
                case FileRequestKind.read_directory:
                    assert(request.directory().user_data is &this);
                    at_end = true;
                    break;
                case FileRequestKind.close_directory:
                    assert(request.directory().user_data is &this);
                    request.directory().user_data = null;
                    break;
                case FileRequestKind.get_size:
                case FileRequestKind.get_pos:
                    assert(request.file().user_data is &this);
                    *request.size_output() = 1;
                    break;
                case FileRequestKind.write_at:
                case FileRequestKind.write:
                case FileRequestKind.set_size:
                case FileRequestKind.set_pos:
                case FileRequestKind.sync:
                case FileRequestKind.rename:
                case FileRequestKind.replace:
                case FileRequestKind.remove:
                case FileRequestKind.create_directory:
                case FileRequestKind.remove_directory:
                case FileRequestKind.sync_directory:
                    break;
                case FileRequestKind.format:
                    assert(request.path().length == 0);
                    break;
            }
            operation.complete(result, FileCallbackContext.thread, count, at_end);
        }
    }

    static bool notified(ref FileOperation operation, FileCallbackContext context) nothrow @nogc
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
    assert(local.started && network.started && !nested.started);
    assert(!table.mount("share", nested.binding()));
    assert(!table.mount("", nested.binding()));
    assert(!table.mount("//relative", nested.binding()));
    assert(!table.mount("bad/", nested.binding()));

    size_t completions;
    FileOperation operation, another;
    operation.user_data = &completions;
    operation.callback = &notified;
    another.user_data = &completions;
    another.callback = &notified;

    void run(ref Backend target, FileRequest request) nothrow @nogc
    {
        auto before = completions;
        assert(table.submit(operation, request) == FileAdmission.accepted);
        assert(target.pending is &operation);
        target.dispatch();
        assert(completions == before + 1);
    }

    assert(table.submit(operation, FileRequest.format("/share/child")) == FileAdmission.invalid);
    run(network, FileRequest.format("/share"));
    operation.reset();
    run(local, FileRequest.format());
    operation.reset();

    FileAttributes attributes;
    run(local, FileRequest.stat("", attributes));
    assert(attributes.size == 0);
    operation.reset();
    run(network, FileRequest.stat("/share", attributes));
    assert(attributes.size == 0);
    operation.reset();
    assert(table.submit(operation, FileRequest.stat("//share", attributes)) == FileAdmission.invalid);
    assert(table.submit(operation, FileRequest.stat("C:/share", attributes)) == FileAdmission.invalid);
    run(local, FileRequest.stat("shared.txt", attributes));
    assert(attributes.size == "shared.txt".length);
    operation.reset();
    run(network, FileRequest.stat("share", attributes));
    assert(attributes.size == 0);
    operation.reset();
    FileVolumeInfo volume;
    run(network, FileRequest.volume_info("share/child", volume));
    assert(volume.total == "child".length);
    operation.reset();
    assert(table.submit(operation, FileRequest.stat("share/../local", attributes)) == FileAdmission.invalid);
    assert(table.submit(operation, FileRequest.stat("share//logs", attributes)) == FileAdmission.invalid);
    assert(table.submit(operation, FileRequest.stat("share/a\\b", attributes)) == FileAdmission.invalid);

    FileHandle file;
    auto request = FileRequest.open(file, "share/nested/image", FileOpenMode.ReadExisting);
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
    run(network, FileRequest.read_at(file, data[], 0));
    assert(operation.bytes_transferred() == 1 && data[0] == 42);
    operation.reset();
    assert(file.is_open());
    run(network, FileRequest.read(file, data[]));
    assert(operation.bytes_transferred() == 1);
    operation.reset();
    ulong position;
    run(network, FileRequest.get_pos(file, position));
    assert(position == 1);
    operation.reset();
    ulong opened_size;
    run(network, FileRequest.get_size(file, opened_size));
    assert(opened_size == 1);
    operation.reset();
    run(network, FileRequest.close(file));
    operation.reset();
    assert(table.submit(operation, FileRequest.read_at(file, data[], 0)) == FileAdmission.invalid);
    run(nested, request);
    operation.reset();
    run(nested, FileRequest.close(file));
    operation.reset();

    assert(table.submit(operation, FileRequest.open(file, "share/missing", FileOpenMode.ReadExisting)) == FileAdmission.accepted);
    assert(operation.cancel());
    network.dispatch();
    assert(operation.state() == FileOperationState.cancelled);
    operation.reset();
    run(network, FileRequest.open(file, "share/missing", FileOpenMode.ReadExisting));
    assert(operation.result().failed());
    operation.reset();
    run(local, FileRequest.open(file, "image", FileOpenMode.ReadExisting));
    operation.reset();
    run(local, FileRequest.close(file));
    operation.reset();

    assert(table.mount("mirror", network.binding()));
    assert(!table.mount("extra", network.binding()));
    assert(table.submit(operation, FileRequest.rename("share/a", "/mirror/b")) == FileAdmission.cross_mount);
    assert(table.submit(operation, FileRequest.rename("share/a", "share/nested/b")) == FileAdmission.cross_mount);
    assert(table.submit(operation, FileRequest.replace("share/a", "share/b")) == FileAdmission.unsupported);
    assert(table.submit(operation, FileRequest.replace("stage", "image")) == FileAdmission.accepted);
    assert(local.pending.request().destination() == "image");
    local.dispatch();
    assert(operation.result().succeeded());
    operation.reset();

    DirectoryHandle directory;
    DirEntry entry;
    run(network, FileRequest.open_directory_for_create(directory, "share/logs"));
    assert(directory.is_open());
    operation.reset();
    run(network, FileRequest.read_directory(directory, entry));
    assert(operation.end_of_directory());
    operation.reset();
    run(network, FileRequest.close_directory(directory));
    operation.reset();

    assert(table.submit(operation, FileRequest.stat("share/a", attributes)) == FileAdmission.accepted);
    assert(table.submit(another, FileRequest.open(file, "share/b", FileOpenMode.ReadExisting)) == FileAdmission.busy);
    assert(another.state() == FileOperationState.idle);
    network.dispatch();
    operation.reset();
    run(network, FileRequest.open(file, "share/b", FileOpenMode.ReadExisting));
    operation.reset();
    run(network, FileRequest.close(file));
}
