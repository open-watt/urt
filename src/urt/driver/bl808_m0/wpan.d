/// The BL808's 802.15.4 radio, driven by the BL618's library. It shares the analog part with Wi-Fi and Bluetooth, and an arbiter in hardware
/// decides who has it. The MAC filters frames and acknowledges them by itself.
module urt.driver.bl808_m0.wpan;

version (BL808Wpan):

import core.volatile : volatileLoad, volatileStore;
import urt.driver.bl808_m0.wifi : wifi_library_up;
import urt.driver.vendor_tasks : service_tasks;
import urt.driver.bl_common.identity : chip_mac_address;
import urt.driver.irq : irq_critical, irq_handler_set, irq_line_disable, irq_line_enable;
import urt.driver.wpan;
import urt.log : log_error, log_info;
import urt.mem.pagepool : Page, page_alloc, page_free;
import urt.time : get_time, MonoTime, seconds;

nothrow @nogc:

enum uint num_wpan = 1;

bool wpan_hw_open(uint port, ref const WpanConfig cfg)
{
    if (port || opened || cfg.tx_power < 0 || cfg.tx_power > max_power || !wifi_library_up())
        return false;
    config = cfg;
    if (config.extended_address == typeof(config.extended_address).init &&
        !wpan_hw_get_hardware_address(port, config.extended_address))
        return false;
    foreach (ref slot; queue)
    {
        slot.page = new_page();
        if (!slot.page)
        {
            clear_queue();
            return false;
        }
    }
    opened = true;
    failed = false;
    began = get_time();
    return true;
}

void wpan_hw_close(uint port)
{
    if (port || !opened)
        return;
    if (up)
    {
        report();
        irq_line_disable(irq_line);
        lmac154_disableRx();
        lmac154_disable1stStack();
    }
    opened = up = transmitting = done = wifi_idle = false;
    received = null;
    completed = null;
    clear_queue();
}

bool wpan_hw_set_channel(uint port, ubyte channel)
{
    if (port || !opened)
        return false;
    config.channel = channel;
    if (up && !transmitting)
        tune();
    return true;
}

ubyte wpan_hw_get_channel(uint port)
    => port || !opened ? 0 : config.channel;

bool wpan_hw_set_tx_power(uint port, byte power_dbm)
{
    if (port || !opened || power_dbm < 0 || power_dbm > max_power)
        return false;
    config.tx_power = power_dbm;
    if (up)
        lmac154_setTxPower(power_dbm ? power_dbm : max_power);
    return true;
}

bool wpan_hw_set_promiscuous(uint port, bool enable)
{
    config.promiscuous = enable;
    return configure(port);
}

bool wpan_hw_set_pan_id(uint port, ushort pan_id)
{
    config.pan_id = pan_id;
    return configure(port);
}

bool wpan_hw_set_short_address(uint port, ushort address)
{
    config.short_address = address;
    return configure(port);
}

bool wpan_hw_set_extended_address(uint port, ref const ubyte[8] address)
{
    config.extended_address = address;
    return configure(port);
}

/// Made from the chip's one MAC address.
bool wpan_hw_get_hardware_address(uint port, ref ubyte[8] address)
{
    ubyte[6] mac = void;
    if (port || !chip_mac_address(mac))
        return false;
    address = [mac[0], mac[1], mac[2], 0xff, 0xfe, mac[3], mac[4], mac[5]];
    return true;
}

bool wpan_hw_get_extended_address(uint port, ref ubyte[8] address)
{
    if (port || !opened)
        return false;
    address = config.extended_address;
    return true;
}

bool wpan_hw_set_frame_pending(uint port, const(ubyte)[] address, bool pending)
{
    if (port || !up)
        return false;
    if (address.length == 2)
    {
        const ushort on_air = address[0] << 8 | address[1];
        if (pending)
            return lmac154_fptSetShortAddrPending(on_air, 1) == 0;
        lmac154_fptRemoveShortAddr(on_air);
        return true;
    }
    align(4) ubyte[8] on_air = void;
    foreach (i, b; address)
        on_air[7 - i] = b;
    if (pending)
        return lmac154_fptSetLongAddrPending(on_air.ptr, 1) == 0;
    lmac154_fptRemoveLongAddr(on_air.ptr);
    return true;
}

bool wpan_hw_tx(uint port, const(ubyte)[] frame, bool cca)
{
    if (port || !up || transmitting || done)
        return false;

    (cast(ubyte*)outgoing.ptr)[0 .. frame.length] = frame[];
    const channel = config.channel - wpan_min_channel;
    uint options = cast(uint)frame.length | channel << 8 | channel << 12;
    if (cca)
        options |= TxOption.cca | max_backoffs << 16;
    if (frame[0] & fcf_ack_request)
    {
        options |= TxOption.ack;
        if (frame.length > 1 && (frame[1] & fcf_version) == fcf_version_2015)
            options |= TxOption.enhanced_ack;
    }
    transmission = Transmission(outgoing.ptr, options, 0, &on_transmitted);

    // When the radio is busy the library keeps the frame, and its interrupt handler sends it later.
    auto guard = irq_critical();
    transmitting = true;
    if (lmac154_triggerParamTx(&transmission) < 0)
        transmitting = false;
    else if (!cca && frame.length > 90)
        trace(Traced.send, 1500, 2500);
    return transmitting;
}

void wpan_hw_set_rx_callback(uint port, WpanRxCallback cb)
{
    if (!port && opened)
        received = cb;
}

void wpan_hw_set_tx_callback(uint port, WpanTxCallback cb)
{
    if (!port && opened)
        completed = cb;
}

void wpan_hw_set_ready_callback(WpanReadyCallback cb)
{
    ready = cb;
    signal();
}

uint wpan_hw_take_rx_drops(uint port)
{
    if (port || !opened)
        return 0;
    auto guard = irq_critical();
    const n = drops;
    drops = 0;
    return n;
}

bool wpan_hw_service(uint port, size_t budget)
{
    if (port || !opened || failed || servicing)
        return false;
    if (!up)
    {
        service_tasks();
        if (wifi_library_up())
            start();
        else if (get_time() - began > 3.seconds)
        {
            log_error("wpan", "radio did not start");
            failed = true;
        }
        return !up && !failed;
    }

    if (get_time() - reported > 2.seconds)
        report();
    if (wifi_idle)
    {
        wifi_idle = false;
        mm_active();
    }
    servicing = true;
    scope(exit) servicing = false;
    for (; up && budget; --budget)
        if (!deliver_result() && !deliver_frame())
            break;
    return up && (done || head != tail);
}


private:

enum uint irq_line = 64;
enum uint tx_buffer = 0x2c000200, rx_buffer = 0x2c000400, buffer_length = 0xfc;
enum byte max_power = 14;           // dBm
enum uint max_backoffs = 4;         // macMaxCsmaBackoffs
enum ubyte fcf_ack_request = 1 << 5, fcf_version = 3 << 4, fcf_version_2015 = 2 << 4;

enum TxOption : uint
{
    cca = 1 << 20,
    ack = 1 << 21,
    enhanced_ack = 1 << 22,
}

enum TxStatus : int
{
    sent,
    acknowledged,
    backoff_failed,
    aborted,
    hardware_error,
    too_late,
    no_ack,
    channel_busy,
}

// Layouts from lmac154.h.
struct Transmission
{
    uint* frame;
    uint options;       // length, channel, channel afterwards, backoffs, then TxOption
    uint ack_time;
    extern(C) void function(int status, uint* ack, uint length) nothrow @nogc done;
    void* next;
}

struct Reception
{
    ubyte length;
    ubyte neighbour;
    ubyte header_length;
    ubyte flags;
    ushort error;
}

enum ubyte frame_pending = 1 << 2;
enum int rx_done = 1;
enum uint first_stack = 1 << 29;

struct Slot
{
    Page* page;
    WpanRxInfo info;
}

__gshared
{
    WpanConfig config;
    bool opened, up, failed, servicing, wifi_idle;
    MonoTime began;
    WpanRxCallback received;
    WpanTxCallback completed;
    WpanReadyCallback ready;
    Transmission transmission;
    uint[(wpan_max_frame + 3) / 4] outgoing;

    // Shared with the interrupt.
    Slot[16] queue;
    uint head, tail, drops;
    bool transmitting, done;
    int tx_status;
    uint interrupts, heard, bad;
    uint[8] statuses;
    uint[32] causes;
    MonoTime reported;
    void function(uint) nothrow @nogc handler;
    ubyte[wpan_max_frame] ack;
    ubyte ack_length;
    WpanRxInfo ack_info;
}

void start()
{
    dump("before");
    auto clocks = cast(uint*)0x20000588;
    volatileStore(clocks, volatileLoad(clocks) | 1 << 9);
    dump("clocked");
    lmac154_init();
    dump("init");
    lmac154_disableHwAutoTxAck();
    if (lmac154_isHwAutoTxAckEnabled())
    {
        log_error("wpan", "automatic acknowledgements did not turn off");
        failed = true;
        return;
    }
    lmac154_txParam_list = null;
    lmac154_enableCoex();
    // Both calls replace the priorities that the radio library set for all three radios.
    volatileStore(cast(uint*)0x24920028, 10);
    volatileStore(cast(uint*)0x24920004, 0x5010001f);
    lmac154_setTxRetry(0);
    lmac154_fptClear();
    lmac154_setFramePendingSourceMatch(true);
    lmac154_setRxStateWhenIdle(true);
    zb_timer_cfg(0);
    handler = cast(void function(uint) nothrow @nogc)lmac154_getInterruptCallback();
    irq_handler_set(irq_line, &count_interrupt);
    lmac154_registerEventCallback(0, &on_received);
    lmac154_enable1stStack();
    up = true;
    mm_active();
    configure(0);
    if (config.tx_power)
        lmac154_setTxPower(config.tx_power);
    tune();
    irq_line_enable(irq_line);
    dump("running");
}

uint peek(uint address)
    => volatileLoad(cast(uint*)address);

void dump(const(char)[] stage)
{
    log_info("wpan", stage, ": fuses ", peek(0x20056814), " ", peek(0x20056818), " clocks ", peek(0x20000588), " reset ", peek(0x20000540),
        " rf ", peek(0x20001220), " ", peek(0x20001700), " arbiter ", peek(0x24920004), " ", peek(0x24920028), " ", peek(0x24920428), " ", peek(0x24b00400), " ", peek(0x24b00404));
    log_info("wpan", stage, ": mac ", peek(0x2c000000), " ", peek(0x2c000008), " ", peek(0x2c000020), " ", peek(0x2c00002c), " ", peek(0x2c000040),
        " ", peek(0x2c0000b4), " ", peek(0x2c0000bc), " ", peek(0x2c0000c0), " ", peek(0x2c0000c4), " ", peek(0x2c0000c8), " ", peek(0x2c0000e4), " ", peek(0x2c0000fc), " ", peek(0x2c000104), " ", peek(0x2c000180));
}

void count_interrupt(uint irq)
{
    ++interrupts;
    const cause = peek(0x2c000030);
    foreach (i, ref n; causes)
        n += cause >> i & 1;
    if (own_ack && cause & (tx_finished | 1 << 26 | 1 << 27 | 1u << 31))
    {
        own_ack = false;
        volatileStore(cast(uint*)0x2c000024, cause & (tx_finished | 1 << 26 | 1 << 27 | 1u << 31));
        if (!(cause & tx_finished))
            ++acks_stuck;
        handler(irq);
        auto receiver = cast(uint*)0x2c0000e4;
        volatileStore(receiver, volatileLoad(receiver) | 0x1000);
        if (lmac154_txParam_list)
            lmac154_triggerParamTxExt(0);
        return;
    }
    if (ack_mode == 4 && cause & frame_heard && peek(rx_buffer) & fcf_ack_request)
        direct_ack();
    handler(irq);
}

// Trial: what the radio does during an acknowledgement and during an ordinary send.
enum Traced : uint { hardware_ack, software_ack, send }
enum uint frame_heard = 1 << 21, tx_finished = 1 << 28, cycles_per_us = 320;
immutable uint[9] watched = [0x2c0000b0, 0x2c0000b4, 0x2c0000b8, 0x2c0000bc, 0x2c0000c0, 0x2c0000e4, 0x2c000030, 0x2c000180, 0x24920004];
immutable uint[2][5] ranges = [[0x20001000, 192], [0x2c000000, 128], [0x24920000, 32], [0x24920400, 32], [0x20002800, 256]];

__gshared
{
    uint ack_mode, ack_delay = 6, acks_sent, acks_stuck;
    bool own_ack;
    uint[3] traced;
    uint[10][40][3] traces;
    uint[640][3] snapshots;
}

uint cycles()
{
    uint now = void;
    asm @nogc nothrow { "rdcycle %0" : "=r" (now); }
    return now;
}

void trace(Traced kind, uint snapshot_at, uint end)
{
    if (traced[kind])
        return;
    const began = cycles();
    bool taken;
    uint n;
    for (uint now = 0; now < end * cycles_per_us; now = cycles() - began)
    {
        uint[10] row = void;
        row[0] = now / cycles_per_us;
        foreach (i, address; watched)
            row[i + 1] = peek(address);
        if (n < traces[kind].length && (!n || row[1 .. $] != traces[kind][n - 1][1 .. $]))
            traces[kind][n++] = row;
        if (!taken && now >= snapshot_at * cycles_per_us)
        {
            taken = true;
            uint at;
            foreach (ref range; ranges)
                foreach (i; 0 .. range[1])
                    snapshots[kind][at++] = peek(range[0] + i * 4);
        }
    }
    traced[kind] = n;
}

void send_now()
{
    while (cast(int)(peek(0x2c000040) - peek(0x2c000054)) < cast(int)ack_delay) {}
    auto trigger = cast(uint*)0x2c0000b4;
    volatileStore(trigger, (volatileLoad(trigger) & ~6) | 1);
    ++acks_sent;
}

// The library is told that the frame wants no acknowledgement.
void direct_ack()
{
    align(4) ubyte[4] frame = [2, 0, cast(ubyte)(peek(rx_buffer) >> 16), 0];
    LMAC154_SET_MPDU(frame.ptr, 3);
    auto check = cast(uint*)0x2c000090;
    volatileStore(check, volatileLoad(check) & ~1);
    own_ack = true;
    send_now();
}

void report()
{
    reported = get_time();
    log_info("wpan", "causes 19-23: ", causes[19], " ", causes[20], " ", causes[21], " ", causes[22], " ", causes[23], " 24-27: ", causes[24], " ", causes[25], " ", causes[26], " ", causes[27],
        " 28-31: ", causes[28], " ", causes[29], " ", causes[30], " ", causes[31]);
    log_info("wpan", "causes 7, 8, 9, 16: ", causes[7], " ", causes[8], " ", causes[9], " ", causes[16], " coex ", peek(0x2c000180));
    log_info("wpan", "received with status 0-4: ", statuses[0], " ", statuses[1], " ", statuses[2], " ", statuses[3], " ", statuses[4]);
    log_info("wpan", "interrupts ", interrupts, " frames ", heard, " errors ", bad, " status ", peek(0x2c00002c), " tx ", peek(0x2c0000b4), " rf ", peek(0x20001220), " arbiter ", peek(0x24920004), " ", peek(0x24920028), " phy ", peek(0x20002860), " ", peek(0x20002864));
}

void tune()
{
    auto guard = irq_critical();
    lmac154_disableRx();
    lmac154_setChannel(config.channel - wpan_min_channel);
    lmac154_enableRx();
}

bool configure(uint port)
{
    if (port || !opened)
        return false;
    if (!up)
        return true;
    ubyte[8] on_air = void;
    foreach (i, b; config.extended_address)
        on_air[7 - i] = b;
    auto guard = irq_critical();
    lmac154_setPanId(config.pan_id);
    lmac154_setShortAddr(config.short_address);
    lmac154_setLongAddr(on_air.ptr);
    if (config.promiscuous)
    {
        // The library hands a frame to the stack that this names, and only filtered frames set it.
        lmac154_recvInfo[0] |= first_stack;
        lmac154_disableHwAutoTxAck();
        lmac154_enableRxPromiscuousMode(0, 0);
    }
    else
    {
        lmac154_disableRxPromiscuousMode();
        lmac154_disableHwAutoTxAck(); // trial
    }
    return true;
}

bool deliver_result()
{
    if (!done)
        return false;
    WpanTxError error;
    switch (tx_status)
    {
        case TxStatus.sent, TxStatus.acknowledged:              break;
        case TxStatus.backoff_failed, TxStatus.channel_busy:    error = WpanTxError.cca_busy;   break;
        case TxStatus.aborted:                                  error = WpanTxError.aborted;    break;
        case TxStatus.no_ack:                                   error = WpanTxError.no_ack;     break;
        default:                                                error = WpanTxError.internal;   break;
    }
    done = false;
    if (lmac154_getChannel() + wpan_min_channel != config.channel)
        tune();
    // The callback may send again, which replaces the acknowledgement.
    const answer = ack;
    const info = ack_info;
    if (completed)
        completed(Wpan(0), error, answer[0 .. ack_length], info);
    return true;
}

bool deliver_frame()
{
    if (head == tail)
        return false;
    ref slot = queue[tail % queue.length];
    Page* frame = slot.page;
    const info = slot.info;
    Page* replacement = received ? new_page() : null;
    if (replacement)
        slot.page = replacement;
    {
        auto guard = irq_critical();
        ++tail;
        if (!replacement)
            ++drops;
    }
    if (replacement)
        received(Wpan(0), frame, info);
    return true;
}

Page* new_page()
    => page_alloc(wpan_max_frame - wpan_fcs_length, 8, config.rx_headroom);

void clear_queue()
{
    foreach (ref slot; queue)
    {
        if (slot.page)
            page_free(slot.page);
        slot.page = null;
    }
    head = tail = drops = 0;
}

void signal()
{
    if (ready)
        ready();
}

WpanRxInfo measured()
    => WpanRxInfo(cast(byte)lmac154_getRSSI(), cast(ubyte)lmac154_getLQI(), cast(ubyte)(lmac154_getChannel() + wpan_min_channel));

extern(C):

// Idle Wi-Fi turns the shared analog part off. Waking it here would loop forever: whatever asked for idle has not
// seen it yet, and asks again.
void __wrap_mm_hw_idle_evt()
{
    __real_mm_hw_idle_evt();
    if (up)
    {
        wifi_idle = true;
        signal();
    }
}

void on_received(int status, Reception* info, uint* frame)
{
    ++heard;
    ++statuses[status & 7];
    if (status != rx_done || !info || info.error)
        ++bad;
    if (status != rx_done || !frame || info.error || info.length <= wpan_fcs_length || info.length > wpan_max_frame)
        return;
    if (head - tail == queue.length)
        ++drops;
    else
    {
        ref slot = queue[head % queue.length];
        const length = info.length - wpan_fcs_length;
        slot.page.length = cast(ushort)length;
        (cast(ubyte[])slot.page.data)[] = (cast(const(ubyte)*)frame)[0 .. length];
        slot.info = measured();
        slot.info.ack_pending = (info.flags & frame_pending) != 0;
        ++head;
    }
    signal();
}

void on_transmitted(int status, uint* frame, uint length)
{
    tx_status = status;
    ack_length = 0;
    if (status == TxStatus.acknowledged && length > wpan_fcs_length && length <= wpan_max_frame)
    {
        ack_length = cast(ubyte)(length - wpan_fcs_length);
        ack[0 .. ack_length] = (cast(const(ubyte)*)frame)[0 .. ack_length];
        ack_info = measured();
    }
    transmitting = false;
    done = true;
    signal();
}

// These replace the library's own. The BL808's frame buffers are 256 bytes, twice the BL618's, and the last word
// of each holds the length.
int LMAC154_GET_MPDU(uint* frame, ubyte* length)
{
    const info = peek(rx_buffer + buffer_length);
    *length = info >> 24;
    if (*length <= wpan_fcs_length + 2 || *length > wpan_max_frame)
        return -1;
    const payload = *length - wpan_fcs_length;
    for (uint i = 0; i < payload; i += 4)
        frame[i / 4] = peek(rx_buffer + i);
    if (ack_mode == 4)
        *frame &= ~fcf_ack_request;
    auto fcs = cast(ubyte*)frame + payload;
    fcs[0] = cast(ubyte)(info >> 8);
    fcs[1] = cast(ubyte)(info >> 16);
    return 0;
}

int LMAC154_SET_MPDU(const(ubyte)* frame, int length)
{
    if (length <= 2 || length > wpan_max_frame - wpan_fcs_length)
        return -1;
    for (uint i = 0; i < length; i += 4)
    {
        uint word;
        foreach (uint j; 0 .. 4)
            if (i + j < length)
                word |= frame[i + j] << j * 8;
        volatileStore(cast(uint*)(tx_buffer + i), word);
    }
    auto info = cast(uint*)(tx_buffer + buffer_length);
    volatileStore(info, (volatileLoad(info) & 0xffffff) | (length + wpan_fcs_length) << 24);
    return 0;
}

// Trial: the library has set the acknowledgement to go at a set time, which never leaves the antenna.
int lmac154_writeTxAckFrame(const(ubyte)* frame, int length)
{
    LMAC154_SET_MPDU(frame, length);
    if (ack_mode == 1)
    {
        auto trigger = cast(uint*)0x2c0000b4;
        volatileStore(trigger, volatileLoad(trigger) & ~4);
        volatileStore(cast(uint*)0x2c000008, 8);
    }
    if (ack_mode == 1 || ack_mode == 2)
    {
        send_now();
        trace(Traced.software_ack, 330, 800);
    }
    else if (ack_mode == 3)
        volatileStore(cast(uint*)0x2c0000b8, peek(0x2c000054) + ack_delay);
    else
        trace(Traced.hardware_ack, 330, 800);
    return 0;
}

/// The library asks these of the SDK.
void wl_rf_set_154_tx_power(uint power_dbm)
{
}

int GLB_AHB_MCU_Software_Reset(ubyte peripheral)
{
    auto reset = cast(uint*)0x20000540;
    const value = volatileLoad(reset) & ~(1u << peripheral);
    volatileStore(reset, value);
    volatileStore(reset, value | 1u << peripheral);
    volatileStore(reset, value);
    return 0;
}

extern __gshared uint[9] lmac154_recvInfo;
extern __gshared Transmission* lmac154_txParam_list;
void __real_mm_hw_idle_evt();
void mm_active();
void lmac154_init();
void lmac154_enableCoex();
void lmac154_setTxRetry(uint);
void lmac154_fptClear();
int lmac154_fptSetShortAddrPending(ushort, ubyte);
int lmac154_fptSetLongAddrPending(ubyte*, ubyte);
int lmac154_fptRemoveShortAddr(ushort);
int lmac154_fptRemoveLongAddr(ubyte*);
void lmac154_setFramePendingSourceMatch(bool);
void lmac154_setRxStateWhenIdle(bool);
void lmac154_enable1stStack();
void lmac154_disable1stStack();
bool lmac154_registerEventCallback(int, void function(int, Reception*, uint*) nothrow @nogc);
void* lmac154_getInterruptCallback();
void lmac154_disableHwAutoTxAck();
void lmac154_enableHwAutoTxAck();
bool lmac154_isHwAutoTxAckEnabled();
void lmac154_enableRx();
void lmac154_disableRx();
void lmac154_setChannel(int);
int lmac154_getChannel();
void lmac154_setTxPower(int);
void lmac154_setPanId(ushort);
void lmac154_setShortAddr(ushort);
void lmac154_setLongAddr(ubyte*);
void lmac154_enableRxPromiscuousMode(ubyte, ubyte);
void lmac154_disableRxPromiscuousMode();
int lmac154_triggerParamTx(Transmission*);
int lmac154_triggerParamTxExt(int);
int lmac154_getRSSI();
int lmac154_getLQI();
void zb_timer_cfg(uint);
