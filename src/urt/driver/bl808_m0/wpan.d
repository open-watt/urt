/// The BL808's 802.15.4 radio, driven by the BL616's library.
///
/// Wi-Fi, Bluetooth and 802.15.4 share one receiver. The BL808 hears Wi-Fi or 802.15.4, never both, so while Wi-Fi is open the
/// two take turns. Our own Wi-Fi MAC asks other stations to wait meanwhile. The library's does not: light traffic only comes later,
/// heavy traffic breaks down.
module urt.driver.bl808_m0.wpan;

version (BL808_M0):

import core.volatile : volatileLoad, volatileStore;
import urt.driver.bl808_m0.wifi : library_acquire, library_deadline, library_release, library_service, library_used_by, LibraryUser;
version (WifiMacOwn)
    import urt.driver.bl808_m0.wifi_radio : wifi_hold, wifi_pause;
import urt.driver.bl_common.identity : chip_mac_address;
import urt.driver.irq : irq_critical, irq_handler_set, irq_line_disable, irq_line_enable;
import urt.driver.wpan;
import urt.mem.pagepool : Page, page_alloc, page_free;
import urt.time : MonoTime;

nothrow @nogc:

enum uint num_wpan = 1;

bool wpan_hw_open(uint port, ref const WpanConfig cfg)
{
    if (port || opened || cfg.tx_power)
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
    if (!library_acquire(LibraryUser.wpan))
    {
        clear_queue();
        return false;
    }
    opened = true;
    return true;
}

void wpan_hw_close(uint port)
{
    if (port || !opened)
        return;
    if (up)
    {
        irq_line_disable(irq_line);
        listening = asked = false;
        listen(false);
        version (WifiMacOwn)
            wifi_hold(false);
        lmac154_disableRx();
        lmac154_disable1stStack();
    }
    opened = up = transmitting = done = wifi_idle = false;
    received = null;
    completed = null;
    clear_queue();
    library_release(LibraryUser.wpan);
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

/// The library's power setting does nothing on this chip.
bool wpan_hw_set_tx_power(uint port, byte power_dbm)
    => !port && opened && !power_dbm;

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
    wpan_signal_ready();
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

package void wpan_signal_ready()
{
    if (ready)
        ready();
}

MonoTime wpan_hw_service_deadline(uint port)
    => port || !opened ? MonoTime.init : library_deadline();

bool wpan_hw_service(uint port, size_t budget)
{
    if (port || !opened || servicing)
        return false;
    const busy = library_service();
    if (!up)
        start();
    if (wifi_idle && !busy)
    {
        // Wi-Fi also idles to change a setting, and then wakes itself.
        wifi_idle = false;
        enum ushort mm_task = 0;
        enum int mm_idle = 0;
        if (ke_state_get(mm_task) == mm_idle)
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
enum uint start_now = 1 << 0, at_set_time = 3 << 1;
enum uint max_backoffs = 4;         // macMaxCsmaBackoffs
enum ubyte fcf_ack_request = 1 << 5, fcf_version = 3 << 4, fcf_version_2015 = 2 << 4;

// All times are in symbols of 16 us.
enum uint ack_start = 6;            // after the end of the frame it answers
enum uint longest_frame = 280;      // with some to spare
enum uint turn = 500;
enum uint grace = 300;              // the longest frame and its acknowledgement may finish after the turn
version (WifiMacOwn)
{
    // Few turns need the grace. Reserving it for all of them costs more Wi-Fi traffic than running over now and then.
    enum uint reservation = turn + 16;
    enum uint patience = 300;       // for the other Wi-Fi stations to be told of a turn
    enum uint wifi_turn = 190, spread = 256;
}
else
    enum uint wifi_turn = 312, spread = 128;

enum Reg : uint
{
    pending = 0x2c000030,
    enabled = 0x2c000020,
    clear = 0x2c000024,
    clock = 0x2c000040,
    frame_started = 0x2c000050,     // stays after a frame that failed
    frame_ended = 0x2c000054,       // the library clears it
    frame_sent = 0x2c000060,
    alarms = 0x2c000064,            // eight, of which the library leaves the sixth alone
    send = 0x2c0000b4,
    sharing = 0x2c000180,
}

enum uint turn_alarm = 5;

enum Cause : uint
{
    turn_over = 1 << turn_alarm,
    frame_failed = 1 << 20 | 1 << 22 | 1 << 23,
    received = 1 << 21,
    send_stopped = 1 << 26 | 1 << 27 | 1u << 31,
}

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
    bool opened, up, servicing, wifi_idle;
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
    extern(C) void function() nothrow @nogc library_interrupt;
    bool listening, turn_over, answering, asked;
    bool frame_timed;                   // the interrupt came with a frame's end
    uint interrupted_at, received_at, answered_at, alarm_at;
    uint random = 1;
    ubyte[wpan_max_frame] ack;
    ubyte ack_length;
    WpanRxInfo ack_info;
}

void start()
{
    auto clocks = cast(uint*)0x20000588;
    volatileStore(clocks, volatileLoad(clocks) | 1 << 9);
    lmac154_init();
    lmac154_txParam_list = null;
    lmac154_enableCoex();
    // Acknowledgements come from the library. Ones that the radio sends by itself never reach the air.
    lmac154_setStd2015Extra(true);
    // Both calls replace the priorities that the radio library set for all three radios.
    volatileStore(cast(uint*)0x24920028, 10);
    volatileStore(cast(uint*)0x24920004, 0x5010001f);
    lmac154_setTxRetry(0);
    lmac154_fptClear();
    lmac154_setFramePendingSourceMatch(true);
    lmac154_setRxStateWhenIdle(true);
    zb_timer_cfg(0);
    library_interrupt = cast(typeof(library_interrupt))lmac154_getInterruptCallback();
    irq_handler_set(irq_line, &on_interrupt);
    lmac154_registerEventCallback(0, &on_received);
    lmac154_enable1stStack();
    up = true;
    mm_active();
    configure(0);
    tune();
    take_turn();
    irq_line_enable(irq_line);
}

uint peek(uint address)
    => volatileLoad(cast(uint*)address);

void on_interrupt(uint)
{
    const causes = peek(Reg.pending);
    frame_timed = (causes & Cause.received) != 0;
    if (frame_timed)
        received_at = peek(Reg.frame_ended);
    interrupted_at = peek(Reg.clock);
    if (!frame_timed && causes & Cause.frame_failed)
        received_at = interrupted_at;

    // A send that the arbiter stops holds the shared receiver, which leaves Wi-Fi and 802.15.4 deaf until the send is reset.
    const stopped = (causes & Cause.send_stopped) != 0;
    if (stopped)
        lmac154_resetTx();
    library_interrupt();
    if (stopped)
        lmac154_enableRx();

    // The library clears every cause it finds, and with it an alarm or a finished send that came after the look above.
    if (stopped || (answering && cast(int)(peek(Reg.frame_sent) - answered_at) >= 0))
        answering = false;
    if (cast(int)(peek(Reg.clock) - alarm_at) >= 0 || (turn_over && !occupied()))
        take_turn();
}

bool occupied()
    => answering || transmitting || hearing();

bool hearing()
{
    const started = peek(Reg.frame_started);
    return cast(int)(started - received_at) > 0 && peek(Reg.clock) - started < longest_frame;
}

void take_turn()
{
    // A frame that is arriving or being sent gets some time to finish, and its interrupt then ends the turn.
    if (listening && !turn_over && occupied())
    {
        turn_over = true;
        set_alarm(grace);
        return;
    }
    version (WifiMacOwn)
    {
        if (!listening && !asked && library_used_by(LibraryUser.wifi) && wifi_pause(reservation * 16, &wifi_paused))
        {
            asked = true;
            set_alarm(patience);
            return;
        }
    }
    turn_over = answering = asked = false;
    listening = !listening || !library_used_by(LibraryUser.wifi);
    listen(listening);
    version (WifiMacOwn)
        wifi_hold(listening);
    uint length = turn;
    if (!listening)
    {
        // Turns of a fixed length would fall in step with a device that sends at regular times, and never hear it.
        random = random * 1_103_515_245 + 12_345;
        length = wifi_turn + (random >> 16) % spread;
    }
    set_alarm(length);
}

version (WifiMacOwn)
void wifi_paused()
{
    auto guard = irq_critical();
    if (up && asked)
        take_turn();
}

// The priorities of sending, receiving and listening, 4 bits each from bit 12 down. Whichever radio listens with the higher one
// keeps the receiver. The register also shows the radio's state when read, so it is always written whole.
void listen(bool on)
{
    volatileStore(cast(uint*)Reg.sharing, 0x1cb30 | on);
}

void set_alarm(uint symbols)
{
    auto alarm = cast(uint*)Reg.alarms + turn_alarm;
    const now = peek(Reg.clock);
    volatileStore(alarm, now - 1);
    volatileStore(cast(uint*)Reg.clear, Cause.turn_over);
    auto enabled = cast(uint*)Reg.enabled;
    volatileStore(enabled, volatileLoad(enabled) | Cause.turn_over);
    alarm_at = now + symbols;
    volatileStore(alarm, alarm_at);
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
        lmac154_enableRxPromiscuousMode(0, 0);
    }
    else
        lmac154_disableRxPromiscuousMode();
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
        wpan_signal_ready();
    }
}

void on_received(int status, Reception* info, uint* frame)
{
    if (status != rx_done || !frame || !info || info.error || info.length <= wpan_fcs_length || info.length > wpan_max_frame)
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
    wpan_signal_ready();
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
    wpan_signal_ready();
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

/// Called in the interrupt, with the send already set for a fixed time. On the BL808 such a send never reaches the
/// air, so this drops the time and starts it by hand.
int lmac154_writeTxAckFrame(const(ubyte)* frame, int length)
{
    if (config.promiscuous || !listening || LMAC154_SET_MPDU(frame, length) < 0)
        return -1;
    // The frame can end between this driver's look at the causes and the library's.
    if (!frame_timed)
        received_at = interrupted_at;
    // The answer leaves about 83 us after the start, and is due 192 us after the frame.
    if (peek(Reg.clock) - received_at > ack_start)
        return -1;
    while (peek(Reg.clock) - received_at < ack_start) {}
    auto send = cast(uint*)Reg.send;
    volatileStore(send, (volatileLoad(send) & ~at_set_time) | start_now);
    answering = true;
    answered_at = peek(Reg.clock);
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
int ke_state_get(ushort);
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
void lmac154_setStd2015Extra(bool);
void lmac154_enableRx();
void lmac154_disableRx();
void lmac154_resetTx();
void lmac154_setChannel(int);
int lmac154_getChannel();
void lmac154_setPanId(ushort);
void lmac154_setShortAddr(ushort);
void lmac154_setLongAddr(ubyte*);
void lmac154_enableRxPromiscuousMode(ubyte, ubyte);
void lmac154_disableRxPromiscuousMode();
int lmac154_triggerParamTx(Transmission*);
int lmac154_getRSSI();
int lmac154_getLQI();
void zb_timer_cfg(uint);
