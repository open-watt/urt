module urt.driver.bl618.ble_port;

version (BL618Ble):

import urt.driver.irq : irq_handler_set, irq_line_enable, irq_line_disable;
import urt.driver.bl_common.identity : chip_mac_address;

nothrow @nogc:

private alias Handler = extern(C) void function(int, void*) nothrow @nogc;
private __gshared Handler[3] handlers;
private __gshared uint interrupt_depth;
private immutable uint[3] lines = [61, 62, 72];

private void dispatch(uint line)
{
    ++interrupt_depth;
    foreach (index, irq; lines)
        if (irq == line)
            handlers[index](cast(int)line, null);
    --interrupt_depth;
}

private void install(size_t index, Handler handler)
{
    handlers[index] = handler;
    irq_handler_set(lines[index], &dispatch);
    irq_line_enable(lines[index]);
}

private void enable(size_t index, ubyte on)
{
    if (on)
        irq_line_enable(lines[index]);
    else
        irq_line_disable(lines[index]);
}

extern(C):
void btblecontroller_dm_irq_init(Handler h) { install(0, h); }
void btblecontroller_bt_irq_init(Handler h) { install(1, h); }
void btblecontroller_ble_irq_init(Handler h) { install(2, h); }
void btblecontroller_dm_irq_enable(ubyte on) { enable(0, on); }
void btblecontroller_bt_irq_enable(ubyte on) { enable(1, on); }
void btblecontroller_ble_irq_enable(ubyte on) { enable(2, on); }
int btblecontroller_xPortIsInsideInterrupt() => interrupt_depth != 0;
int btblecontroller_efuse_read_mac(ubyte* mac)
    => chip_mac_address(*cast(ubyte[6]*)mac) ? 0 : -1;

private:
struct Command
{
    ushort opcode;
    const(ubyte)* parameters;
    ubyte length;
}
alias Receive = void function(ubyte, ushort, ubyte*, ubyte) nothrow @nogc;
void btble_controller_init(ubyte priority);
ubyte bt_onchiphci_interface_init(Receive callback);
byte bt_onchiphci_send(ubyte kind, ushort destination, Command* command);

import urt.driver.bl618.ble : receive_reports;
import urt.driver.bl618.wifi_rtos : service_radio_tasks;
import urt.time : getTime, msecs;
__gshared bool controller_started, hci_registered;
__gshared ushort completed;
__gshared ubyte status;

void receive(ubyte kind, ushort id, ubyte* data, ubyte length)
{
    if (kind == 2 && length)
    {
        status = data[0];
        completed = id;
    }
    if (kind == 4 && length >= 2 && data[0] == 2)
        receive_reports(data[1 .. length]);
}

package extern(D) bool command(ushort opcode, const(ubyte)[] data = null)
{
    Command packet = Command(opcode, data.ptr, cast(ubyte)data.length);
    completed = 0;
    {
        // The controller allocates the command before posting it and does
        // not reclaim that allocation on a failed post. Reserve space first.
        import urt.driver.irq : irq_critical;
        import urt.driver.bl618.wifi_rtos : controller_queue_ready;
        auto guard = irq_critical();
        if (!controller_queue_ready() || bt_onchiphci_send(0, 0, &packet) < 0)
            return false;
    }
    const deadline = getTime() + 1_000.msecs;
    while (completed != opcode && getTime() < deadline)
        service_radio_tasks();
    return completed == opcode && !status;
}

bool start_controller()
{
    import urt.driver.bl618.wifi_probe : start_radio, radio_ready;
    if (!start_radio())
        return false;
    const deadline = getTime() + 2_000.msecs;
    while (!radio_ready() && getTime() < deadline)
        service_radio_tasks();
    if (!radio_ready())
        return false;

    btble_controller_init(12);
    service_radio_tasks();
    // BL616 shared RF path, as in Bouffalo MACSW's BL616 combo plan
    // (bouffalo_sdk c7892678). The older Wi-Fi firmware leaves the arbiter
    // unconfigured. Program both priorities before enabling arbitration.
    import core.volatile : volatileStore;
    volatileStore(cast(uint*)0x24920028, 10U);
    volatileStore(cast(uint*)0x24920004, 0x5010001fU);
    auto pta = cast(uint*)0x24b00400;
    volatileStore(pta, 0x48U);
    volatileStore(pta + 1, 0x24f637U);
    volatileStore(pta, 0x49U);
    volatileStore(pta + 4, 1U);

    return true;
}

package extern(D) bool controller_open()
{
    // The controller owns long-lived tasks and a single HCI registration.
    // Each open establishes a fresh session, including after a failed stop.
    if (!controller_started)
        controller_started = start_controller();
    if (!controller_started)
        return false;
    if (!hci_registered)
        hci_registered = bt_onchiphci_interface_init(&receive) == 0;
    if (!hci_registered)
        return false;

    static immutable ubyte[8] mask = [0xff,0xff,0xfb,0xff,7,0xf8,0xbf,0x3d];
    static immutable ubyte[8] le_mask = [0x1f,0,0,0,0,0,0,0];
    return command(0x0c03) && command(0x0c01, mask) && command(0x2001, le_mask);
}
