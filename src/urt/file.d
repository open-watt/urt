module urt.file;

import urt.atomic : MemoryOrder, atomicLoad, atomicStore, cas;
import urt.internal.file_dispatch;
import urt.mem : alloc, free;
import urt.time : SysTime;

public import urt.result;

version (Windows) version = NativeFilesystem;
else version (linux) version = NativeFilesystem;

version (UseLittleFS) version = EmbeddedFilesystem;
else version (UseSpiffs) version = EmbeddedFilesystem;
else version (UseTuyaUF) version = EmbeddedFilesystem;

version (NativeFilesystem)
    static import native = urt.driver.fs.native;
else version (EmbeddedFilesystem)
    static import worker = urt.driver.fs.preempt_worker;

nothrow @nogc:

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

struct File
{
    @disable this(this);

package(urt):

    void* user_data;
    HandleBinding binding;
}

struct Directory
{
    @disable this(this);

package(urt):

    void* user_data;
    HandleBinding binding;
}

alias FileCompletion = bool function(ref FileRequest, FileCallbackContext) nothrow @nogc;

// Keep the request, its buffers, and its handle alive until the callback.
// Submission reports admission. The callback reports the final outcome.

// Mounted paths are rooted at the configured filesystem. native_path accepts an OS path on desktop.
FileAdmission open(ref FileRequest request, ref File file, const(char)[] path, FileOpenMode mode, FileOpenFlags flags = FileOpenFlags.None, bool native_path = false)
    => submit_file(request, Command.open(file, path, mode, flags), native_path);

FileAdmission read(ref FileRequest request, ref File file, void[] buffer)
    => submit_file(request, Command.read(file, buffer));

FileAdmission read_at(ref FileRequest request, ref File file, void[] buffer, ulong offset)
    => submit_file(request, Command.read_at(file, buffer, offset));

FileAdmission write(ref FileRequest request, ref File file, const(void)[] data)
    => submit_file(request, Command.write(file, data));

FileAdmission write_at(ref FileRequest request, ref File file, const(void)[] data, ulong offset)
    => submit_file(request, Command.write_at(file, data, offset));

FileAdmission get_size(ref FileRequest request, ref File file, ref ulong size)
    => submit_file(request, Command.get_size(file, size));

FileAdmission set_size(ref FileRequest request, ref File file, ulong size)
    => submit_file(request, Command.set_size(file, size));

FileAdmission get_pos(ref FileRequest request, ref File file, ref ulong position)
    => submit_file(request, Command.get_pos(file, position));

FileAdmission set_pos(ref FileRequest request, ref File file, ulong position)
    => submit_file(request, Command.set_pos(file, position));

FileAdmission flush(ref FileRequest request, ref File file)
    => submit_file(request, Command.sync(file));

FileAdmission close(ref FileRequest request, ref File file)
    => submit_file(request, Command.close(file));

FileAdmission get_file_attributes(ref FileRequest request, const(char)[] path, ref FileAttributes attributes, bool native_path = false)
    => submit_file(request, Command.stat(path, attributes), native_path);

FileAdmission get_volume_info(ref FileRequest request, const(char)[] path, ref FileVolumeInfo info)
    => submit_file(request, Command.volume_info(path, info));

FileAdmission rename_file(ref FileRequest request, const(char)[] source, const(char)[] destination)
    => submit_file(request, Command.rename(source, destination));

FileAdmission replace_file(ref FileRequest request, const(char)[] source, const(char)[] destination)
    => submit_file(request, Command.replace(source, destination));

FileAdmission delete_file(ref FileRequest request, const(char)[] path)
    => submit_file(request, Command.remove(path));

FileAdmission create_directory(ref FileRequest request, const(char)[] path)
    => submit_file(request, Command.create_directory(path));

FileAdmission remove_directory(ref FileRequest request, const(char)[] path)
    => submit_file(request, Command.remove_directory(path));

FileAdmission sync_directory(ref FileRequest request, const(char)[] path)
    => submit_file(request, Command.sync_directory(path));

FileAdmission open(ref FileRequest request, ref Directory directory, const(char)[] path)
    => submit_file(request, Command.open_directory(directory, path));

FileAdmission open_for_create(ref FileRequest request, ref Directory directory, const(char)[] path)
    => submit_file(request, Command.open_directory_for_create(directory, path));

FileAdmission read(ref FileRequest request, ref Directory directory, ref DirEntry entry)
    => submit_file(request, Command.read_directory(directory, entry));

FileAdmission close(ref FileRequest request, ref Directory directory)
    => submit_file(request, Command.close_directory(directory));

// Formatting selects an exact mount. An empty prefix selects the root.
FileAdmission format_filesystem(ref FileRequest request, const(char)[] prefix = null)
    => submit_file(request, Command.format(prefix));

bool file_request_done(ref const FileRequest request)
    => request.is_done();

Result file_request_result(ref const FileRequest request)
    => request.result();

size_t file_request_bytes(ref const FileRequest request)
    => request.bytes_transferred();

bool file_request_eof(ref const FileRequest request)
    => request.end_of_directory();

bool cancel_file_request(ref FileRequest request)
    => request.cancel();

void reset_file_request(ref FileRequest request)
{
    request.reset();
}

bool has_root_filesystem()
    => file_mounts.has_root();

enum FileCaps : ubyte
{
    none = 0,
    rename = 1 << 0,
    atomic_replace = 1 << 1,
    format = 1 << 2,
    volume_info = 1 << 3,
    empty_directories = 1 << 4, // A directory can exist without any entries.
}

// An invalid or unmounted path has no capabilities.
FileCaps file_caps(const(char)[] path)
{
    auto ops = file_mounts.operations(path);
    return ops ? ops.caps : FileCaps.none;
}

bool mount_file_backend(const(char)[] prefix, const(char)[] name)
    => mount_registered_filesystem(prefix, name);

// Keep the operation, context, and all referenced storage alive until the
// callback hands ownership back. The state can become terminal before delivery.
// A callback must finish using the request before it signals another context.
// A fibre can await a latched callback notification through its own scheduler,
// then read the terminal state. The callback must never resume the fibre itself.
struct FileRequest
{
nothrow @nogc:

    @disable this(this);

    FileCompletion callback;
    void* user_data;

package(urt):

    RequestState state() const
        => atomicLoad!(MemoryOrder.acquire)(_state);

    bool is_done() const
    {
        const current = state();
        return current == RequestState.complete || current == RequestState.cancelled;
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
        => cas(&_state, RequestState.queued, RequestState.cancel_requested);

    // Call after callback delivery (or as the callback takes ownership).
    void reset()
    {
        assert(is_done());
        atomicStore!(MemoryOrder.release)(_state, RequestState.idle);
    }

    // A backend calls accept only when it can enqueue the request. Once
    // accepted, it must publish the queued operation to its executor.
    bool accept(Command request)
    {
        if (!callback || !cas(&_state, RequestState.idle, RequestState.queued))
            return false;
        _request = request;
        return true;
    }

    // Call after the executor acquires the accepted request from its queue.
    // Cancellation is completed here before it can have storage side effects.
    bool begin_execution(FileCallbackContext context, out bool wake)
    {
        if (cas(&_state, RequestState.queued, RequestState.running))
            return true;
        if (cas(&_state, RequestState.cancel_requested, RequestState.finishing))
            wake = finish(RequestState.cancelled, InternalResult.aborted, 0, false, context);
        return false;
    }

    // Available to the executor after it acquires the operation.
    Command request()
        => _request;

    // Return true if the callback requested a scheduler wake.
    bool complete(Result result, FileCallbackContext context, size_t bytes = 0, bool end_of_directory = false)
    {
        if (!cas(&_state, RequestState.running, RequestState.finishing))
            return false;
        return finish(RequestState.complete, result, bytes, end_of_directory, context);
    }


private:

    Command _request;
    shared RequestState _state;
    Result _result;
    size_t _bytes;
    bool _end_of_directory;

    bool finish(RequestState terminal, Result result, size_t bytes, bool end_of_directory, FileCallbackContext context)
    {
        auto notify = callback;
        _result = result;
        _bytes = bytes;
        _end_of_directory = end_of_directory;
        _request.release_mount(terminal == RequestState.complete && result.succeeded());
        atomicStore!(MemoryOrder.release)(_state, terminal);
        return notify(this, context);
    }

package(urt):

    bool blocking;
}

// Synchronous compatibility API.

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

alias SystemTime = void;

bool file_exists(const(char)[] path)
{
    FileAttributes attributes;
    version (NativeFilesystem)
    {
        auto command = Command.stat(path, attributes);
        if (!command.uses_external_mount())
            return wait_for_native(()
                => native.file_exists(path) ? Result.success : InternalResult.failed).succeeded();
    }
    return get_file_attributes(path, attributes).succeeded();
}

Result delete_file(const(char)[] path)
    => wait_for_request(Command.remove(path));

Result rename_file(const(char)[] old_path, const(char)[] new_path)
    => wait_for_request(Command.rename(old_path, new_path));

Result replace_file(const(char)[] old_path, const(char)[] new_path)
    => wait_for_request(Command.replace(old_path, new_path));

Result copy_file(const(char)[] old_path, const(char)[] new_path, bool overwrite_existing = false)
{
    version (Windows)
        return wait_for_native(()
            => native.copy_file(old_path, new_path, overwrite_existing));
    else
    {
        // byte-copy through this module's own File API, which covers every
        // backend alike; only Windows has a native copy worth preferring
        if (!overwrite_existing && file_exists(new_path))
            return InternalResult.already_exists;

        File src, dst;
        Result r = src.open(old_path, FileOpenMode.ReadExisting, FileOpenFlags.Sequential);
        if (!r)
            return r;
        r = dst.open(new_path, FileOpenMode.WriteTruncate);
        if (!r)
        {
            src.close();
            return r;
        }

        ubyte[4096] buffer = void;
        for (;;)
        {
            size_t got;
            r = src.read(buffer[], got);
            if (!r || got == 0)
                break;
            size_t written;
            r = dst.write(buffer[0 .. got], written);
            if (!r)
                break;
            if (written != got)
            {
                r = InternalResult.failed;
                break;
            }
        }
        src.close();
        dst.close();
        if (!r)
            delete_file(new_path); // don't leave a half-written target behind
        return r;
    }
}

Result get_path(ref const File file, ref char[] buffer)
{
    version (NativeFilesystem)
        return wait_for_native(()
            => native.get_path(file, buffer));
    else
        return InternalResult.unsupported;
}

Result set_file_times(ref File file, const SystemTime* create_time, const SystemTime* access_time, const SystemTime* write_time);

Result get_volume_info(const(char)[] path, out FileVolumeInfo info)
    => wait_for_request(Command.volume_info(path, info));

Result get_file_attributes(const(char)[] path, out FileAttributes out_attributes)
    => wait_for_request(Command.stat(path, out_attributes));

Result get_attributes(ref const File file, out FileAttributes out_attributes)
{
    version (NativeFilesystem)
        return wait_for_native(()
            => native.get_attributes(file, out_attributes));
    else
        return wait_for_request(Command.get_size(*cast(File*)&file, out_attributes.size));
}

void[] load_file(const(char)[] path)
{
    File f;
    Result r = f.open(path, FileOpenMode.ReadExisting);
    if (!r)
        return null;
    ulong size = f.get_size();
    if (size > size_t.max)
    {
        f.close();
        return null;
    }
    void[] buffer = alloc(cast(size_t)size);
    size_t bytes_read;
    r = f.read(buffer[], bytes_read);
    f.close();
    if (!r)
    {
        free(buffer);
        return null;
    }
    return buffer[0..bytes_read];
}

Result save_file(const(char)[] path, const(void)[] data)
{
    version (NativeFilesystem)
        return wait_for_native(()
            => save_file_data(path, data));
    else
        return save_file_data(path, data);
}

Result create_directory(const(char)[] path)
    => wait_for_request(Command.create_directory(path));

Result remove_directory(const(char)[] path)
    => wait_for_request(Command.remove_directory(path));

Result sync_directory(const(char)[] path)
    => wait_for_request(Command.sync_directory(path));

Result open(ref Directory dir, const(char)[] path)
    => wait_for_request(Command.open_directory(dir, path));

// A flat backend can scan a directory prefix before its first file exists.
Result open_for_create(ref Directory dir, const(char)[] path)
    => wait_for_request(Command.open_directory_for_create(dir, path));

bool read(ref Directory dir, out DirEntry entry)
{
    bool at_end;
    return read(dir, entry, at_end).succeeded() && !at_end;
}

Result read(ref Directory dir, out DirEntry entry, out bool at_end)
{
    size_t bytes;
    return wait_for_request(Command.read_directory(dir, entry), bytes, at_end);
}

void close(ref Directory dir)
{
    wait_for_request(Command.close_directory(dir));
}

bool is_open(ref const Directory dir)
    => dir.user_data !is null;

Result open(ref File file, const(char)[] path, FileOpenMode mode, FileOpenFlags open_flags = FileOpenFlags.None)
    => wait_for_request(Command.open(file, path, mode, open_flags));

bool is_open(ref const File file)
    => file.user_data !is null;

void close(ref File file)
{
    wait_for_request(Command.close(file));
}

ulong get_size(ref const File file)
{
    ulong size;
    wait_for_request(Command.get_size(*cast(File*)&file, size));
    return size;
}

Result set_size(ref File file, ulong size)
    => wait_for_request(Command.set_size(file, size));

ulong get_pos(ref const File file)
{
    ulong position;
    wait_for_request(Command.get_pos(*cast(File*)&file, position));
    return position;
}

Result set_pos(ref File file, ulong offset)
    => wait_for_request(Command.set_pos(file, offset));

Result read(ref File file, void[] buffer, out size_t bytes_read)
    => wait_for_request(Command.read(file, buffer), bytes_read);

Result read_at(ref File file, void[] buffer, ulong offset, out size_t bytes_read)
    => wait_for_request(Command.read_at(file, buffer, offset), bytes_read);

Result write(ref File file, const(void)[] data, out size_t bytes_written)
    => wait_for_request(Command.write(file, data), bytes_written);

Result write_at(ref File file, const(void)[] data, ulong offset, out size_t bytes_written)
    => wait_for_request(Command.write_at(file, data, offset), bytes_written);

Result flush(ref File file)
    => wait_for_request(Command.sync(file));

Result get_temp_filename(ref char[] buffer, const(char)[] dst_dir, const(char)[] prefix)
{
    version (NativeFilesystem)
        return wait_for_native(()
            => native.get_temp_filename(buffer, dst_dir, prefix));
    else
        return InternalResult.unsupported;
}

package(urt) Result save_file_data(const(char)[] path, const(void)[] data)
{
    File f;
    Result r = open(f, path, FileOpenMode.WriteTruncate);
    if (!r)
        return r;
    size_t written;
    r = write(f, data, written);
    close(f);
    if (!r)
        return r;
    if (written != data.length)
        return InternalResult.failed;
    return Result.success;
}


private:

Result wait_for_request(Command command)
{
    size_t bytes;
    return wait_for_request(command, bytes);
}

Result wait_for_request(Command command, out size_t bytes)
{
    bool at_end;
    return wait_for_request(command, bytes, at_end);
}

Result wait_for_request(Command command, out size_t bytes, out bool at_end)
{
    Result result;
    version (NativeFilesystem)
        auto admission = native.wait_for_file_command(command, result, bytes, at_end);
    else version (EmbeddedFilesystem)
    {
        FileRequest request;
        const admission = worker.wait_for_mounted_file(request, command);
        result = request.result();
        bytes = request.bytes_transferred();
        at_end = request.end_of_directory();
    }
    else
        enum admission = FileAdmission.unsupported;
    return synchronous_result(admission, result);
}

version (NativeFilesystem)
{
    Result wait_for_native(scope Result delegate() nothrow @nogc work)
    {
        Result result;
        scope FileBackendCall call = () { result = work(); };
        const admission = native.wait_for_file_call(&call);
        return synchronous_result(admission, result);
    }
}

Result synchronous_result(FileAdmission admission, Result result)
{
    final switch (admission)
    {
        case FileAdmission.accepted: return result;
        case FileAdmission.invalid:
        case FileAdmission.cross_mount: return InternalResult.invalid_parameter;
        case FileAdmission.busy: return InternalResult.failed;
        case FileAdmission.unsupported: return InternalResult.unsupported;
    }
}

FileResult map_file_result(Result result)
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
