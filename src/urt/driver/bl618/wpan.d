/// The BL618's 802.15.4 radio. It shares the analog part with Wi-Fi and Bluetooth, and an arbiter in hardware
/// decides who has it. That part hears Wi-Fi or 802.15.4, never both, so while Wi-Fi is open the two take turns.
/// The MAC filters frames, and the vendor library acknowledges them from its interrupt.
module urt.driver.bl618.wpan;

version (BL618Wpan):

import core.volatile : volatileLoad, volatileStore;
import urt.driver.bl618.wifi : wifi_in_use;
import urt.driver.bl618.wifi_probe : radio_ready, share_radio, start_radio;
import urt.driver.bl618.wifi_rtos : earliest, Radio, radio_tasks_deadline, service_radio_tasks, set_wake, wake;
import urt.driver.bl_common.identity : chip_mac_address;
import urt.driver.irq : irq_critical, irq_handler_set, irq_line_disable, irq_line_enable;
import urt.driver.timer : oneshot_set, timer_cancel, TimerRequest;
import urt.driver.wpan;
import urt.log : log_error;
import urt.mem.pagepool : Page, page_alloc, page_free;
import urt.time : get_time, MonoTime, seconds;

nothrow @nogc:

enum uint num_wpan = 1;

bool wpan_hw_open(uint port, ref const WpanConfig cfg)
{
    if (port || opened || cfg.tx_power < 0 || cfg.tx_power > max_power || !start_radio())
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
        timer_cancel(turn);
        irq_line_disable(irq_line);
        listen(false);
        lmac154_disable1stStack();
    }
    opened = up = transmitting = done = false;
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
    set_wake(Radio.wpan, cb);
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
    const waiting = !service_radio_tasks();
    if (!up)
    {
        if (!radio_ready())
        {
            if (get_time() - began >= start_limit)
            {
                log_error("wpan", "radio did not start");
                failed = true;
            }
            return false;
        }
        start();
    }

    // Idle Wi-Fi turns the shared analog part off. Its library also idles for a moment to change a setting, and waking
    // it then would leave it dead, but that change is finished once its tasks have nothing left to do.
    if (waiting && ke_state_get(wifi_mac_task) == wifi_mac_idle)
        mm_active();
    servicing = true;
    scope(exit) servicing = false;
    for (; up && budget; --budget)
        if (!deliver_result() && !deliver_frame())
            break;
    return up && (done || head != tail);
}

MonoTime wpan_hw_service_deadline(uint port)
{
    if (port || !opened || failed)
        return MonoTime.init;
    const next = radio_tasks_deadline();
    return up ? next : earliest(next, began + start_limit);
}

/// Starts sharing the analog part by turns when Wi-Fi comes into use.
package void begin_turns()
{
    auto guard = irq_critical();
    if (!up || !listening || !wifi_in_use())
        return;
    turn_began = get_time().ticks;
    oneshot_set(turn, turn_began + own_turn, &take_turn);
}


private:

enum uint irq_line = 64;
enum ushort wifi_mac_task = 0;
enum int wifi_mac_idle = 0;
enum uint interrupt_causes = 0x2C00_0030;
enum uint send_stopped = 1 << 26 | 1 << 27 | 1u << 31;
enum uint symbol_clock = 0x2C00_0040, frame_started = 0x2C00_0050;  // in symbols of 16 us
enum uint longest_frame = 280, longest_ack = 50;                    // symbols, with some to spare
enum uint wifi_turn = 5000, own_turn = 8000, longest_exchange = 4800;   // us
enum uint symbol = 16;              // us
enum start_limit = 3.seconds;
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
    bool opened, up, failed, servicing;
    MonoTime began;
    WpanRxCallback received;
    WpanTxCallback completed;
    Transmission transmission;
    uint[(wpan_max_frame + 3) / 4] outgoing;

    // Shared with the interrupt.
    Slot[16] queue;
    uint head, tail, drops;
    extern(C) void function() nothrow @nogc library_interrupt;
    TimerRequest turn;
    ulong turn_began;
    uint random, received_at;
    bool listening;
    bool transmitting, done;
    int tx_status;
    ubyte[wpan_max_frame] ack;
    ubyte ack_length;
    WpanRxInfo ack_info;
}

void start()
{
    lmac154_init();
    // The acknowledgements that the MAC sends by itself never reach the air.
    lmac154_setStd2015Extra(true);
    lmac154_txParam_list = null;
    lmac154_enableCoex();
    share_radio();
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
    configure(0);
    if (config.tx_power)
        lmac154_setTxPower(config.tx_power);
    listening = true;
    tune();
    begin_turns();
    irq_line_enable(irq_line);
}

void listen(bool on)
{
    // Above Wi-Fi's listening priority, or the radio would stay with whoever had it first. The first argument starts
    // the receiver again after Wi-Fi interrupts it, which must not happen outside its turn.
    lmac154_setCoexPriority(on, 12, 11, 3, 2);
    if (on)
        lmac154_enableRx();
    else
        lmac154_disableRx();
}

void take_turn(void*)
{
    if (listening && !wifi_in_use())
        return;
    const now = get_time().ticks;
    uint length = own_turn;
    if (listening)
    {
        const busy = busy_for();
        if (busy && now - turn_began < own_turn + longest_exchange)
        {
            oneshot_set(turn, now + busy * symbol, &take_turn);
            return;
        }
        listen(false);
        // Turns of a fixed length would fall in step with a device that sends at regular times, and never hear it.
        random = random * 1_103_515_245 + 12_345;
        length = wifi_turn + (random >> 16 & 2047);
    }
    else
    {
        listen(true);
        turn_began = now;
    }
    listening = !listening;
    oneshot_set(turn, now + length, &take_turn);
}

// The most symbols that the frame now arriving, being acknowledged or being sent can still take.
uint busy_for()
{
    if (transmitting)
        return longest_frame + longest_ack;
    const clock = volatileLoad(cast(uint*)symbol_clock);
    const started = volatileLoad(cast(uint*)frame_started);
    if (clock - received_at < longest_ack)
        return longest_ack - (clock - received_at);
    return cast(int)(started - received_at) > 0 && clock - started < longest_frame ? longest_frame - (clock - started) : 0;
}

// A send that the arbiter stops holds the analog part, which leaves Wi-Fi and 802.15.4 deaf until the send is reset.
void on_interrupt(uint)
{
    const stopped = (volatileLoad(cast(uint*)interrupt_causes) & send_stopped) != 0;
    if (stopped)
        lmac154_resetTx();
    library_interrupt();
    if (stopped && listening)
        lmac154_enableRx();
    if (listening && get_time().ticks - turn_began >= own_turn)
        take_turn(null);
}

void tune()
{
    auto guard = irq_critical();
    listen(false);
    lmac154_setChannel(config.channel - wpan_min_channel);
    if (listening)
        listen(true);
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

// Whatever asked for idle has not seen it yet, so waking Wi-Fi has to wait for the service.
void __wrap_mm_hw_idle_evt()
{
    __real_mm_hw_idle_evt();
    if (up)
        wake(Radio.wpan);
}

void on_received(int status, Reception* info, uint* frame)
{
    received_at = volatileLoad(cast(uint*)symbol_clock);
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
    wake(Radio.wpan);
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
    wake(Radio.wpan);
}

/// The library asks these of the SDK.
void wl_rf_set_154_tx_power(uint power_dbm)
{
    auto rf = cast(uint*)0x20001700;
    volatileStore(rf, volatileLoad(rf) & 0xffffff | power_dbm << 26);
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
void lmac154_setStd2015Extra(bool);
void lmac154_resetTx();
void lmac154_setCoexPriority(bool, uint, uint, uint, uint);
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
int lmac154_getRSSI();
int lmac154_getLQI();
void zb_timer_cfg(uint);
