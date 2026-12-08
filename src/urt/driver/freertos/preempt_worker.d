module urt.driver.freertos.preempt_worker;

version (FreeRTOS):

import urt.atomic : MemoryOrder, atomicLoad, atomicStore;
import urt.fibre : FibreEntryFunc;
import urt.internal.sys.freertos;

nothrow @nogc:

struct PreemptibleWorker
{
nothrow @nogc:
    @disable this(ref PreemptibleWorker);
    @disable this(PreemptibleWorker);

    alias Completion = void function(ref PreemptibleWorker, void*) nothrow @nogc;

    // The stack budget is in bytes on every platform.
    bool init(size_t stack_size)
    {
        if (_task || stack_size == 0 || stack_size > uint.max)
            return false;
        auto owner = xTaskGetCurrentTaskHandle();
        auto priority = uxTaskPriorityGet(owner);
        if (priority == 0)
            return false;

        version (Espressif)
            immutable bytes_per_stack_unit = 1;
        else
            immutable bytes_per_stack_unit = size_t.sizeof;
        immutable stack_units = (stack_size - 1) / bytes_per_stack_unit + 1;
        TaskHandle_t task;
        if (xTaskCreate(&run, "urt-worker", cast(uint)stack_units, &this, priority - 1, &task) != pdPASS)
            return false;
        _owner = owner;
        _task = task;
        return true;
    }

    // The owner is the sole submitter. A request owns its context through completion.
    bool submit(FibreEntryFunc handler, void* user_data, Completion on_completion)
    {
        if (!handler || !_task || xTaskGetCurrentTaskHandle() != _owner || pending())
            return false;
        _handler = handler;
        _user_data = user_data;
        _on_completion = on_completion;
        atomicStore!(MemoryOrder.release)(_queued, true);
        xTaskNotifyGive(_task);
        return true;
    }

    bool pending() const
        => atomicLoad!(MemoryOrder.acquire)(_queued);

    // Completion may wake the owner before the callback returns.
    bool deinit()
    {
        if (!_task)
            return true;
        if (xTaskGetCurrentTaskHandle() != _owner || pending() ||
            atomicLoad!(MemoryOrder.acquire)(_notifying))
            return false;
        vTaskDelete(_task);
        _task = null;
        _owner = null;
        return true;
    }

    ~this()
    {
        if (!deinit())
            assert(0, "Preemptible worker still owns a running call");
    }

private:
    TaskHandle_t _owner;
    TaskHandle_t _task;
    FibreEntryFunc _handler;
    void* _user_data;
    Completion _on_completion;
    shared bool _queued;
    shared bool _notifying;

    extern(C) static void run(void* context)
    {
        auto self = cast(PreemptibleWorker*)context;
        for (;;)
        {
            if (!ulTaskNotifyTake(pdTRUE, portMAX_DELAY))
                continue;
            if (!self.pending())
                continue;

            auto data = self._user_data;
            auto completion = self._on_completion;
            self._handler(data);
            atomicStore!(MemoryOrder.relaxed)(self._notifying, completion !is null);
            atomicStore!(MemoryOrder.release)(self._queued, false);
            if (completion)
            {
                completion(*self, data);
                atomicStore!(MemoryOrder.release)(self._notifying, false);
            }
        }
    }
}
