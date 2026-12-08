module urt.driver.fs.preempt_worker;

version (FreeRTOS) version = FileWorkerExecutor;
else version (Beken) version = FileWorkerExecutor;

version (FileWorkerExecutor):

import urt.async : PreemptibleWorker;
import urt.atomic : MemoryOrder, atomicLoad, atomicStore, cas;
import urt.driver.fs.embedded_storage : EmbeddedStorage;
import urt.file;
import urt.mem : alloc, free;
import urt.fibre : Fibre, get_fibre, is_in_fibre;
import urt.result : InternalResult, Result;
import urt.sync.spsc : SPSCRing;
version (FreeRTOS)
{
    import urt.sync.semaphore : Semaphore;
    import urt.time : msecs;
    import urt.thread : ThreadId, current_thread_id;
}
version (Beken)
    import urt.driver.bk7231.preempt_worker : preemptible_worker_port;

nothrow @nogc:

package(urt) bool register_embedded_filesystem(Backend)(const(char)[] name)
    => file_backends.register(name, FileBackend(null, &backend_ops!Backend));

package(urt) FileAdmission wait_for_mounted_file(ref FileOperation operation, FileRequest request)
{
    operation.blocking = true;
    return wait_for_completion(operation, request);
}

version (BareMetal)
{
    // A wake requests service from the owner on the main stack.
    void embedded_file_worker_wake(void function() nothrow @nogc wake)
    {
        _worker.wake = wake;
    }

    bool service_embedded_file_worker()
        => _worker.service();
}

private:

bool on_embedded_file_worker()
{
    version (FreeRTOS)
        return atomicLoad!(MemoryOrder.acquire)(_worker.executor) == current_thread_id();
    else
        return is_in_fibre() && _worker.executor is &get_fibre();
}

version (FreeRTOS)
{
    struct StorageCompletion
    {
        Semaphore done;
        shared bool returned;
    }

    FileAdmission wait_for_completion(ref FileOperation operation, FileRequest request)
    {
        StorageCompletion completion;
        if (!completion.done.init())
            return FileAdmission.unsupported;
        scope(exit) completion.done.destroy();

        operation.user_data = &completion;
        operation.callback = &notify_embedded_waiter;
        FileAdmission admission;
        while ((admission = file_mounts.submit(operation, request)) == FileAdmission.busy && !on_embedded_file_worker())
            vTaskDelay(1);
        if (admission == FileAdmission.accepted)
        {
            // A backend can also complete in an ISR, where the task semaphore cannot be given.
            while (!atomicLoad!(MemoryOrder.acquire)(completion.returned))
                completion.done.wait(msecs(1));
        }
        return admission;
    }

    bool notify_embedded_waiter(ref FileOperation operation, FileCallbackContext context)
    {
        auto completion = cast(StorageCompletion*)operation.user_data;
        if (context == FileCallbackContext.thread)
            completion.done.signal();
        atomicStore!(MemoryOrder.release)(completion.returned, true);
        return false;
    }
}
else
{
    import urt.fibre : AwakenEvent, yield;
    import urt.util : InPlace;

    class StorageReady : AwakenEvent
    {
    nothrow @nogc:

        FileOperation* operation;

        this(FileOperation* operation)
        {
            this.operation = operation;
        }

        override bool ready()
            => operation ? operation.is_done() : _worker.jobs.free_space() != 0;
    }

    FileAdmission wait_for_completion(ref FileOperation operation, FileRequest request)
    {
        operation.callback = &notify_embedded_waiter;

        FileAdmission admission;
        while ((admission = file_mounts.submit(operation, request)) == FileAdmission.busy && !on_embedded_file_worker())
            wait_for_storage_progress(null);
        if (admission != FileAdmission.accepted)
            return admission;
        wait_for_storage_progress(&operation);
        return FileAdmission.accepted;
    }

    void wait_for_storage_progress(FileOperation* operation)
    {
        auto ready = InPlace!StorageReady(operation);
        while (!ready.ready())
        {
            if (is_in_fibre())
                yield(ready);
            else
                service_embedded_file_worker();
        }
    }

    bool notify_embedded_waiter(ref FileOperation, FileCallbackContext)
        => false;
}

alias Execute = Result function(ref FileRequest, out size_t, out bool) nothrow @nogc;

struct Job
{
    size_t operation_address;
    Execute execute;
}

// Mounts share the queue and one executor, including the compatibility requests.
struct Worker
{
nothrow @nogc:

    PreemptibleWorker task;
    SPSCRing!(Job, 8) jobs;
    version (FreeRTOS)
    {
        Semaphore queued, stopped;
        ThreadId owner;
        shared ThreadId executor;
    }
    else
    {
        Fibre* executor;
        void function() nothrow @nogc wake;
    }

    shared bool running;
    shared bool stopping;
    shared bool producer;

    bool start()
    {
        if (atomicLoad(running))
            return true;
        jobs.init();
        atomicStore!(MemoryOrder.relaxed)(stopping, false);
        version (FreeRTOS)
        {
            if (!queued.init())
                return false;
            if (!stopped.init())
            {
                queued.destroy();
                return false;
            }
            if (!task.init(8192) || !task.submit(&run, &this, &finished))
            {
                task.deinit();
                stopped.destroy();
                queued.destroy();
                return false;
            }
            owner = current_thread_id();
        }
        else if (!task.init(preemptible_worker_port(), 8192))
            return false;
        atomicStore!(MemoryOrder.release)(running, true);
        return true;
    }

    void stop()
    {
        if (!atomicLoad(running))
            return;
        version (FreeRTOS)
        {
            assert(owner == current_thread_id());
            while (!cas(&producer, false, true))
                vTaskDelay(1);
        }
        else
            assert(!is_in_fibre());
        atomicStore!(MemoryOrder.release)(stopping, true);
        version (FreeRTOS)
        {
            queued.signal();
            atomicStore!(MemoryOrder.release)(producer, false);
            stopped.wait();
            while (!task.deinit())
                vTaskDelay(1);
            stopped.destroy();
            queued.destroy();
        }
        else
        {
            while (service())
            {}
            task.deinit();
        }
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
        version (FreeRTOS)
            queued.signal();
        else if (wake)
            wake();
        return FileAdmission.accepted;
    }

    version (BareMetal)
    {
        bool service()
        {
            assert(!is_in_fibre());
            if (task.pending())
                task.resume();
            else if (jobs.peek() && !task.submit(&run, &this, null))
                run_next(false);
            return task.pending() || jobs.peek() !is null;
        }
    }

    static void run(void* context)
    {
        auto worker = cast(Worker*)context;
        version (FreeRTOS)
        {
            atomicStore!(MemoryOrder.release)(worker.executor, current_thread_id());
            for (;;)
            {
                worker.queued.wait();
                if (!worker.run_next() && atomicLoad!(MemoryOrder.acquire)(worker.stopping))
                    break;
            }
            atomicStore!(MemoryOrder.release)(worker.executor, cast(ThreadId)0);
        }
        else
        {
            worker.executor = &get_fibre();
            worker.run_next();
            worker.executor = null;
        }
    }

    bool run_next(bool execute = true)
    {
        auto slot = jobs.peek();
        if (!slot)
            return false;
        auto job = *slot;
        jobs.pop(1);
        auto operation = cast(FileOperation*)job.operation_address;
        execute_operation(*operation, execute ? job.execute : null);
        return true;
    }

    version (FreeRTOS)
    {
        static void finished(ref PreemptibleWorker, void* context)
        {
            (cast(Worker*)context).stopped.signal();
        }
    }
}

__gshared Worker _worker;

version (FreeRTOS)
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
    // A callback on the sole executor must be able to finish a blocking request.
    if (operation.blocking && on_embedded_file_worker())
    {
        if (!operation.accept(request))
            return FileAdmission.invalid;
        execute_operation(operation, &execute!Backend);
        return FileAdmission.accepted;
    }
    return _worker.submit(operation, request, &execute!Backend);
}

void execute_operation(ref FileOperation operation, Execute execute)
{
    bool wake_requested;
    if (operation.begin_execution(FileCallbackContext.thread, wake_requested))
    {
        auto request = operation.request();
        size_t bytes;
        bool end;
        auto result = execute ? execute(request, bytes, end) : InternalResult.failed;
        operation.complete(result, FileCallbackContext.thread, bytes, end);
    }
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
        case FileRequestKind.volume_info:
            static if (__traits(hasMember, Backend, "info"))
            {
                auto info = request.volume();
                info.name = Backend.name;
                if (!Backend.info(info.total, info.used))
                {
                    info.backend_error = Backend.last_error();
                    return InternalResult.failed;
                }
                static if (__traits(hasMember, Backend, "open_handles"))
                    info.open_handles = Backend.open_handles();
                return Result.success;
            }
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
        case FileRequestKind.read:
            return Storage.read(*cast(Storage.File*)request.file().user_data, request.read_buffer(), bytes);
        case FileRequestKind.write:
            return Storage.write(*cast(Storage.File*)request.file().user_data, request.write_buffer(), bytes);
        case FileRequestKind.set_size:
            return Storage.set_size(*cast(Storage.File*)request.file().user_data, request.offset());
        case FileRequestKind.get_pos:
            return Storage.get_pos(*cast(Storage.File*)request.file().user_data, *request.size_output());
        case FileRequestKind.set_pos:
            return Storage.set_pos(*cast(Storage.File*)request.file().user_data, request.offset());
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
            return Storage.delete_file(request.path());
        case FileRequestKind.sync_directory:
            // Embedded backend namespace mutations commit their own metadata.
            return Result.success;
        case FileRequestKind.open_directory:
        case FileRequestKind.open_directory_for_create:
            return open_handle!(Storage.Directory, Storage.open)(request.directory().user_data,
                request.path(), request.kind() == FileRequestKind.open_directory_for_create);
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
