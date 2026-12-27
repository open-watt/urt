/// Bluetooth LE on AmebaD. The controller shares the radio with WLAN, whose driver calibrates it.
module urt.driver.ameba.ble;

version (AmebaD):
version (AmebaWlan):

import core.volatile;
import urt.driver.ameba.wifi : radio_failed, radio_idle, radio_started, start_radio;
import urt.driver.ameba.wlan_power : hold_radio, RadioUser, release_radio;
import urt.driver.ameba.wlan_station : wlan_netif;
import urt.driver.ameba.wlan_wpa : adapter;
import urt.driver.ble;
import urt.driver.hci_host;
import urt.driver.irq : irq_critical, irq_handler_set, irq_line_disable, irq_line_enable;
import urt.driver.vendor_tasks : service_tasks, task_create, task_sleep;
import urt.log : log_error, log_info;
import urt.mem.alloc : alloc, free;
import urt.time : get_time, MonoTime, msecs;

nothrow @nogc:

enum uint num_ble = 1;

bool ble_hw_open(uint port, ref const BLEConfig cfg)
{
    if (port || opened || !start_radio())
        return false;
    // A fibre still turning the controller off carries on by turning it on again.
    if (!running && !task_create(&run, "ble", 8192, null, 6))
        return false;
    running = true;
    opened = true;
    ++session;
    signal();
    return true;
}

bool ble_hw_starting(uint port)
    => !port && opened && !ble_hw_failed(port) && !(up && host_ready);

bool ble_hw_failed(uint port)
    => !port && opened && (failed || (up && host_failed));

bool ble_hw_stop(uint port)
{
    if (port || !opened)
        return true;
    if (!stopping)
        host_stop();
    stopping = true;
    up = false;
    return !running;
}

void ble_hw_close(uint port)
{
    if (port || !opened)
        return;
    ble_hw_stop(port);
    opened = stopping = failed = false;
}

bool ble_hw_service(uint port, size_t budget)
{
    if (port || !opened || servicing)
        return false;
    servicing = true;
    scope(exit) servicing = false;
    service_tasks();
    for (; up && budget; --budget)
    {
        ubyte[64] chunk = void;
        const n = peek(chunk);
        if (!n)
            break;
        rx_first = cast(uint)((rx_first + host_receive(chunk[0 .. n])) % rx.length);
    }
    if (up)
        host_service();
    return up && rx_first != volatileLoad(&rx_last);
}

/// The controller's start and the WLAN driver's tasks need polling. Received data signals by itself.
MonoTime ble_hw_service_deadline(uint port)
    => opened ? get_time() + (up ? 20 : 2).msecs : MonoTime.init;

void ble_hw_poll(uint port)
{
    ble_hw_service(port, 32);
}

bool ble_hw_scan_start(uint port, ref const BLEScanConfig cfg)
{
    if (opened)
        host_scan_start(cfg);
    return opened;
}

void ble_hw_scan_stop(uint port)
{
    host_scan_stop();
}

BLEAdv ble_hw_adv_start(uint port, ref const BLEAdvConfig cfg)
{
    return opened && host_adv_start(cfg) ? BLEAdv(0) : BLEAdv.init;
}

void ble_hw_adv_stop(uint port, BLEAdv)
{
    host_adv_stop();
}

bool ble_hw_connect(uint port, ref const ubyte[6] peer, BLEAddrType type, ref const BLEConnConfig cfg)
    => up && host_connect(peer, type, cfg);
void ble_hw_connect_cancel(uint port)
{
    if (up)
        host_connect_cancel();
}
bool ble_hw_disconnect(uint port, BLEConn conn)
    => up && host_disconnect(conn);
bool ble_hw_gatt_discover(uint port, BLEConn conn)
    => up && host_discover(conn);
bool ble_hw_gatt_read(uint port, BLEConn conn, ushort handle)
    => up && host_read(conn, handle);
bool ble_hw_gatt_write(uint port, BLEConn conn, ushort handle, const(ubyte)[] data, bool with_response)
    => up && host_write(conn, handle, data, with_response);
bool ble_hw_gatt_subscribe(uint port, BLEConn conn, ushort handle, bool enable)
    => up && host_subscribe(conn, handle, enable);
ushort ble_hw_get_mtu(uint port, BLEConn conn)
    => up ? host_mtu(conn) : 0;
byte ble_hw_get_rssi(uint port, BLEConn conn)
    => up ? host_rssi(conn) : -128;

bool ble_hw_get_mac(uint port, ref ubyte[6] mac)
{
    if (!up || !host_ready)
        return false;
    mac = host_address;
    return true;
}

void ble_hw_set_scan_callback(uint port, BLEScanCallback cb)
{
    host_callbacks.scan = cb;
}

void ble_hw_set_conn_callback(uint port, BLEConnCallback cb)
{
    host_callbacks.conn = cb;
}

void ble_hw_set_discover_callback(uint port, BLEDiscoverCallback cb)
{
    host_callbacks.discover = cb;
}

void ble_hw_set_read_callback(uint port, BLEReadCallback cb)
{
    host_callbacks.read = cb;
}

void ble_hw_set_write_callback(uint port, BLEWriteCallback cb)
{
    host_callbacks.write = cb;
}

void ble_hw_set_notify_callback(uint port, BLENotifyCallback cb)
{
    host_callbacks.notify = cb;
}

void ble_hw_set_ready_callback(BLEReadyCallback cb)
{
    ready = cb;
}

uint ble_hw_take_rx_drops(uint port)
{
    const n = rx_lost;
    rx_lost = 0;
    return n + host_take_rx_drops();
}

private:

__gshared BLEReadyCallback ready;
__gshared bool opened, up, running, stopping, failed, servicing, coexisting;
__gshared uint session;

void signal()
{
    if (ready)
        ready();
}

/// Whether the user still wants what the fibre started for `mine`.
bool wanted(uint mine)
    => opened && !stopping && session == mine;

/// The controller says what it is doing with the radio, and the WLAN driver shares it accordingly.
void vendor_event(const(ubyte)[] p)
{
    enum ubyte coexistence_report = 0x25;
    if (p.length > 3 && p[0] == coexistence_report)
        rltk_coex_mailbox_to_wifi(&p[2], cast(ubyte)(p.length - 2));
}

/// The WLAN driver's own time slots either starve the clients of an access point, or repeat with our beacons
/// and can hide those of the network a station has joined. So Bluetooth goes first, and scans less while WLAN is
/// in use, at an interval that drifts past every beacon.
void share_radio()
{
    enum bluetooth_first = 2, slots_offset = 0x2278;
    if (!up)
        return;
    if (radio_idle)
        host_scan_limit(0, 0);
    else
        host_scan_limit(130, 30);
    const slots = *cast(int**)(adapter(0) + slots_offset);
    if (slots && *slots != bluetooth_first)
        rtl8721d_pstdma_table(adapter(0), bluetooth_first);
}

extern(C) void run(void*)
{
    while (opened && !stopping && !failed)
    {
        const mine = session;
        while (wanted(mine) && !radio_started && !radio_failed)
            task_sleep(1);
        const failure = !wanted(mine) ? null : radio_failed ? "the WLAN driver, which it depends on," : start_controller();
        if (wanted(mine) && failure)
        {
            log_error("ble", "controller start failed at: ", failure);
            failed = true;
        }
        else if (wanted(mine))
        {
            up = true;
            host_start(&uart_send, &vendor_event);
            while (wanted(mine) && !host_failed)
            {
                task_sleep(20);
                share_radio();
            }
            failed = wanted(mine);
        }
        up = false;
        stop_controller();
    }
    running = false;
    signal();
}


// The controller: power, firmware and calibration, following the SDK's hci_board.c and hci_process.c

enum uint power = 0x4000_0000, function_enable = 0x4000_0204, clock_enable = 0x4000_0214;
enum uint function1_enable = 0x4000_0200, clock1_enable = 0x4000_0210;

/// Realtek's firmware image for the controller, extracted from the SDK.
static immutable ubyte[] image = cast(immutable ubyte[])import("ameba_bt_patch.bin");
enum uint image_offset = image[18] | image[19] << 8 | image[20] << 16 | image[21] << 24;
enum uint image_length = image[16] | image[17] << 8;
static assert(image[0 .. 8] == cast(immutable ubyte[])"Realtech" && image[12] == 1 && image[14] == firmware_chip);
static assert(image_offset + image_length <= image.length);
enum ubyte firmware_chip = 3;

__gshared ubyte[0x20] logical;   // eFuse 0x190
__gshared ubyte[19] factory;     // eFuse 0x120 and 0x1fd
__gshared ubyte[19] physical;    // the same, with the calibration in use
__gshared bool calibration_read;
__gshared HciReader* reply;

void set(uint address, uint bits, bool on)
{
    auto p = cast(uint*)address;
    volatileStore(p, on ? volatileLoad(p) | bits : volatileLoad(p) & ~bits);
}

string start_controller()
{
    if (!read_calibration())
        return "eFuse";

    set(power, 3, true);
    task_sleep(5);
    set(power, 1 << 16, false); // isolation
    task_sleep(5);
    set(function_enable, 1 << 24, false);
    task_sleep(5);
    set(function_enable, 1 << 24, true);
    task_sleep(50);
    set(clock_enable, 1 << 24, true);
    task_sleep(5);
    uart_open();

    auto memory = cast(ubyte[])alloc(HciReader.sizeof, 4);
    if (!memory.ptr)
        return "memory";
    reply = cast(HciReader*)memory.ptr;
    *reply = HciReader.init;
    scope(exit)
    {
        reply = null;
        free(memory);
    }

    if (!calibrate())
        return "calibration";
    // An idle WLAN driver would turn off the radio, and the controller with it.
    auto wlan = adapter(0);
    if (!wlan)
        return "WLAN power";
    coexisting = true;
    if (!hold_radio(RadioUser.bluetooth) || rtw_pm_set_lps(wlan, 0))
        return "WLAN power";
    rltk_coex_bt_enable(1);

    const(ubyte)[] r;
    if (!command(0x1001, null, r) || r.length < 8)
        return "version";
    if ((r[6] | r[7] << 8) == 0x8721) // the ROM's own number, so nothing is loaded yet
    {
        if (!command(0xfc6d, null, r) || r.length < 1 || r[0] + 1 != firmware_chip)
            return "chip revision";
        static immutable ubyte[4] fast = [0x04, 0x50, 0xf7, 0x03];
        if (!command(0xfc17, fast, r))
            return "link speed";
        UART_SetBaud(uart, 921_600);
        task_sleep(50);
        if (!load_firmware())
            return "firmware";
    }
    if (!command(0xfd91, physical, r))
        return "calibration values";
    if (!command(0x0c03, null, r))
        return "reset";
    log_info("ble", "controller started");
    return null;
}

void stop_controller()
{
    if (coexisting)
    {
        enum default_lps = 9;
        rltk_coex_bt_enable(0);
        release_radio(RadioUser.bluetooth);
        rtw_pm_set_lps(adapter(0), default_lps);
    }
    coexisting = false;
    irq_line_disable(uart_irq);
    write_reg(ier, 0);
    irq_handler_set(uart_irq, null);
    set(clock_enable, 1 << 24, false);
    set(function_enable, 1 << 24, false);
    set(power, 1 << 16, true);
    set(power, 3, false);
}

/// Waits for the result. `result` follows the status byte and lasts until the next command.
bool command(ushort op, const(ubyte)[] data, out const(ubyte)[] result)
{
    ubyte[260] p = void;
    const ubyte[4] header = [HciPacket.command, cast(ubyte)op, cast(ubyte)(op >> 8), cast(ubyte)data.length];
    p[0 .. 4] = header;
    p[4 .. 4 + data.length] = data[];
    reply.clear();
    if (!uart_send(p[0 .. 4 + data.length]))
        return false;
    const start = get_time();
    while (get_time() - start < 1000.msecs)
    {
        ubyte[1] b = void;
        while (peek(b))
        {
            rx_first = (rx_first + 1) % rx.length;
            if (!reply.put(b[0]))
                continue;
            const e = reply.packet;
            if (e.length >= 7 && e[1] == 0x0e && e[4] == (op & 0xff) && e[5] == op >> 8)
            {
                result = e[7 .. $];
                return !e[6];
            }
        }
        if (!opened || stopping)
            return false;
        task_sleep(1);
    }
    return false;
}

bool load_firmware()
{
    // The settings follow the firmware as one stream. The last word of the firmware names its version.
    ubyte[80] settings = void;
    const settings_length = make_settings(settings);
    const total = image_length + settings_length;
    ubyte[253] p = void;
    for (uint at, index; at < total; ++index)
    {
        const n = total - at < 252 ? total - at : 252;
        foreach (i; 0 .. n)
        {
            const k = at + i;
            p[1 + i] = k >= image_length ? settings[k - image_length] :
                k >= image_length - 4 ? image[8 + k - (image_length - 4)] : image[image_offset + k];
        }
        at += n;
        // The index counts to 0x7f, then repeats from 1. The top bit marks the last piece.
        p[0] = cast(ubyte)((index < 0x80 ? index : (index - 0x80) % 0x7f + 1) | (at == total ? 0x80 : 0));
        const(ubyte)[] r;
        if (!command(0xfc20, p[0 .. 1 + n], r))
            return false;
    }
    return true;
}

uint make_settings(ref ubyte[80] s)
{
    static immutable ubyte[55] defaults = [
        0x55, 0xab, 0x23, 0x87, 49, 0,                     // signature and the length that follows
        0x30, 0, 6, 0, 0, 0, 0, 0, 0,                      // address
        0x0c, 0, 4, 0x04, 0x50, 0xf7, 0x03,                // 921600 baud
        0x18, 0, 1, 0x5c,                                  // flow control
        0x94, 1, 6, 0x08, 0, 0, 0, 0x27, 0x07,             // transmit power
        0x9f, 1, 5, 0x23, 0x23, 0x23, 0x23, 0x59,
        0xa4, 1, 4, 0xfe, 0xfe, 0xfe, 0xfe,
        0xd6, 0, 2, 0x8c, 0x8c];                           // receive and transmit delay
    s[0 .. defaults.length] = defaults[];

    // Without a programmed address, use the one after the two WLAN interfaces.
    ubyte[6] address = logical[0 .. 6];
    static immutable ubyte[6] erased = 0xff;
    if (address == erased)
    {
        address = wlan_netif[0].mac;
        address[0] |= 2;
        address[5] += 2;
    }
    foreach (i; 0 .. 6)
        s[9 + i] = address[5 - i];

    auto tx = s[29 .. 35];
    const flags = logical[6];
    ushort flatness = cast(ushort)(physical[10] | physical[11] << 8);
    bool flat = !(physical[2] & 1);
    if (flags != 0xff)
    {
        tx[0] = flags;
        if (flags & 2)
            tx[1] = logical[7];
        if (flags & 4)
        {
            tx[2 .. 4] = logical[8 .. 10];
            flatness = cast(ushort)(tx[2] | tx[3] << 8);
            flat = true;
        }
        if (flags & 0x20)
            tx[4 .. 6] = logical[10 .. 12];
    }
    if (flat)
        bt_flatk_8721d(flatness);
    foreach (i; 0 .. 5)
        if (logical[12 + i] != 0xff)
            s[38 + i] = logical[12 + i];
    foreach (i; 0 .. 4)
        if (logical[18 + i] != 0xff)
            s[46 + i] = logical[18 + i];
    return defaults.length;
}

bool read_calibration()
{
    // Reading the eFuse takes 50 ms.
    if (calibration_read)
    {
        physical = factory;
        return true;
    }
    auto map = cast(ubyte[])alloc(1024, 4);
    if (!map.ptr)
        return false;
    scope(exit) free(map);
    if (!rom_EFUSE_LogicalMap_Read(map.ptr))
        return false;
    logical[] = map[0x190 .. 0x1b0];
    foreach (i, ref b; factory)
        EFUSERead8(0, cast(uint)(i < 16 ? 0x120 + i : 0x1fd + i - 16), &b, 7);
    if (!factory[7])
        factory[7] = 0x13;
    physical = factory;
    return calibration_read = true;
}

/// Uses the factory's I/Q calibration, or measures it.
bool calibrate()
{
    uint[4] v; // IQK x and y, I and Q offsets
    const programmed = logical[22 .. 24] != blank && logical[24 .. 26] != blank && logical[26] != 0xff && logical[27] != 0xff;
    if (programmed && (!(logical[0x11] & 1) || (physical[1] & 1)))
        v = [logical[22] | logical[23] << 8, logical[24] | logical[25] << 8, logical[27], logical[26]];
    else if ((logical[0x11] & 1) && !(physical[1] & 1))
    {
        if (physical[0])
            bt_dck_write(physical[14], physical[15]);
        bt_lok_write(physical[13], physical[12]);
        return true;
    }
    else
    {
        static immutable ubyte[4][4] steps = [[0, 0, 0x40, 0], [1, 0x80, 1, 0], [2, 0, 0x38, 0], [0x3f, 0, 4, 0]];
        const(ubyte)[] r;
        foreach (ref s; steps)
            if (!command(0xfd4a, s, r))
                return false;
        if (!bt_iqk_8721d(v.ptr, 0))
            return false;
    }
    bt_lok_write(v[2], v[3]);
    physical[0] = 0;
    physical[1] &= 0xfe;
    const ubyte[4] iqk = [cast(ubyte)v[0], cast(ubyte)(v[0] >> 8), cast(ubyte)v[1], cast(ubyte)(v[1] >> 8)];
    physical[3 .. 7] = iqk;
    return true;
}

static immutable ubyte[2] blank = 0xff;


// UART1, wired to the controller inside the chip, with hardware flow control

enum uint uart = 0x4000_a000, uart_irq = 35;
enum uint ier = 0x04, lcr = 0x0c, lsr = 0x14, data_reg = 0x24;
enum uint rx_irq = 1, tx_irq = 2, timeout_irq = 0x20;

__gshared ubyte[2048] rx;
__gshared ubyte[1024] tx;
__gshared uint rx_first, rx_last, tx_first, tx_last, rx_lost;
__gshared bool rx_paused;

void uart_open()
{
    struct Init { uint dma, word, stop, parity, parity_type, stick, flow, level, report, timeout; }
    set(function1_enable, 3 << 2, true);
    set(clock1_enable, 1 << 2, true);
    irq_line_disable(uart_irq);
    rx_first = rx_last = tx_first = tx_last = 0;
    rx_paused = false;
    Init i;
    UART_StructInit(&i);
    i.word = 1; // 8 bits
    i.stop = i.parity = i.stick = 0;
    i.parity_type = 1;
    i.flow = 1;
    i.level = 0xc0; // 14 bytes
    UART_Init(uart, &i);
    UART_ClearTxFifo(uart);
    UART_SetBaud(uart, 115_200);
    write_reg(lcr, read_reg(lcr) & ~(1u << 3)); // the reset value enables parity
    irq_handler_set(uart_irq, &uart_isr);
    write_reg(ier, rx_irq | timeout_irq);
    irq_line_enable(uart_irq);
    UART_RxCmd(uart, 1);
}

uint read_reg(uint offset)
    => volatileLoad(cast(uint*)(uart + offset));

void write_reg(uint offset, uint value)
{
    volatileStore(cast(uint*)(uart + offset), value);
}

uint used(uint first, uint last, size_t size)
    => cast(uint)((last + size - first) % size);

/// Copies up to `into.length` received bytes and leaves them queued.
size_t peek(ubyte[] into)
{
    size_t n = used(rx_first, volatileLoad(&rx_last), rx.length);
    if (n > into.length)
        n = into.length;
    foreach (i; 0 .. n)
        into[i] = rx[(rx_first + i) % rx.length];
    if (rx_paused && n < 64)
    {
        auto guard = irq_critical();
        rx_paused = false;
        write_reg(ier, read_reg(ier) | rx_irq | timeout_irq);
    }
    return n;
}

bool uart_send(const(ubyte)[] packet)
{
    if (tx.length - 1 - used(volatileLoad(&tx_first), tx_last, tx.length) < packet.length)
        return false;
    foreach (i, b; packet)
        tx[(tx_last + i) % tx.length] = b;
    auto guard = irq_critical();
    tx_last = cast(uint)((tx_last + packet.length) % tx.length);
    write_reg(ier, read_reg(ier) | tx_irq);
    return true;
}

void uart_isr(uint)
{
    const status = read_reg(lsr);
    if (status & 2)
        ++rx_lost;
    bool received;
    while (read_reg(lsr) & 1)
    {
        const next = (rx_last + 1) % rx.length;
        if (next == rx_first)
        {
            // Leave the rest in the FIFO, which holds the controller off.
            rx_paused = true;
            write_reg(ier, read_reg(ier) & ~(rx_irq | timeout_irq));
            break;
        }
        rx[rx_last] = cast(ubyte)read_reg(data_reg);
        rx_last = cast(uint)next;
        received = true;
    }
    if ((read_reg(ier) & tx_irq) && (read_reg(lsr) & 0x20))
    {
        foreach (_; 0 .. 16)
        {
            if (tx_first == tx_last)
                break;
            write_reg(data_reg, tx[tx_first]);
            tx_first = (tx_first + 1) % tx.length;
        }
        if (tx_first == tx_last)
            write_reg(ier, read_reg(ier) & ~tx_irq);
    }
    if (received && up)
        signal();
}

extern(C):

void UART_StructInit(void* init);
void UART_Init(uint uart, void* init);
void UART_SetBaud(uint uart, uint baud);
void UART_ClearTxFifo(uint uart);
void UART_RxCmd(uint uart, uint enable);
uint EFUSERead8(uint control, uint address, ubyte* data, ubyte voltage);
uint rom_EFUSE_LogicalMap_Read(ubyte* map);
uint bt_iqk_8721d(uint* result, ubyte store);
uint bt_lok_write(uint i, uint q);
uint bt_dck_write(uint q, uint i);
uint bt_flatk_8721d(ushort flatness);
void rltk_coex_bt_enable(int enable);
void rtl8721d_pstdma_table(ubyte* adapter, uint table);
int rtw_pm_set_lps(ubyte* adapter, ubyte mode);
int rltk_coex_mailbox_to_wifi(const(ubyte)* data, ubyte length);
