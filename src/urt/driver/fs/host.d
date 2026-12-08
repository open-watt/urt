module urt.driver.fs.host;

import urt.atomic : MemoryOrder, atomicExchange, atomicLoad, atomicStore;
import urt.file;
import urt.result : InternalResult, Result;

static import native = urt.driver.fs.native;

nothrow @nogc:

// POSIX rename provides atomic namespace replacement on a supporting
// filesystem when both paths are on that filesystem. Windows MoveFile does
// not replace an existing destination.
version (linux) private enum FileRenameReplaces = true;
else private enum FileRenameReplaces = false;

static if (FileQueueSupported)
{
    import urt.sync.semaphore : Semaphore;
    import urt.sync.spsc : SPSCRing;
    import urt.thread : Thread, ThreadId, current_thread_id, thread_join, thread_spawn;

    bool register_native_filesystem()
        => file_backends.register("native", _worker.backend());

    package(urt) FileAdmission wait_for_file_call(FileBackendCall* call)
    {
        auto backend = file_backends.find("native");
        if (file_mounts.has_root() && backend.available())
        {
            auto admission = wait_for_native_callback(backend, call);
            if (admission != FileAdmission.unsupported && admission != FileAdmission.invalid)
                return admission;
        }

        // Legacy callers may run before runtime initialization.
        (*call)();
        return FileAdmission.accepted;
    }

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

    private bool notify_waiter(ref FileOperation operation, FileCallbackContext context)
    {
        (cast(Semaphore*)operation.user_data).signal();
        return false;
    }

    // One submitter owns this queue. Keep it at a stable address from start
    // through stop. Callbacks run on the worker and can signal a reactor or
    // fibre scheduler. They must not submit to or stop this queue.
    private struct FileQueue
    {
    nothrow @nogc:
        @disable this(this);

        enum capacity = 7;

        FileBackend backend()
            => FileBackend(&this, &_backend_ops);

        bool start()
        {
            if (_worker)
                return true;
            if (!_wake.init())
                return false;
            _jobs.init();
            _owner = current_thread_id();
            atomicStore!(MemoryOrder.relaxed)(_stopping, false);
            _worker = thread_spawn(&run);
            if (!_worker)
                _wake.destroy();
            return _worker !is null;
        }

        // Drains accepted requests and joins the worker. Call during teardown,
        // outside of the reactor. A stopped queue can be restarted.
        void stop()
        {
            if (!_worker)
                return;
            assert(current_thread_id() == _owner);
            atomicStore!(MemoryOrder.release)(_stopping, true);
            _wake.signal();
            thread_join(_worker);
            _worker = null;
            _wake.destroy();
        }

        // No storage calls, memory allocations or wait for queue space.
        // The callback can be delivered before submit returns. From interrupt
        // context the callback return value is the scheduler wake indication.
        FileAdmission submit(ref FileOperation operation, FileRequest request)
        {
            if (!_worker || current_thread_id() != _owner ||
                request.kind() == FileRequestKind.invalid || !operation.callback ||
                operation.state() != FileOperationState.idle)
                return FileAdmission.invalid;

            if (request.kind() == FileRequestKind.format ||
                (request.kind() == FileRequestKind.replace && !FileRenameReplaces))
                return FileAdmission.unsupported;

            const reserved = _jobs.free_space() == 0;
            if (reserved && (request.kind() != FileRequestKind.backend_call ||
                atomicLoad!(MemoryOrder.acquire)(_reserved) != 0))
                return FileAdmission.busy;

            if (!operation.accept(request))
                return FileAdmission.invalid;

            if (reserved)
                atomicStore!(MemoryOrder.release)(_reserved, cast(size_t)&operation);
            else
            {
                *_jobs.reserve() = cast(size_t)&operation;
                _jobs.commit();
            }
            _wake.signal();
            return FileAdmission.accepted;
        }

    private:
        static immutable FileBackendOps _backend_ops =
            FileBackendOps(&submit_backend, &start_backend, &stop_backend, FileRenameReplaces);

        static FileAdmission submit_backend(void* context, ref FileOperation operation, FileRequest request)
            => (cast(FileQueue*)context).submit(operation, request);

        static bool start_backend(void* context)
            => (cast(FileQueue*)context).start();

        static void stop_backend(void* context)
        {
            (cast(FileQueue*)context).stop();
        }


        Thread _worker;
        ThreadId _owner;
        shared bool _stopping;
        // The submitter can issue one blocking request even when the async ring is full.
        shared size_t _reserved;
        Semaphore _wake;
        // The ring's bulk methods require value-copyable elements.
        SPSCRing!(size_t, capacity + 1) _jobs;

        void run()
        {
            for (;;)
            {
                _wake.wait();
                auto slot = _jobs.peek();
                auto next = slot ? *slot : atomicExchange!(MemoryOrder.acquire)(&_reserved, cast(size_t)0);
                if (slot)
                    _jobs.pop(1);
                if (next == 0)
                {
                    if (atomicLoad!(MemoryOrder.acquire)(_stopping))
                        return;
                    continue;
                }

                auto operation = cast(FileOperation*)next;
                bool wake;
                if (!operation.begin_execution(FileCallbackContext.thread, wake))
                    continue;

                auto request = operation.request();
                size_t bytes;
                bool end_of_directory;
                auto result = execute(request, bytes, end_of_directory);
                operation.complete(result, FileCallbackContext.thread, bytes, end_of_directory);
            }
        }
    }

private:

    __gshared FileQueue _worker;

    bool native_paths_fit(ref const FileRequest request)
    {
        import urt.mem.temp : TempMemSize;

        // The native wrappers convert paths in the thread-local temp arena.
        // Keep both path conversions within half the arena so a wrap cannot
        // overwrite the first path. Leave room for terminators and alignment.
        enum scratch = TempMemSize / 2 - 16;
        version (Windows)
        {
            // Directory enumeration first appends a wildcard to the UTF-8
            // path, then converts that temporary string to UTF-16.
            if (request.kind() == FileRequestKind.open_directory ||
                request.kind() == FileRequestKind.open_directory_for_create)
                return request.path().length <= scratch / (1 + wchar.sizeof);
            enum limit = scratch / wchar.sizeof;
        }
        else
            enum limit = scratch;

        return request.path().length <= limit &&
            request.destination().length <= limit - request.path().length;
    }

    Result execute(ref FileRequest request, out size_t bytes, out bool end_of_directory)
    {
        if (!native_paths_fit(request))
            return InternalResult.out_of_range;

        // The native mount starts at the working directory.
        auto path = request.path();
        auto destination = request.destination();
        if (request.is_mounted())
        {
            if (path.length == 0)
                path = ".";
            if (destination.length == 0 &&
                (request.kind() == FileRequestKind.rename || request.kind() == FileRequestKind.replace))
                destination = ".";
        }

        final switch (request.kind())
        {
            case FileRequestKind.invalid:
                return InternalResult.invalid_parameter;
            case FileRequestKind.format:
                return InternalResult.unsupported;
            case FileRequestKind.backend_call:
                (*request.callback_work())();
                return Result.success;
            case FileRequestKind.open:
                return native.open(request.file()._native, path, request.mode(), request.flags());
            case FileRequestKind.read_at:
                return native.read_at(request.file()._native, request.read_buffer(), request.offset(), bytes);
            case FileRequestKind.write_at:
                return native.write_at(request.file()._native, request.write_buffer(), request.offset(), bytes);
            case FileRequestKind.read:
                return native.read(request.file()._native, request.read_buffer(), bytes);
            case FileRequestKind.write:
                return native.write(request.file()._native, request.write_buffer(), bytes);
            case FileRequestKind.set_size:
                return native.set_size(request.file()._native, request.offset());
            case FileRequestKind.get_pos:
                return native.get_pos(request.file()._native, *request.size_output());
            case FileRequestKind.set_pos:
                return native.set_pos(request.file()._native, request.offset());
            case FileRequestKind.get_size:
                return native.get_size(request.file()._native, *request.size_output());
            case FileRequestKind.sync:
                return native.flush(request.file()._native);
            case FileRequestKind.close:
                native.close(request.file()._native);
                return Result.success;
            case FileRequestKind.stat:
                return native.get_file_attributes(path, *request.attributes());
            case FileRequestKind.rename:
            case FileRequestKind.replace:
                return native.rename_file(path, destination);
            case FileRequestKind.remove:
                return native.delete_file(path);
            case FileRequestKind.create_directory:
                return native.create_directory(path);
            case FileRequestKind.remove_directory:
                return native.remove_directory(path);
            case FileRequestKind.sync_directory:
                return native.sync_directory(path);
            case FileRequestKind.open_directory_for_create:
                return native.open_for_create(request.directory()._native, path);
            case FileRequestKind.open_directory:
                return native.open(request.directory()._native, path);
            case FileRequestKind.read_directory:
                return native.read(request.directory()._native, *request.entry(), end_of_directory);
            case FileRequestKind.close_directory:
                native.close(request.directory()._native);
                return Result.success;
        }
    }
}

static if (FileQueueSupported)
unittest
{
    import urt.async : PromiseState, async, async_update, free_promise, yield;
    import urt.fibre : AwakenEvent, YieldResult;
    import urt.driver.fs.native : file_exists, get_temp_filename;
    import urt.mem.temp : tconcat;
    import urt.system : sleep;
    import urt.time : Timer, msecs, seconds;
    import urt.util : InPlace;

    static struct Notify
    {
        Semaphore done;
        Semaphore entered;
        Semaphore gate;
        ThreadId owner;
        FileOperationState state;
        Result result;
        size_t bytes;
        bool block;

        static bool callback(ref FileOperation operation, FileCallbackContext context) nothrow @nogc
        {
            auto notify = cast(Notify*)operation.user_data;
            assert(context == FileCallbackContext.thread);
            assert(current_thread_id() != notify.owner);
            assert(operation.is_done());
            if (notify.block)
            {
                notify.entered.signal();
                assert(notify.gate.wait(10.seconds));
            }
            notify.state = operation.state();
            notify.result = operation.result();
            notify.bytes = operation.bytes_transferred();
            notify.done.signal();
            return false;
        }
    }

    static class CompletionEvent : AwakenEvent
    {
    nothrow @nogc:
        Semaphore* done;

        this(Semaphore* done)
        {
            this.done = done;
        }

        override bool ready()
            => done.try_wait();
    }

    static size_t await_write(FileOperation* operation, Semaphore* done) nothrow @nogc
    {
        auto event = InPlace!CompletionEvent(done);
        if (!event.ready())
            assert(yield(event) == YieldResult.resumed);
        assert(operation.is_done() && operation.result().succeeded());
        return operation.bytes_transferred();
    }

    FileQueue queue;
    assert(queue.start());
    scope(exit) queue.stop();

    ThreadId completion_thread;
    scope FileBackendCall work = () { completion_thread = current_thread_id(); };
    assert(wait_for_native_callback(queue.backend(), &work) == FileAdmission.accepted);
    assert(completion_thread != current_thread_id());

    Notify notify;
    notify.owner = current_thread_id();
    assert(notify.done.init());
    assert(notify.entered.init());
    assert(notify.gate.init());
    scope(exit)
    {
        queue.stop();
        notify.gate.destroy();
        notify.entered.destroy();
        notify.done.destroy();
    }

    FileOperation operation;
    operation.callback = &Notify.callback;
    operation.user_data = &notify;

    void complete(FileRequest request, size_t bytes = 0) nothrow @nogc
    {
        assert(queue.submit(operation, request) == FileAdmission.accepted);
        assert(notify.done.wait(10.seconds));
        assert(notify.state == FileOperationState.complete && notify.result.succeeded());
        assert(notify.bytes == bytes);
        assert(operation.bytes_transferred() == bytes);
        operation.reset();
    }

    char[512] path_buffer;
    char[] temp = path_buffer[];
    assert(get_temp_filename(temp, "", "urt_async"));
    FileBackendRegistry!1 backends;
    assert(backends.register("native", queue.backend()));
    FileMountTable!1 mounts;
    assert(mounts.mount("", backends.find("native")));
    assert(mounts.mount("host", backends.find("native")));

    FileAttributes mounted_attributes;
    assert(mounts.submit(operation, FileRequest.stat("host", mounted_attributes)) == FileAdmission.accepted);
    assert(notify.done.wait(10.seconds));
    assert(operation.result().succeeded());
    assert((mounted_attributes.attributes & FileAttributeFlag.Directory) != 0);
    operation.reset();

    auto folder = tconcat(temp, ".d");
    auto stage = tconcat(folder, "/stage");
    auto active = tconcat(folder, "/active");

    FileHandle staged_file;
    complete(FileRequest.create_directory(folder));
    complete(FileRequest.open(staged_file, stage, FileOpenMode.ReadWriteTruncate));
    notify.block = true;
    assert(queue.submit(operation, FileRequest.write_at(staged_file, "new ", 0)) == FileAdmission.accepted);
    assert(notify.entered.wait(10.seconds));
    auto first_write = async(&await_write, &operation, &notify.done);
    async_update();
    assert(first_write.state() == PromiseState.pending);
    notify.gate.signal();

    auto timeout = Timer(10.seconds);
    while (first_write.state() == PromiseState.pending)
    {
        assert(!timeout.expired());
        sleep(1.msecs);
        async_update();
    }
    assert(first_write.result() == 4);
    free_promise(first_write);
    operation.reset();
    notify.block = false;

    assert(queue.submit(operation, FileRequest.write_at(staged_file, "image", 4)) == FileAdmission.accepted);
    assert(notify.done.wait(10.seconds));
    notify.done.signal();
    auto second_write = async(&await_write, &operation, &notify.done);
    assert(second_write.state() == PromiseState.ready && second_write.result() == 5);
    free_promise(second_write);
    operation.reset();
    complete(FileRequest.sync(staged_file));
    complete(FileRequest.close(staged_file));

    static if (FileRenameReplaces)
    {
        FileHandle old_file;
        complete(FileRequest.open(old_file, active, FileOpenMode.WriteTruncate));
        complete(FileRequest.write_at(old_file, "old", 0), 3);
        complete(FileRequest.close(old_file));
        complete(FileRequest.replace(stage, active));
        complete(FileRequest.sync_directory(folder));
    }
    else
    {
        assert(queue.submit(operation, FileRequest.replace(stage, active)) == FileAdmission.unsupported);
        assert(operation.state() == FileOperationState.idle);
        complete(FileRequest.rename(stage, active));
    }

    FileAttributes attributes;
    complete(FileRequest.stat(active, attributes));
    assert(attributes.size == 9);
    FileHandle active_file;
    complete(FileRequest.open(active_file, active, FileOpenMode.ReadExisting));
    ulong opened_size;
    complete(FileRequest.get_size(active_file, opened_size));
    assert(opened_size == 9);
    ubyte[16] contents;
    complete(FileRequest.read_at(active_file, contents[], 0), 9);
    assert(contents[0 .. 9] == cast(const(ubyte)[])"new image");
    complete(FileRequest.read_at(active_file, contents[], 9));
    complete(FileRequest.close(active_file));

    DirectoryHandle directory;
    DirEntry entry;
    complete(FileRequest.open_directory(directory, folder));
    bool found;
    do
    {
        assert(queue.submit(operation, FileRequest.read_directory(directory, entry)) == FileAdmission.accepted);
        assert(notify.done.wait(10.seconds));
        assert(operation.result().succeeded());
        if (operation.end_of_directory())
            break;
        found |= entry.name == "active";
        operation.reset();
    } while (true);
    assert(found);
    operation.reset();
    complete(FileRequest.close_directory(directory));

    // Stop the worker at the callback so queue occupancy and cancellation are
    // deterministic regardless of filesystem latency.
    notify.block = true;
    assert(queue.submit(operation, FileRequest.stat(active, attributes)) == FileAdmission.accepted);
    assert(notify.entered.wait(10.seconds));
    assert(!operation.cancel());

    Notify pending_notify;
    pending_notify.owner = current_thread_id();
    assert(pending_notify.done.init());
    scope(exit) pending_notify.done.destroy();
    FileOperation[FileQueue.capacity + 1] pending;
    foreach (i, ref request; pending)
    {
        request.callback = &Notify.callback;
        request.user_data = &pending_notify;
        auto admission = queue.submit(request, FileRequest.remove(active));
        assert(admission == (i == FileQueue.capacity ? FileAdmission.busy : FileAdmission.accepted));
        if (admission == FileAdmission.accepted)
            assert(request.cancel());
        else
            assert(request.state() == FileOperationState.idle);
    }
    assert(!pending[0].cancel());
    bool reserved_ran;
    scope FileBackendCall reserved_work = () { reserved_ran = true; };
    auto reserved = &pending[$ - 1];
    assert(queue.submit(*reserved, FileRequest.backend_call(&reserved_work)) == FileAdmission.accepted);
    notify.gate.signal();
    assert(notify.done.wait(10.seconds));
    queue.stop();

    foreach (ref request; pending[0 .. FileQueue.capacity])
    {
        assert(pending_notify.done.try_wait());
        assert(request.state() == FileOperationState.cancelled);
        assert(request.result() == InternalResult.aborted);
        assert(request.bytes_transferred() == 0);
    }
    assert(pending_notify.done.try_wait());
    assert(reserved_ran && reserved.state() == FileOperationState.complete);
    assert(!pending_notify.done.try_wait());
    assert(file_exists(active));

    assert(queue.start());
    operation.reset();
    notify.block = false;
    complete(FileRequest.remove(active));
    complete(FileRequest.remove_directory(folder));
    complete(FileRequest.remove(temp));
    assert(queue.submit(operation, FileRequest.rename(stage, active)) == FileAdmission.accepted);
    assert(notify.done.wait(10.seconds));
    assert(operation.result().failed());
    assert(file_result(operation.result()) == FileResult.NotFound);
    operation.reset();

    char[2050] long_path;
    long_path[] = 'a';
    assert(queue.submit(operation, FileRequest.stat(long_path[], attributes)) == FileAdmission.accepted);
    assert(notify.done.wait(10.seconds));
    assert(operation.result() == InternalResult.out_of_range);
    operation.reset();

    version (Windows)
    {
        char[710] mounted_long;
        mounted_long[] = 'a';
        mounted_long[0 .. "host/".length] = "host/";
        assert(mounts.submit(operation, FileRequest.open_directory(directory, mounted_long[])) == FileAdmission.accepted);
        assert(notify.done.wait(10.seconds));
        assert(operation.result() == InternalResult.out_of_range);
    }
}
