module urt.driver.bl618.ble_port;

version (BL618Ble):

import urt.driver.bl618.ble : controller_received;
import urt.driver.bl618.wifi_rtos : controller_queue_ready, service_radio_tasks;
import urt.driver.bl_common.identity : chip_mac_address;
import urt.driver.hci_host : HciPacket;
import urt.driver.irq : irq_critical, irq_handler_set, irq_line_enable, irq_line_disable;

nothrow @nogc:

extern(C)
{
    void btblecontroller_dm_irq_init(Handler h) { install(0, h); }
    void btblecontroller_bt_irq_init(Handler h) { install(1, h); }
    void btblecontroller_ble_irq_init(Handler h) { install(2, h); }
    void btblecontroller_dm_irq_enable(ubyte on) { enable(0, on); }
    void btblecontroller_bt_irq_enable(ubyte on) { enable(1, on); }
    void btblecontroller_ble_irq_enable(ubyte on) { enable(2, on); }
    int btblecontroller_xPortIsInsideInterrupt() => interrupt_depth != 0;
    int btblecontroller_efuse_read_mac(ubyte* mac)
        => chip_mac_address(*cast(ubyte[6]*)mac) ? 0 : -1;
}

/// The radio must be ready. The controller owns long-lived tasks, so it starts once and stays up.
package bool start_controller()
{
    import core.volatile : volatileStore;

    if (started)
        return true;
    btble_controller_init(12);
    service_radio_tasks();
    // BL616 shared RF path, as in Bouffalo MACSW's BL616 combo plan
    // (bouffalo_sdk c7892678). The older Wi-Fi firmware leaves the arbiter
    // unconfigured. Program both priorities before enabling arbitration.
    volatileStore(cast(uint*)0x24920028, 10U);
    volatileStore(cast(uint*)0x24920004, 0x5010001fU);
    auto pta = cast(uint*)0x24b00400;
    volatileStore(pta, 0x48U);
    volatileStore(pta + 1, 0x24f637U);
    volatileStore(pta, 0x49U);
    volatileStore(pta + 4, 1U);
    started = bt_onchiphci_interface_init(&receive) == 0;
    return started;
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

enum ushort update_connection = 0x2013, refuse_key = 0x201b;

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

void dispatch(uint line)
{
    ++interrupt_depth;
    foreach (index, irq; lines)
        if (irq == line)
            handlers[index](cast(int)line, null);
    --interrupt_depth;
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
