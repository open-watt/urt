module urt.file.sync;

import urt.file : file_result, FileQueueSupported;
import urt.file.types : DirEntry, EmbeddedFileWorkerSupported, FileAttributes,
    FileOpenFlags, FileOpenMode, FileResult;
import urt.mem : alloc, free;
import urt.result;

static if (FileQueueSupported || EmbeddedFileWorkerSupported)
{
    import urt.file : FileAdmission, FileBackend, FileBackendCall, FileCallbackContext,
        FileOperation, FileRequest, file_backends, file_mounts;
    import urt.sync.semaphore : Semaphore;
}

version (Windows) version = NativeFilesystem;
else version (Posix) version = NativeFilesystem;

version (NativeFilesystem)
{
    static import storage = urt.driver.fs.native;
    enum file_supports_rename = true;
}
else
{
    import urt.file.embedded_compat : EmbeddedLegacyStorage;
    alias storage = EmbeddedLegacyStorage;
    enum file_supports_rename = storage.file_supports_rename;
}

alias File = storage.File;
alias Directory = storage.Directory;
alias SystemTime = void;

nothrow @nogc:

bool file_exists(const(char)[] path)
    => wait_for_storage(() => storage.file_exists(path));

Result delete_file(const(char)[] path)
    => wait_for_storage(() => storage.delete_file(path));

Result rename_file(const(char)[] oldPath, const(char)[] newPath)
    => wait_for_storage(() => storage.rename_file(oldPath, newPath));

Result copy_file(const(char)[] oldPath, const(char)[] newPath, bool overwriteExisting = false)
{
    version (Windows)
        return wait_for_storage(() => storage.copy_file(oldPath, newPath, overwriteExisting));
    else
    {
        // byte-copy through this module's own File API, which covers every
        // backend alike; only Windows has a native copy worth preferring
        if (!overwriteExisting && file_exists(newPath))
            return InternalResult.already_exists;

        File src, dst;
        Result r = src.open(oldPath, FileOpenMode.ReadExisting, FileOpenFlags.Sequential);
        if (!r)
            return r;
        r = dst.open(newPath, FileOpenMode.WriteTruncate);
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
            delete_file(newPath); // don't leave a half-written target behind
        return r;
    }
}

Result get_path(ref const File file, ref char[] buffer)
    => wait_for_storage(() => storage.get_path(file, buffer));

Result set_file_times(ref File file, const SystemTime* createTime,
                      const SystemTime* accessTime, const SystemTime* writeTime);

Result get_file_attributes(const(char)[] path, out FileAttributes outAttributes)
    => wait_for_storage(() => storage.get_file_attributes(path, outAttributes));

Result get_attributes(ref const File file, out FileAttributes outAttributes)
    => wait_for_storage(() => storage.get_attributes(file, outAttributes));

void[] load_file(const(char)[] path)
{
    File f;
    Result r = f.open(path, FileOpenMode.ReadExisting);
    if (!r)
    {
        if (r.file_result == FileResult.NotFound)
            return null;
        return null; // TODO: are there any errors we can handle?
    }
    ulong size = f.get_size();
    if (size > size_t.max)
    {
        f.close();
        return null;
    }
    void[] buffer = alloc(cast(size_t)size);
    size_t bytesRead;
    r = f.read(buffer[], bytesRead);
    f.close();
    if (!r)
    {
        free(buffer);
        return null;
    }
    return buffer[0..bytesRead];
}

Result save_file(const(char)[] path, const(void)[] data)
    => wait_for_storage(() => save_file_data(path, data));

Result create_directory(const(char)[] path)
    => wait_for_storage(() => storage.create_directory(path));

Result remove_directory(const(char)[] path)
    => wait_for_storage(() => storage.remove_directory(path));

Result sync_directory(const(char)[] path)
    => wait_for_storage(() => storage.sync_directory(path));

Result open(ref Directory dir, const(char)[] path)
    => wait_for_storage(() => storage.open(dir, path));

// A flat backend can scan a directory prefix before its first file exists.
Result open_for_create(ref Directory dir, const(char)[] path)
    => wait_for_storage(() => storage.open_for_create(dir, path));

bool read(ref Directory dir, out DirEntry entry)
{
    bool at_end;
    return read(dir, entry, at_end).succeeded() && !at_end;
}

Result read(ref Directory dir, out DirEntry entry, out bool at_end)
    => wait_for_storage(() => storage.read(dir, entry, at_end));

void close(ref Directory dir)
{
    wait_for_storage(()
    {
        storage.close(dir);
    });
}

bool is_open(ref const Directory dir)
    => storage.is_open(dir);

Result open(ref File file, const(char)[] path, FileOpenMode mode, FileOpenFlags openFlags = FileOpenFlags.None)
    => wait_for_storage(() => storage.open(file, path, mode, openFlags));

bool is_open(ref const File file)
    => storage.is_open(file);

void close(ref File file)
{
    wait_for_storage(()
    {
        storage.close(file);
    });
}

ulong get_size(ref const File file)
{
    ulong size;
    wait_for_storage(() => storage.get_size(file, size));
    return size;
}


Result set_size(ref File file, ulong size)
    => wait_for_storage(() => storage.set_size(file, size));

ulong get_pos(ref const File file)
    => wait_for_storage(() => storage.get_pos(file));

Result set_pos(ref File file, ulong offset)
    => wait_for_storage(() => storage.set_pos(file, offset));

Result read(ref File file, void[] buffer, out size_t bytesRead)
    => wait_for_storage(() => storage.read(file, buffer, bytesRead));

Result read_at(ref File file, void[] buffer, ulong offset, out size_t bytesRead)
    => wait_for_storage(() => storage.read_at(file, buffer, offset, bytesRead));

Result write(ref File file, const(void)[] data, out size_t bytesWritten)
    => wait_for_storage(() => storage.write(file, data, bytesWritten));

Result write_at(ref File file, const(void)[] data, ulong offset, out size_t bytesWritten)
    => wait_for_storage(() => storage.write_at(file, data, offset, bytesWritten));

Result flush(ref File file)
    => wait_for_storage(() => storage.flush(file));

Result get_temp_filename(ref char[] buffer, const(char)[] dstDir, const(char)[] prefix)
    => wait_for_storage(() => storage.get_temp_filename(buffer, dstDir, prefix));

package(urt) Result save_file_data(const(char)[] path, const(void)[] data)
{
    File f;
    Result r = storage.open(f, path, FileOpenMode.WriteTruncate);
    if (!r)
        return r;
    size_t written;
    r = storage.write(f, data, written);
    storage.close(f);
    if (!r)
        return r;
    if (written != data.length)
        return InternalResult.failed;
    return Result.success;
}


private:

T wait_for_storage(T)(scope T delegate() nothrow @nogc work)
{
    static if (FileQueueSupported || EmbeddedFileWorkerSupported)
    {
        static if (FileQueueSupported)
        {
            auto backend = file_backends.find("native");
            immutable available = file_mounts.has_root() && backend.available();
        }
        else
        {
            import urt.driver.fs.preempt_worker : embedded_file_worker_running, on_embedded_file_worker;
            // A callback already runs in the only task allowed to touch storage.
            if (on_embedded_file_worker())
                return work();
            immutable available = embedded_file_worker_running();
        }
        if (available)
        {
            static if (!is(T == void))
                T result;

            scope FileBackendCall call = ()
            {
                static if (is(T == void))
                    work();
                else
                    result = work();
            };

            static if (FileQueueSupported)
                immutable admission = wait_for_native_callback(backend, &call);
            else
                immutable admission = wait_for_embedded_callback(&call);
            if (admission == FileAdmission.accepted)
            {
                static if (is(T == void))
                    return;
                else
                    return result;
            }
            static if (EmbeddedFileWorkerSupported)
            {
                static if (is(T == Result))
                    return InternalResult.failed;
                else static if (is(T == void))
                    return;
                else
                    return T.init;
            }
            if (admission == FileAdmission.busy)
            {
                static if (is(T == Result))
                    return InternalResult.failed;
                else static if (is(T == void))
                    return work();
                else
                    return T.init;
            }
        }
    }

    // Applications can use the legacy API before configuring a filesystem.
    return work();
}

static if (EmbeddedFileWorkerSupported)
{
    import urt.atomic : MemoryOrder, atomicLoad, atomicStore;
    import urt.driver.fs.preempt_worker : submit_storage_call;

    struct StorageCompletion
    {
        Semaphore done;
        shared bool returned;
    }

    extern(C) void vTaskDelay(uint ticks);

    FileAdmission wait_for_embedded_callback(FileBackendCall* call)
    {
        StorageCompletion completion;
        if (!completion.done.init())
            return FileAdmission.unsupported;
        scope(exit) completion.done.destroy();

        FileOperation operation;
        operation.user_data = &completion;
        operation.callback = &notify_embedded_waiter;
        FileAdmission admission;
        while ((admission = submit_storage_call(operation, call)) == FileAdmission.busy)
            vTaskDelay(1);
        if (admission == FileAdmission.accepted)
        {
            completion.done.wait();
            // A higher-priority waiter can wake before the semaphore give returns.
            while (!atomicLoad!(MemoryOrder.acquire)(completion.returned))
                vTaskDelay(1);
        }
        return admission;
    }

    bool notify_embedded_waiter(ref FileOperation operation, FileCallbackContext)
    {
        auto completion = cast(StorageCompletion*)operation.user_data;
        completion.done.signal();
        atomicStore!(MemoryOrder.release)(completion.returned, true);
        return false;
    }
}

static if (FileQueueSupported)
{
    package(urt) FileAdmission wait_for_native_callback(FileBackend backend, FileBackendCall* call)
    {
        Semaphore done;
        if (!done.init())
            return FileAdmission.unsupported;
        scope(exit) done.destroy();

        FileOperation operation;
        operation.user_data = &done;
        operation.callback = &notify_waiter;
        auto admission = backend.submit(operation, FileRequest.backend_call(call));
        if (admission != FileAdmission.accepted)
            return admission;

        done.wait();
        return admission;
    }

    bool notify_waiter(ref FileOperation operation, FileCallbackContext context)
    {
        (cast(Semaphore*)operation.user_data).signal();
        return false;
    }
}
