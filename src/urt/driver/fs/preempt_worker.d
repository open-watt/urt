module urt.driver.fs.preempt_worker;

version (FreeRTOS):

import urt.async : PreemptibleWorker;
import urt.atomic : MemoryOrder, atomicLoad, atomicStore, cas;
import urt.driver.fs.embedded_storage : EmbeddedStorage;
import urt.file;
import urt.mem : alloc, free;
import urt.result : InternalResult, Result;
import urt.sync.semaphore : Semaphore;
import urt.sync.spsc : SPSCRing;
import urt.thread : ThreadId, current_thread_id;

nothrow @nogc:

package(urt) bool register_embedded_filesystem(Backend)(const(char)[] name)
    => file_backends.register(name, FileBackend(null, &backend_ops!Backend));

package(urt) bool embedded_file_worker_running()
    => atomicLoad!(MemoryOrder.acquire)(_worker.running);

package(urt) bool on_embedded_file_worker()
    => atomicLoad!(MemoryOrder.acquire)(_worker.executor) == current_thread_id();

package(urt) FileAdmission submit_storage_call(ref FileOperation operation, FileBackendCall* call)
    => _worker.submit(operation, FileRequest.backend_call(call), &execute_call);

private:

alias Execute = Result function(ref FileRequest, out size_t, out bool) nothrow @nogc;

struct Job
{
    size_t operation_address;
    Execute execute;
}

// Mounts share one task and one queue. Producers serialize admission without
// waiting, while the worker is the sole consumer and touches all flash state.
struct Worker
{
nothrow @nogc:

    PreemptibleWorker task;
    Semaphore queued, stopped;
    SPSCRing!(Job, 8) jobs;
    ThreadId owner;
    shared ThreadId executor;
    shared bool running;
    shared bool stopping;
    shared bool producer;

    bool start()
    {
        if (atomicLoad(running))
            return true;
        if (!queued.init())
            return false;
        if (!stopped.init())
        {
            queued.destroy();
            return false;
        }
        jobs.init();
        atomicStore!(MemoryOrder.relaxed)(stopping, false);
        if (!task.init(8192) || !task.submit(&run, &this, &finished))
        {
            task.deinit();
            stopped.destroy();
            queued.destroy();
            return false;
        }
        owner = current_thread_id();
        atomicStore!(MemoryOrder.release)(running, true);
        return true;
    }

    void stop()
    {
        if (!atomicLoad(running))
            return;
        assert(owner == current_thread_id());
        while (!cas(&producer, false, true))
            vTaskDelay(1);
        atomicStore!(MemoryOrder.release)(stopping, true);
        queued.signal();
        atomicStore!(MemoryOrder.release)(producer, false);
        stopped.wait();
        while (!task.deinit())
            vTaskDelay(1);
        stopped.destroy();
        queued.destroy();
        atomicStore!(MemoryOrder.release)(running, false);
    }

    FileAdmission submit(ref FileOperation operation, FileRequest request, Execute execute)
    {
        if (request.kind() == FileRequestKind.invalid)
            return FileAdmission.invalid;
        if (!cas(&producer, false, true))
            return FileAdmission.busy;
        scope(exit) atomicStore!(MemoryOrder.release)(producer, false);
        if (!atomicLoad!(MemoryOrder.acquire)(running) || atomicLoad!(MemoryOrder.acquire)(stopping))
            return FileAdmission.unsupported;
        if (!jobs.free_space())
            return FileAdmission.busy;
        if (!operation.accept(request))
            return FileAdmission.invalid;

        *jobs.reserve() = Job(cast(size_t)&operation, execute);
        jobs.commit();
        queued.signal();
        return FileAdmission.accepted;
    }

    static void run(void* context)
    {
        auto worker = cast(Worker*)context;
        atomicStore!(MemoryOrder.release)(worker.executor, current_thread_id());
        for (;;)
        {
            worker.queued.wait();
            auto slot = worker.jobs.peek();
            if (slot is null)
            {
                if (atomicLoad!(MemoryOrder.acquire)(worker.stopping))
                    break;
                continue;
            }
            auto job = *slot;
            worker.jobs.pop(1);
            auto operation = cast(FileOperation*)job.operation_address;
            bool wake;
            if (operation.begin_execution(FileCallbackContext.thread, wake))
            {
                auto request = operation.request();
                size_t bytes;
                bool end;
                auto result = job.execute(request, bytes, end);
                operation.complete(result, FileCallbackContext.thread, bytes, end);
            }
        }
        atomicStore!(MemoryOrder.release)(worker.executor, cast(ThreadId)0);
    }

    static void finished(ref PreemptibleWorker, void* context)
    {
        (cast(Worker*)context).stopped.signal();
    }
}

__gshared Worker _worker;

extern(C) void vTaskDelay(uint ticks);

bool start_backend(void*)
    => _worker.start();

void stop_backend(void*)
{
    _worker.stop();
}

enum bool atomic_replace(Backend) = !Backend.flat && Backend.supports_rename;

immutable FileBackendOps backend_ops(Backend) =
    FileBackendOps(&submit_backend!Backend, &start_backend, &stop_backend, atomic_replace!Backend);

FileAdmission submit_backend(Backend)(void*, ref FileOperation operation, FileRequest request)
{
    if ((request.kind() == FileRequestKind.replace && !atomic_replace!Backend) ||
        (request.kind() == FileRequestKind.rename && !Backend.supports_rename))
        return FileAdmission.unsupported;
    static if (!__traits(hasMember, Backend, "format"))
        if (request.kind() == FileRequestKind.format)
            return FileAdmission.unsupported;
    return _worker.submit(operation, request, &execute!Backend);
}

Result execute_call(ref FileRequest request, out size_t, out bool)
{
    (*request.callback_work())();
    return Result.success;
}

Result execute(Backend)(ref FileRequest request, out size_t bytes, out bool end)
{
    alias Storage = EmbeddedStorage!Backend;

    final switch (request.kind())
    {
        case FileRequestKind.invalid:
        case FileRequestKind.backend_call:
            return InternalResult.invalid_parameter;
        case FileRequestKind.format:
            static if (__traits(hasMember, Backend, "format"))
                return Backend.format();
            else
                return InternalResult.unsupported;
        case FileRequestKind.open:
            return open_handle!(Storage.File, Storage.open)(request.file().user_data,
                request.path(), request.mode(), request.flags());
        case FileRequestKind.read_at:
            return Storage.read_at(*cast(Storage.File*)request.file().user_data,
                request.read_buffer(), request.offset(), bytes);
        case FileRequestKind.write_at:
            return Storage.write_at(*cast(Storage.File*)request.file().user_data,
                request.write_buffer(), request.offset(), bytes);
        case FileRequestKind.get_size:
            return Storage.get_size(*cast(Storage.File*)request.file().user_data, *request.size_output());
        case FileRequestKind.sync:
            return Storage.flush(*cast(Storage.File*)request.file().user_data);
        case FileRequestKind.close:
            return close_handle!(Storage.File, Storage.close)(request.file().user_data);
        case FileRequestKind.stat:
            return Storage.get_file_attributes(request.path(), *request.attributes());
        case FileRequestKind.rename:
        case FileRequestKind.replace:
            return Storage.rename_file(request.path(), request.destination());
        case FileRequestKind.remove:
            return Storage.delete_file(request.path());
        case FileRequestKind.create_directory:
            return Storage.create_directory(request.path());
        case FileRequestKind.remove_directory:
            return Storage.remove_directory(request.path());
        case FileRequestKind.sync_directory:
            return Storage.sync_directory(request.path());
        case FileRequestKind.open_directory:
            return open_handle!(Storage.Directory, Storage.open)(request.directory().user_data, request.path());
        case FileRequestKind.read_directory:
            return Storage.read(*cast(Storage.Directory*)request.directory().user_data, *request.entry(), end);
        case FileRequestKind.close_directory:
            return close_handle!(Storage.Directory, Storage.close)(request.directory().user_data);
    }
}

Result open_handle(Handle, alias open, Args...)(ref void* slot, Args args)
{
    if (slot)
        return InternalResult.invalid_parameter;
    auto handle = alloc!Handle();
    if (!handle)
        return InternalResult.failed;
    auto result = open(*handle, args);
    if (result.succeeded())
        slot = handle;
    else
        free(handle);
    return result;
}

Result close_handle(Handle, alias close)(ref void* slot)
{
    auto handle = cast(Handle*)slot;
    if (!handle)
        return InternalResult.invalid_parameter;
    close(*handle);
    free(handle);
    slot = null;
    return Result.success;
}
