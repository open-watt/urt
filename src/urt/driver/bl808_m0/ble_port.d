module urt.driver.bl808_m0.ble_port;

version (BL808_M0):

import core.volatile : volatileLoad, volatileStore;

import urt.driver.bl808_m0.ble : controller_received;
import urt.driver.bl808_m0.wifi : library_wake;
import urt.driver.bl_common.identity : chip_mac_address;
import urt.driver.hci_host : HciPacket;
import urt.driver.irq : irq_critical, irq_handler_set, irq_line_enable, irq_line_disable;
import urt.driver.vendor_tasks;

nothrow @nogc:

extern(C)
{
    void btblecontroller_dm_irq_init(Handler h) { install(0, h); }
    void btblecontroller_bt_irq_init(Handler h) { install(1, h); }
    void btblecontroller_ble_irq_init(Handler h) { install(2, h); }
    void btblecontroller_dm_irq_enable(ubyte on) { enable(0, on); }
    void btblecontroller_bt_irq_enable(ubyte on) { enable(1, on); }
    void btblecontroller_ble_irq_enable(ubyte on) { enable(2, on); }
    int btblecontroller_xPortIsInsideInterrupt()
        => interrupt_depth != 0;

    // FreeRTOS success values, and capacity before item size.
    int btblecontroller_task_new(TaskEntry entry, const(char)* name, int words, void* arg, int priority, Task** handle)
    {
        auto task = task_create(entry, name, size_t(words) * uint.sizeof, arg, priority);
        if (handle)
            *handle = task;
        return task !is null;
    }
    void btblecontroller_task_delete(Task* task) { task_stop(task); }
    void btblecontroller_TaskDelay(uint ms) { task_sleep(cast(int)ms); }
    Queue* btblecontroller_queue_new(uint count, uint width)
        => queue_create(width, count);
    void btblecontroller_queue_free(Queue* queue) { queue_delete(queue); }
    int btblecontroller_queue_send(Queue* queue, void* message, int timeout)
    {
        if (!queue_write(queue, message, in_task() ? timeout : 0, false))
            return 0;
        library_wake();
        return 1;
    }
    int btblecontroller_queue_send_fromisr(Queue* queue, void* message)
        => queue_write(queue, message, 0, true);
    int btblecontroller_queue_recv(Queue* queue, void* message, int timeout)
        => queue_read(queue, message, timeout, false);

    // Only the library's fatal reset uses its UART.
    void bflb_uart_feature_control(void*, int, size_t) {}
    bool bflb_uart_txempty(void*)
        => true;

    int btblecontroller_efuse_read_mac(ubyte* mac)
        => chip_mac_address(*cast(ubyte[6]*)mac) ? 0 : -1;
    void btblecontroller_rf_restore() {}
    // The transmit power then stays at the library's default.
    int rfparam_load(void*)
        => -1;

    // The controller's P-256, which the host never uses. vendor.mk has the linker send the library's calls to these,
    // which drops the originals.
    void __wrap_ecc_init() {}
    void __wrap_ecc_generate_key256() {}
    void __wrap_ecc_gen_new_public_key() {}
    void __wrap_ecc_gen_new_secret_key() {}
    void __wrap_llm_cmd_stat_send(ushort opcode, ubyte status)
    {
        enum ubyte unknown_command = 1;
        __real_llm_cmd_stat_send(opcode, is_p256(opcode) ? unknown_command : status);
    }
}

/// The radio must be ready. The controller owns long-lived tasks, so it starts once and stays up.
package bool start_controller()
{
    if (started)
        return true;
    auto clocks = cast(uint*)0x20000588;
    volatileStore(clocks, volatileLoad(clocks) | 1 << 8 | 1 << 10);
    btble_controller_init(12);
    tune_modem();
    service_tasks();
    started = bt_onchiphci_interface_init(&receive) == 0;
    return started;
}

/// Whether the controller's queue has room.
package bool controller_ready()
{
    auto guard = irq_critical();
    return controller_queue_ready();
}

/// Sends one complete HCI packet, starting with its type. Returns false if it does not fit yet.
package bool controller_send(const(ubyte)[] packet)
{
    Packet p;
    ushort destination;
    if (packet[0] == HciPacket.command)
    {
        const opcode = cast(ushort)(packet[1] | packet[2] << 8);
        p.command = Command(opcode, packet.ptr + 4, packet[3]);
        if (opcode == update_connection || opcode == refuse_key)
            destination = packet[4];
    }
    else
    {
        const header = packet[1] | packet[2] << 8;
        destination = header & 0xfff;
        p.acl = Acl(destination, cast(ubyte)(header >> 12), cast(ushort)(packet.length - 5), packet.ptr + 5);
    }
    // The controller allocates the message first and does not reclaim it when a later step fails,
    // so make sure of its data buffer and queue slot.
    auto guard = irq_critical();
    if (packet[0] == HciPacket.acl)
    {
        const buffer = ble_util_buf_acl_tx_alloc();
        if (!buffer)
            return false;
        ble_util_buf_acl_tx_free(buffer);
    }
    return controller_queue_ready() &&
        bt_onchiphci_send(packet[0] == HciPacket.command ? Kind.command : Kind.acl, destination, &p) >= 0;
}


private:

// The library is the BL616's. Its radio set-up differs from the BL808's only in these, which are the BL808's own.
void tune_modem()
{
    volatileStore(cast(uint*)0x20002c84, 0x1208102b);
    auto gain = cast(uint*)0x2000288c;
    volatileStore(gain, (volatileLoad(gain) & 0xff803fff) | 0x14000);
    volatileStore(cast(uint*)0x20002808, 0x0842001a);
}

enum ushort supported_commands = 0x1002, update_connection = 0x2013, refuse_key = 0x201b;

// Makes a key pair, or a shared key in either of two ways.
bool is_p256(ushort opcode)
    => opcode == 0x2025 || opcode == 0x2026 || opcode == 0x205e;

// Layouts from the pinned hci_onchip.h (RV32 ABI).
enum Kind : ubyte
{
    command,
    acl,
    command_complete,
    command_status,
    le_event,
    event,
}
struct Command
{
    ushort opcode;
    const(ubyte)* parameters;
    ubyte length;
}
struct Acl
{
    ushort handle;
    ubyte flags;
    ushort length;
    const(ubyte)* data;
}
union Packet
{
    Command command;
    Acl acl;
}

alias Handler = extern(C) void function(int, void*) nothrow @nogc;
__gshared Handler[3] handlers;
__gshared uint interrupt_depth;
immutable uint[3] lines = [61, 62, 72];
__gshared bool started;

extern(C) extern __gshared Queue* xRwmainQueue;

// Interrupts are masked through the post, so an ISR cannot take the last slot in between.
bool controller_queue_ready()
    => xRwmainQueue && xRwmainQueue.ring.available() >= xRwmainQueue.width;

void dispatch(uint line)
{
    ++interrupt_depth;
    foreach (index, irq; lines)
        if (irq == line)
            handlers[index](cast(int)line, null);
    --interrupt_depth;
    library_wake();
}

void install(size_t index, Handler handler)
{
    handlers[index] = handler;
    irq_handler_set(lines[index], &dispatch);
    irq_line_enable(lines[index]);
}

void enable(size_t index, ubyte on)
{
    if (on)
        irq_line_enable(lines[index]);
    else
        irq_line_disable(lines[index]);
}

extern(C):

alias Receive = void function(Kind, ushort, ubyte*, ubyte) nothrow @nogc;
void btble_controller_init(ubyte priority);
ubyte bt_onchiphci_interface_init(Receive callback);
byte bt_onchiphci_send(Kind kind, ushort destination, const(Packet)* packet);
ushort bt_onchiphci_hanlde_rx_acl(void* message, ubyte* buffer);
ushort ble_util_buf_acl_tx_alloc();
void ble_util_buf_acl_tx_free(ushort buffer);
void __real_llm_cmd_stat_send(ushort opcode, ubyte status);

// Runs in the controller's task and may not block. Events come without their headers.
void receive(Kind kind, ushort id, ubyte* data, ubyte length)
{
    ubyte[6 + 255] p = void;
    size_t header = 3;
    p[0] = HciPacket.event;
    p[2] = length;
    switch (kind)
    {
        case Kind.command_complete:
            header = 6;
            p[1] = 0x0e;
            p[2] = cast(ubyte)(length + 3);
            p[3] = 1;
            p[4] = cast(ubyte)id;
            p[5] = cast(ubyte)(id >> 8);
            if (id == supported_commands && length > 42)
            {
                // The P-256 commands. The status comes before the list.
                data[1 + 34] &= ~0x06;
                data[1 + 41] &= ~0x04;
            }
            break;
        case Kind.command_status:
            header = 7;
            p[1] = 0x0f;
            p[2] = 4;
            p[3] = data[0];
            p[4] = 1;
            p[5] = cast(ubyte)id;
            p[6] = cast(ubyte)(id >> 8);
            length = 0;
            break;
        case Kind.le_event:
            p[1] = 0x3e;
            break;
        case Kind.event:
            p[1] = cast(ubyte)id;
            break;
        case Kind.acl:
            // The library copies a 4-byte header and a payload whose length comes from an 8-bit field.
            static assert(p.length >= 1 + 4 + 255);
            p[0] = HciPacket.acl;
            controller_received(p[0 .. 1 + bt_onchiphci_hanlde_rx_acl(data, p.ptr + 1)], false);
            return;
        default:
            return;
    }
    p[header .. header + length] = data[0 .. length];
    controller_received(p[0 .. header + length], kind == Kind.le_event && length && data[0] == 2);
}
