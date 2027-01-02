/// The BL808's 802.15.4 radio, driven by the BL618's library. It shares the analog part with Wi-Fi and Bluetooth, and an arbiter in hardware
/// decides who has it. The MAC filters frames and acknowledges them by itself.
module urt.driver.bl808_m0.wpan;

version (BL808Wpan):

import core.volatile : volatileLoad, volatileStore;
import urt.driver.bl808_m0.wifi : library_acquire, library_release, library_service, LibraryUser;
version (WifiMacOwn)
    import urt.driver.bl808_m0.wifi_radio : wifi_in_use, wifi_pause, wifi_pause_expired, wifi_resume;
import urt.driver.bl_common.identity : chip_mac_address;
import urt.driver.irq : irq_critical, irq_handler_set, irq_line_disable, irq_line_enable;
import urt.driver.wpan;
import urt.log : log_info;
import urt.mem.pagepool : Page, page_alloc, page_free;
import urt.time : get_time, MonoTime, seconds;

nothrow @nogc:

enum uint num_wpan = 1;

bool wpan_hw_open(uint port, ref const WpanConfig cfg)
{
    if (port || opened || cfg.tx_power < 0 || cfg.tx_power > max_power)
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
    failed = false;
    return true;
}

void wpan_hw_close(uint port)
{
    if (port || !opened)
        return;
    if (up)
    {
        listening = false;
        listen(false);
        report();
        irq_line_disable(irq_line);
        lmac154_disableRx();
        lmac154_disable1stStack();
    }
    version (WifiMacOwn)
    {
        asked = false;
        wifi_resume();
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
    library_service();
    if (!up)
    {
        start();
        return false;
    }

    if (get_time() - reported > 2.seconds)
        report();
    if (restart_wanted && !transmitting)
    {
        restart_wanted = false;
        ++freed;
        auto guard = irq_critical();
        irq_line_disable(irq_line);
        bring_up();
    }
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
enum uint ack_start = 6;            // 16 us symbols
enum uint start_now = 1 << 0, at_set_time = 3 << 1;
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
    uint interrupts, heard, bad, answered;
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
    bring_up();
    dump("running");
}

void bring_up()
{
    import urt.driver.irq : trial_sending;
    trial_sending = &sending;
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
    take_turn();
    irq_line_enable(irq_line);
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

__gshared uint received_at, too_late, missed;

void count_interrupt(uint irq)
{
    ++interrupts;
    const cause = peek(0x2c000030);
    // The library clears the time at which the frame ended.
    if (cause & 1 << 21)
        received_at = peek(0x2c000054);
    else if (cause & frame_failed)
        received_at = peek(0x2c000040);
    last_entry = entry;
    entry = [peek(0x2c000040), peek(0x2c000044), cause];
    foreach (i, ref n; causes)
        n += cause >> i & 1;
    if (cause & send_stopped)
    {
        abort_log[aborts++ % 8] = [peek(0x2c000040), cause, switched_at, answered_at, listening | answering << 1, peek(0x2c000180)];
        // A send that the arbiter stops keeps the analog part claimed, and Wi-Fi deaf, until it is reset.
        // It also leaves the receiver off.
        if (recover)
            lmac154_resetTx();
    }
    handler(irq);
    if (cause & send_stopped && recover)
        lmac154_enableRx();
    // The library clears every cause it finds, and with it an alarm or a finished send that came after the look above.
    if (sending && cast(int)(peek(0x2c000060) - answered_at) >= 0)
    {
        missed += !(cause & 1 << 28);
        answering = sending = false;
    }
    else if (cause & send_stopped)
        answering = sending = false;
    if (cast(int)(peek(0x2c000040) - alarm_at) >= 0)
    {
        lost_alarms += !(cause & 1 << turn_alarm);
        take_turn();
    }
    else if (turn_over && !occupied())
        take_turn();
}

enum uint send_stopped = 1 << 26 | 1 << 27 | 1u << 31;
enum uint frame_failed = 1 << 20 | 1 << 22 | 1 << 23;
enum uint longest_exchange = 300;   // 16 us symbols for a frame and its acknowledgement

// Trial: what the interrupts before an answer saw.
__gshared uint[3] entry, last_entry;    // clock in symbols, its fraction, causes
__gshared uint coincided;               // answers to frames that ended as the turn's alarm fired
__gshared bool turn_over;

bool occupied()
    => answering || transmitting || hearing();

// Trial: the radio hears Wi-Fi or 802.15.4, never both, and whichever listens with the higher priority keeps it.
enum uint turn_alarm = 5;
__gshared uint[2] turns = [312, 500];   // 16 us symbols for Wi-Fi, then 802.15.4
__gshared uint vary = 127, random = 1;
__gshared bool listening, answering;
__gshared uint repeat_alarm, extensions, extended, aborts;     // the alarm again every 32 symbols, as before
__gshared uint[6][8] abort_log;     // time, cause, last switch, last answer, listening, sharing register
__gshared uint alarm_at, lost_alarms, late_answers, answer_late, unfinished, freed;
__gshared uint free_stuck = 1;
__gshared uint margin = longest_exchange;
__gshared uint sharing = 0x1cb30, recover = 1;   // priorities of sending, receiving and listening, 4 bits each from bit 12 down
__gshared bool sending, restart_wanted;
__gshared uint switched_at, answered_at;
__gshared uint[10] answer_times;    // turn's start, answer, turn's end, frame's end, then the last two interrupts
__gshared uint[10][32] stuck_log;

/// The longest frame is 266 symbols, and the start stays readable after a frame that failed.
bool hearing()
{
    const started = peek(0x2c000050);
    return cast(int)(started - received_at) > 0 && peek(0x2c000040) - started < 280;
}

void take_turn()
{
    // The turn ends once the frame that is arriving or being sent is done, from its own interrupt.
    if (listening && repeat_alarm && extensions < 8 && occupied())
    {
        ++extensions;
        ++extended;
        set_alarm(32);
        return;
    }
    extensions = 0;
    if (listening && !repeat_alarm && !turn_over && occupied())
    {
        turn_over = true;
        ++extended;
        set_alarm(longest_exchange);
        return;
    }
    turn_over = false;
    answering = false;
    if (sending && cast(int)(peek(0x2c000040) - answered_at) > 625)
    {
        sending = false;
        ++unfinished;
        stuck_log[(unfinished - 1) % 32] = answer_times;
        abort_log[unfinished % 8] = [peek(0x2c000040), peek(0x2c0000b4), switched_at, answered_at, listening | 0x100, peek(0x20001004)];
        if (free_stuck)
        {
            restart_wanted = true;
            signal();
        }
    }
    version (WifiMacOwn)
    {
        if (!listening && turns[1] && !asked && wifi_in_use())
        {
            // Wi-Fi sends what it has and reserves the channel first. This is how long it may take.
            asked = true;
            asked_at = peek(0x2c000040);
            set_alarm(patience);
            wifi_pause((turns[1] + (repeat_alarm ? 62 : margin)) * 16, &wifi_paused);
            return;
        }
        if (asked && !listening)
        {
            ++forced;
            wifi_pause_expired();
        }
        asked = false;
        if (listening && !wifi_in_use())
        {
            set_alarm(625);
            return;
        }
    }
    switch_turn();
}

version (WifiMacOwn)
{
    __gshared bool asked;
    __gshared uint patience = 1000;
    __gshared uint asked_at, forced, waited, longest_wait;
    __gshared uint[16] wait_hist;       // about 1 ms each

    void wifi_paused()
    {
        auto guard = irq_critical();
        if (!asked || listening || !up)
            return;
        asked = false;
        const wait = peek(0x2c000040) - asked_at;
        waited += wait;
        ++wait_hist[wait / 64 < 15 ? wait / 64 : 15];
        if (wait > longest_wait)
            longest_wait = wait;
        switch_turn();
    }
}

void switch_turn()
{
    listening = !turns[0] || (turns[1] && !listening);
    switched_at = peek(0x2c000040);
    if (!listening && !answer_times[2])
        answer_times[2] = switched_at;
    listen(listening);
    uint length = turns[listening];
    if (!length)
        length = 625;
    else if (!listening)
    {
        // Turns of a fixed length would fall in step with a device that sends at regular times, and never hear it.
        random = random * 1_103_515_245 + 12_345;
        length += random >> 16 & vary;
    }
    set_alarm(length);
    version (WifiMacOwn)
        if (!listening)
            wifi_resume();
}

// The register can't be changed in place, because it also shows the radio's state when read.
void listen(bool on)
{
    volatileStore(cast(uint*)0x2c000180, sharing | on);
}

void set_alarm(uint symbols)
{
    auto alarm = cast(uint*)0x2c000064 + turn_alarm;
    const now = peek(0x2c000040);
    volatileStore(alarm, now - 1);
    volatileStore(cast(uint*)0x2c000024, 1 << turn_alarm);
    auto mask = cast(uint*)0x2c000020;
    volatileStore(mask, volatileLoad(mask) | 1 << turn_alarm);
    alarm_at = now + symbols;
    volatileStore(alarm, alarm_at);
}

void report()
{
    reported = get_time();
    log_info("wpan", "causes 19-23: ", causes[19], " ", causes[20], " ", causes[21], " ", causes[22], " ", causes[23], " 24-27: ", causes[24], " ", causes[25], " ", causes[26], " ", causes[27],
        " 28-31: ", causes[28], " ", causes[29], " ", causes[30], " ", causes[31]);
    log_info("wpan", "causes 7, 8, 9, 16: ", causes[7], " ", causes[8], " ", causes[9], " ", causes[16], " coex ", peek(0x2c000180));
    log_info("wpan", "received with status 0-4: ", statuses[0], " ", statuses[1], " ", statuses[2], " ", statuses[3], " ", statuses[4]);
    log_info("wpan", "interrupts ", interrupts, " frames ", heard, " answered ", answered, " errors ", bad, " status ", peek(0x2c00002c), " tx ", peek(0x2c0000b4), " rf ", peek(0x20001220), " arbiter ", peek(0x24920004), " ", peek(0x24920028), " phy ", peek(0x20002860), " ", peek(0x20002864));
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
/// air, so this drops the time and starts it by hand. Received frames have up to 192 us to be answered.
int lmac154_writeTxAckFrame(const(ubyte)* frame, int length)
{
    if (config.promiscuous)
        return -1;
    // Trial: a send that starts in Wi-Fi's turn can stop halfway and keep the radio for good.
    if (!listening)
    {
        ++late_answers;
        if (!answer_late)
            return -1;
    }
    if (LMAC154_SET_MPDU(frame, length) < 0)
        return -1;
    // The frame can end between this driver's look at the causes and the library's.
    if (!(entry[2] & 1 << 21))
        received_at = entry[0];
    // The frame leaves about 83 us after the start, and is due 192 us after the one it answers.
    if (peek(0x2c000040) - received_at > ack_start)
    {
        ++too_late;
        return -1;
    }
    answer_times = [switched_at, received_at + ack_start, 0, received_at, entry[0], entry[1], entry[2], last_entry[0], last_entry[1], last_entry[2]];
    coincided += received_at - (switched_at + turns[1]) + 1 < 3;
    while (peek(0x2c000040) - received_at < ack_start) {}
    auto control = cast(uint*)0x2c0000b4;
    volatileStore(control, (volatileLoad(control) & ~at_set_time) | start_now);
    ++answered;
    answering = sending = true;
    answered_at = peek(0x2c000040);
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
void lmac154_setStd2015Extra(bool);
void lmac154_enableRx();
void lmac154_disableRx();
void lmac154_resetTx();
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
