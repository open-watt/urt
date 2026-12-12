module urt.driver.bl618.ble;

version (BL618Ble):

import urt.driver.ble;
import urt.driver.bl618.ble_port : controller_open, command;
import urt.driver.bl_common.identity : chip_mac_address;
import urt.driver.irq : irq_critical;

nothrow @nogc:

enum uint num_ble = 1;

private __gshared BLEScanCallback scan_callback;
private __gshared BLEReadyCallback ready;
private __gshared BLEAdvReport[8] reports;
private __gshared uint head, tail, dropped;
private __gshared bool opened, scanning, advertising;

bool ble_hw_open(uint port, ref const BLEConfig cfg)
{
    if (opened || cfg.tx_power || cfg.preferred_phy != BLEPhy.phy_1m || !controller_open())
        return false;
    // HCI Reset has now confirmed both procedures are stopped.
    scanning = advertising = false;
    tail = head;
    dropped = 0;
    opened = true;
    return true;
}

void ble_hw_close(uint port)
{
    ble_hw_scan_stop(port);
    ble_hw_adv_stop(port, BLEAdv(0));
    scan_callback = null;
    opened = false;
}

bool ble_hw_scan_start(uint port, ref const BLEScanConfig cfg)
{
    const interval = cfg.interval_ms * 8 / 5;
    const window = cfg.window_ms * 8 / 5;
    if (!opened || scanning || window < 4 || window > interval || interval > 0x4000)
        return false;
    ubyte[7] parameters = [cfg.active, cast(ubyte)interval, cast(ubyte)(interval >> 8),
        cast(ubyte)window, cast(ubyte)(window >> 8), 0, 0];
    ubyte[2] start = [1, cfg.filter_duplicates];
    scanning = command(0x200b, parameters) && command(0x200c, start);
    return scanning;
}

void ble_hw_scan_stop(uint port)
{
    if (scanning)
    {
        ubyte[2] stop;
        if (command(0x200c, stop))
            scanning = false;
    }
    tail = head;
}

BLEAdv ble_hw_adv_start(uint port, ref const BLEAdvConfig cfg)
{
    const interval = cfg.interval_ms * 8 / 5;
    if (!opened || advertising || cfg.tx_power || cfg.adv_data.length > 31 || cfg.scan_rsp.length > 31 ||
        interval < 32 || interval > 0x4000 ||
        (cfg.adv_type != BLEAdvType.nonconnectable && cfg.adv_type != BLEAdvType.scannable))
        return BLEAdv.init;
    ubyte[15] params;
    params[0] = params[2] = cast(ubyte)interval;
    params[1] = params[3] = cast(ubyte)(interval >> 8);
    params[4] = cast(ubyte)cfg.adv_type;
    params[13] = 7;
    if (!command(0x2006, params))
        return BLEAdv.init;
    const(ubyte)[][2] fields = [cfg.adv_data, cfg.scan_rsp];
    foreach (index, bytes; fields)
    {
        ubyte[32] payload;
        payload[0] = cast(ubyte)bytes.length;
        payload[1 .. 1 + bytes.length] = bytes;
        if (!command(cast(ushort)(0x2008 + index), payload))
            return BLEAdv.init;
    }
    ubyte[1] start = [1];
    advertising = command(0x200a, start);
    return advertising ? BLEAdv(0) : BLEAdv.init;
}

bool ble_hw_adv_stop(uint port, BLEAdv adv)
{
    if (advertising && adv.id == 0)
    {
        ubyte[1] stop;
        if (!command(0x200a, stop))
            return false;
        advertising = false;
    }
    return true;
}

// Legacy LE Advertising Report events contain one or more variable-length records.
package void receive_reports(const(ubyte)[] data)
{
    if (!opened || !scanning || !data.length)
        return;
    const count = data[0];
    data = data[1 .. $];
    foreach (_; 0 .. count)
    {
        if (data.length < 10 || data[8] > 31 || data.length < 10 + data[8])
            return;
        const length = data[8];
        if (head - tail == reports.length)
            ++dropped;
        else
        {
            auto report = &reports[head % reports.length];
            report.adv_type = data[0] <= 3 ? cast(BLEAdvType)data[0] : BLEAdvType.nonconnectable;
            report.addr_type = cast(BLEAddrType)data[1];
            foreach (i; 0 .. 6)
                report.addr[i] = data[7 - i];
            report.data_len = length;
            report.data_buf[0 .. length] = data[9 .. 9 + length];
            report.rssi = cast(byte)data[9 + length];
            report.tx_power = -128;
            ++head;
        }
        data = data[10 + length .. $];
    }
    if (ready)
        ready();
}

bool ble_hw_service(uint port, size_t budget)
{
    while (budget && tail != head)
    {
        const report = reports[tail++ % reports.length];
        if (scan_callback)
            scan_callback(BLE(cast(ubyte)port), report);
        --budget;
    }
    return tail != head;
}

void ble_hw_poll(uint port) { ble_hw_service(port, reports.length); }
uint ble_hw_take_rx_drops(uint port)
{
    auto guard = irq_critical();
    const count = dropped;
    dropped = 0;
    return count;
}
bool ble_hw_get_mac(uint port, ref ubyte[6] mac) => chip_mac_address(mac);
void ble_hw_set_ready_callback(BLEReadyCallback cb) { ready = cb; }
void ble_hw_set_scan_callback(uint port, BLEScanCallback cb) { scan_callback = cb; }

// Observer and broadcaster roles do not establish ACL connections.
bool ble_hw_connect(uint, ref const ubyte[6], BLEAddrType, ref const BLEConnConfig) => false;
void ble_hw_connect_cancel(uint) {}
bool ble_hw_disconnect(uint, BLEConn) => false;
byte ble_hw_get_rssi(uint, BLEConn) => -128;
bool ble_hw_gatt_discover(uint, BLEConn) => false;
bool ble_hw_gatt_read(uint, BLEConn, ushort) => false;
bool ble_hw_gatt_write(uint, BLEConn, ushort, const(ubyte)[], bool) => false;
bool ble_hw_gatt_subscribe(uint, BLEConn, ushort, bool) => false;
void ble_hw_set_conn_callback(uint, BLEConnCallback) {}
void ble_hw_set_discover_callback(uint, BLEDiscoverCallback) {}
void ble_hw_set_read_callback(uint, BLEReadCallback) {}
void ble_hw_set_write_callback(uint, BLEWriteCallback) {}
void ble_hw_set_notify_callback(uint, BLENotifyCallback) {}
