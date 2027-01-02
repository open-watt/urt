/// The BK7239N's 802.15.4 radio. Its MAC filters frames, acknowledges them and waits for acknowledgements by itself. The
/// analog part is the one Wi-Fi and Bluetooth use, whose start calibrates it. Bluetooth borrows
/// it for each of its events, and Wi-Fi whenever it is awake.
module urt.driver.bk7258.wpan;

version (BK7239N)
    enum uint num_wpan = 1;
else
    enum uint num_wpan = 0;

static if (num_wpan == 0)
{
    package bool wpan_active() pure nothrow @nogc => false;
    package void bluetooth_stopped() nothrow @nogc {}
    package void wifi_uses_radio(bool) nothrow @nogc {}
    package void wifi_may_sleep(bool) nothrow @nogc {}
    package bool wifi_sleep_unsettled() pure nothrow @nogc => false;
}
else:

import core.volatile : volatileLoad, volatileStore;
import urt.driver.bk7258 : sys_read, sys_write, SysReg;
import urt.driver.bk7258.wake : Radio, set_wake, wake_radios;
import urt.driver.bk7258.wifi : radio_failed, radio_started, start_radio;
import urt.driver.bk7258.wlan_link : interfaces;
import urt.driver.irq : irq_critical, irq_handler_set, irq_line_enable;
import urt.driver.vendor_tasks : service_tasks, tasks_due;
import urt.driver.wifi : WifiVif;
import urt.driver.wpan;
import urt.log : log_error, log_info;
import urt.mem.pagepool : Page, page_alloc, page_free;
import urt.time : MonoTime;

nothrow @nogc:

bool wpan_hw_open(uint port, ref const WpanConfig cfg)
{
    if (port || opened || !start_radio())
        return false;
    clear_queues();
    headroom = cfg.rx_headroom;
    foreach (ref slot; queue)
    {
        slot.page = new_page();
        if (!slot.page)
        {
            clear_queues();
            return false;
        }
    }
    config = cfg;
    if (config.extended_address == typeof(config.extended_address).init)
        wpan_hw_get_hardware_address(port, config.extended_address);
    opened = true;
    signal();
    return true;
}

void wpan_hw_close(uint port)
{
    if (port || !opened)
        return;
    if (up)
    {
        auto guard = irq_critical();
        up = false;
        write(Reg.interrupts_on, 0);
        command(Command.receive_stop);
        command(Command.energy_stop);
        write(Reg.interrupts, read(Reg.interrupts));
        rf_for_others();
        __real_rf_module_vote_ctrl(0, 1 << 7);
    }
    opened = false;
    received = null;
    completed = null;
    clear_queues();
    // Bluetooth may use more of the radio now, and tasks that this radio was running are up to the others.
    wake_radios();
}

bool wpan_hw_set_channel(uint port, ubyte channel)
{
    if (port || !opened)
        return false;
    auto guard = irq_critical();
    config.channel = channel;
    if (up)
    {
        retune = true;
        if (!transmitting && !borrowers)
            stop_then(Step.listen);
    }
    return true;
}

ubyte wpan_hw_get_channel(uint port)
    => port || !opened ? 0 : config.channel;

/// The library's calibration sets the power for each channel.
bool wpan_hw_set_tx_power(uint port, byte)
    => false;

bool wpan_hw_set_promiscuous(uint port, bool enable)
{
    if (port || !opened)
        return false;
    config.promiscuous = enable;
    apply_filter();
    return true;
}

bool wpan_hw_set_pan_id(uint port, ushort pan_id)
{
    if (port || !opened)
        return false;
    config.pan_id = pan_id;
    apply_filter();
    return true;
}

bool wpan_hw_set_short_address(uint port, ushort address)
{
    if (port || !opened)
        return false;
    config.short_address = address;
    apply_filter();
    return true;
}

bool wpan_hw_set_extended_address(uint port, ref const ubyte[8] address)
{
    if (port || !opened)
        return false;
    config.extended_address = address;
    apply_filter();
    return true;
}

/// Made from the chip's one MAC address.
bool wpan_hw_get_hardware_address(uint port, ref ubyte[8] address)
{
    if (port)
        return false;
    ubyte[6] mac;
    bk_get_mac(mac.ptr, 1);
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
    if (port || !opened)
        return false;
    // Frames carry addresses in the opposite order.
    ulong value = 0;
    foreach (b; address)
        value = value << 8 | b;
    auto guard = irq_critical();
    Sleeper* free;
    foreach (ref s; sleepers)
    {
        if (s.length == address.length && s.address == value)
        {
            if (!pending)
                s.length = 0;
            return true;
        }
        if (!s.length)
            free = &s;
    }
    if (!pending)
        return true;
    if (!free)
        return false;
    *free = Sleeper(value, cast(ubyte)address.length);
    if (!answers_sleepers)
    {
        answers_sleepers = true;
        choose_acknowledger();
    }
    return true;
}

bool wpan_hw_tx(uint port, const(ubyte)[] frame, bool cca)
{
    if (port || !opened || failed || transmitting || done || !frame.length || frame.length > wpan_max_frame - wpan_fcs_length)
        return false;

    outgoing[0 .. frame.length] = frame[];
    outgoing_length = cast(ubyte)frame.length;
    check_air = cca;

    auto guard = irq_critical();
    transmitting = true;
    if (up && !borrowers)
        send();
    return true;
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
    set_wake(Radio.wpan, &wake_start);
    signal();
}

uint wpan_hw_take_rx_drops(uint port)
{
    if (port || !opened)
        return 0;
    auto guard = irq_critical();
    immutable n = drops;
    drops = 0;
    return n;
}

bool wpan_hw_service(uint port, size_t budget)
{
    if (port || !opened || servicing)
        return false;
    if (!up)
    {
        if (failed)
            return false;
        const ran = service_tasks();
        if (radio_failed)
        {
            failed = true;
            log_error("wpan", "the radio did not start");
            return false;
        }
        if (!radio_started)
            return ran;
        let_wifi_sleep();
        start();
        if (up)
            wake_radios();      // Bluetooth leaves it time from now on
        return up || ran;
    }

    servicing = true;
    scope(exit) servicing = false;
    immutable mine = session;
    for (; budget && mine == session; --budget)
        if (!deliver_result() && !deliver_frame())
            break;
    return opened && (done || head != tail);
}

/// Only its start needs the vendor's tasks.
MonoTime wpan_hw_service_deadline(uint port)
    => !port && opened && !up && !failed ? tasks_due() : MonoTime.init;

/// Whether the radio is in use, so that others should leave it time.
package bool wpan_active() => up;

/// It may stop in the middle of an event, whose end then never comes.
package void bluetooth_stopped()
{
    auto guard = irq_critical();
    if (borrowers & Borrower.bluetooth)
        __wrap_ble_release_rf_by_isr();
}

/// Around everything that Wi-Fi does with the radio. Its library also wakes up without any of that.
package void wifi_uses_radio(bool on)
{
    auto guard = irq_critical();
    if (on)
        ++wifi_users;
    else
        --wifi_users;
    if (!wifi_users)
        take_back(Borrower.wifi);
    else if (wifi_awake)
        lend(Borrower.wifi);
}

/// Whether the station has a network that keeps its frames while it sleeps, and an address there. May be repeated.
package void wifi_may_sleep(bool allow)
{
    wifi_settled = allow;
    if (!allow)
    {
        wifi_sleeps = false;
        if (ps_cmd_get())
            bmsg_ps_sender(PowerSave.disable);
    }
    let_wifi_sleep();
}

/// Whether wifi_may_sleep has to be repeated, because the library has not yet accepted that it may sleep.
package bool wifi_sleep_unsettled()
    => opened && wifi_settled && radio_started && !(wifi_sleeps && ps_cmd_get());


private:

enum uint base = 0x4c00_0000, irq_line = 48;
enum uint power_domain = 14, clock = 1 << 28;
enum ubyte cca_threshold = cast(ubyte)-70;      // dBm
enum uint energy_busy = 1 << 8;
enum ubyte fcf_ack = 2, fcf_ack_request = 1 << 5;

enum Reg : uint
{
    command = 0x000,
    energy_threshold = 0x014,
    energy = 0x018,
    energy_time_low = 0x01c,        // in symbols
    energy_time_high = 0x020,
    interrupts = 0x060,             // a one clears it
    channel = 0x188,                // MHz above 2400, with bit 7 to apply it
    interrupts_on = 0x1d4,
    power = 0x2ac,
    pan_id = 0x3c0,
    short_address = 0x3c4,
    extended_address = 0x3c8,       // four halfwords
    receive_fifo = 0x4f8,
    transmit_fifo = 0x500,
    control = 0xa10,
    abort_reason = 0x1204,
    state = 0x1220,
}

// Who has the analog part.
enum Borrower : ubyte
{
    bluetooth = 1,
    wifi = 2,
}

enum Command : ushort
{
    transmit = 0x40,
    transmit_stop = 0x41,
    receive = 0x42,
    receive_stop = 0x43,
    energy_start = 0x44,
    energy_stop = 0x45,
    timer_stop = 0x4d,
}

enum Event : uint
{
    transmitted = 1 << 0,
    received = 1 << 1,
    ack_sent = 1 << 2,
    ack_received = 1 << 3,
    receive_aborted = 1 << 4,
    transmit_aborted = 1 << 5,     // aborts the data frame or the software ACK in flight
    energy_measured = 1 << 6,
    timer = 1 << 8,                // terminal only during an ACK wait
}

enum Control : uint
{
    auto_ack = 1 << 0,
    append_rssi = 1 << 4,
    promiscuous = 1 << 7,
    always = 0x30a,                 // as the vendor sets it
}

enum Step : ubyte
{
    none,
    listen,
    measure,
    send,
}

struct Sleeper
{
    ulong address;
    ubyte length;       // 0 when free
}

struct Slot
{
    Page* page;
    WpanRxInfo info;
}

enum PowerSave : ubyte
{
    enable,
    disable,
}

enum RfConfig : ushort
{
    wifi_pll = 0x101,
    bluetooth_pll = 0x102,
}

__gshared
{
    WpanConfig config;
    bool opened, up, failed, servicing, wifi_settled, wifi_sleeps;
    ushort headroom;
    uint session;
    WpanRxCallback received;
    WpanTxCallback completed;
    WpanReadyCallback ready;

    // Shared with the interrupt.
    Slot[16] queue;
    uint head, tail, drops;
    Step next;                      // once the receiver has stopped
    bool transmitting, checking, waiting, check_air, retune, done, rf_is_ours;
    bool acknowledging, replying, lost_ack;
    ubyte borrowers, tuned_channel;
    bool wifi_awake = true;
    uint wifi_users;
    ushort others_config;
    Sleeper[40] sleepers;
    bool answers_sleepers;          // so the driver makes the acknowledgements
    ubyte[wpan_max_frame] outgoing;
    ubyte outgoing_length;
    WpanTxError result;
    ubyte[wpan_max_frame] ack;
    uint ack_length;
    WpanRxInfo ack_info;
}

extern(C) int bk_get_mac(ubyte* mac, uint kind);
extern(C) void lw_mac_hw_reset();
extern(C) void thread_cal_on_802154_channel_set(uint channel);
extern(C) uint thread_cal_get_thread_ll_txpwr_ctrl_idx();
extern(C) void rfconfig_enter_thread_mode();
extern(C) void rfconfig_exit_thread_mode();
extern(C) ushort rwnx_cal_set_rfconfig(ushort config);       // returns the previous one
extern(C) int __real_rwnx_cal_set_rfconfig_WIFIPLL();
extern(C) int __real_rwnx_cal_set_rfconfig_BTPLL();
extern(C) void sys_hal_rf_ctrl(ubyte source);
extern(C) void __real_rf_module_vote_ctrl(ubyte open, uint user);
extern(C) void bmsg_ps_sender(ubyte what);
extern(C) ubyte ps_cmd_get();
extern(C) int rw_msg_dhcp_done_ind(ubyte vif);
extern(C) void rfconfig_rf_switch_to_bt();
extern(C) void rfconfig_rf_switch_to_thread();
extern(C) void __real_ble_request_rf_by_isr();
extern(C) void __real_ble_release_rf_by_isr();

uint read(uint reg) => volatileLoad(cast(ushort*)(base + reg));
void write(uint reg, uint value) => volatileStore(cast(ushort*)(base + reg), cast(ushort)value);
void command(Command c) => write(Reg.command, c);

// Bluetooth's controller calls these around each of its events, from its interrupt.
extern(C) void __wrap_ble_request_rf_by_isr()
{
    lend(Borrower.bluetooth);
    __real_ble_request_rf_by_isr();
}

extern(C) void __wrap_ble_release_rf_by_isr()
{
    __real_ble_release_rf_by_isr();
    take_back(Borrower.bluetooth);
}

// Wi-Fi calls this when it wakes and when it falls asleep.
extern(C) void __wrap_rf_module_vote_ctrl(ubyte open, uint user)
{
    enum uint wifi = 1 << 0;
    if (user == wifi && open)
    {
        wifi_awake = true;
        if (wifi_users)
            lend(Borrower.wifi);
    }
    __real_rf_module_vote_ctrl(open, user);
    if (user == wifi && !open)
    {
        wifi_awake = false;
        take_back(Borrower.wifi);
    }
}

// Wi-Fi's library picks a PLL whenever it likes. While the radio is ours, that has to wait until it gets the radio.
extern(C) int __wrap_rwnx_cal_set_rfconfig_WIFIPLL()
{
    auto guard = irq_critical();
    return rf_is_ours ? defer_config(RfConfig.wifi_pll) : __real_rwnx_cal_set_rfconfig_WIFIPLL();
}

extern(C) int __wrap_rwnx_cal_set_rfconfig_BTPLL()
{
    auto guard = irq_critical();
    return rf_is_ours ? defer_config(RfConfig.bluetooth_pll) : __real_rwnx_cal_set_rfconfig_BTPLL();
}

int defer_config(ushort config)
{
    immutable previous = others_config;
    others_config = config;
    return previous;
}

void lend(Borrower to)
{
    auto guard = irq_critical();
    if (up)
    {
        if (!borrowers)
        {
            interrupt(irq_line);
            command(Command.transmit_stop);
            command(Command.energy_stop);
            command(Command.receive_stop);
            if (replying)
                publish_frame(false);
            checking = waiting = lost_ack = false;
            next = Step.none;
        }
        if (to == Borrower.wifi)
            rf_for_others();
        else if (!borrowers)
            rfconfig_rf_switch_to_bt();
    }
    borrowers |= to;
}

void take_back(Borrower from)
{
    auto guard = irq_critical();
    if (!(borrowers & from))
        return;
    borrowers &= ~from;
    if (borrowers)
        return;
    if (!up)
    {
        signal();       // it may be waiting to start
        return;
    }
    if (rf_is_ours)
        rfconfig_rf_switch_to_thread();
    else
    {
        rf_for_us();
        retune = true;
    }
    write(Reg.interrupts, read(Reg.interrupts));
    if (transmitting)
        send();
    else
        listen();
}

// An idle station then only wakes for beacons and its own traffic. An access point never sleeps.
void let_wifi_sleep()
{
    if (!opened || !wifi_settled || !radio_started)
        return;
    // An earlier request to stay awake may still be waiting, so this can take another call.
    if (!ps_cmd_get())
        bmsg_ps_sender(PowerSave.enable);
    // Logging in to a network holds the radio awake, and this message is the library's only way to let go of it. Frames
    // still pass after it, so DHCP can finish later.
    if (!wifi_sleeps)
        wifi_sleeps = rw_msg_dhcp_done_ind(interfaces[WifiVif.sta].vif) == 0;
}

void start()
{
    {
        // Bluetooth could otherwise begin an event halfway through, and leave its settings behind.
        auto guard = irq_critical();
        if (borrowers)
            return;
        sys_write(SysReg.power, sys_read(SysReg.power) & ~(1u << power_domain));
        sys_write(SysReg.clock_enable, sys_read(SysReg.clock_enable) | clock);
        sys_write(SysReg.irq_enable + 1, sys_read(SysReg.irq_enable + 1) | 1 << irq_line - 32);
        lw_mac_hw_reset();
        command(Command.receive_stop);
        write(Reg.interrupts, 0xffff);
        write(Reg.interrupts_on, 0x1ff);
        __real_rf_module_vote_ctrl(1, 1 << 7);
        rf_for_us();
        tune();
        apply_filter();
        irq_handler_set(irq_line, &interrupt);
        irq_line_enable(irq_line);
        up = true;
        if (transmitting)
            send();
        else
            command(Command.receive);
    }
    log_info("wpan", "listening on channel ", config.channel);
}

void rf_for_us()
{
    enum ubyte thread = 3;
    enum ushort thread_config = 0x801;      // on Wi-Fi's PLL
    sys_hal_rf_ctrl(thread);
    rfconfig_enter_thread_mode();
    immutable previous = rwnx_cal_set_rfconfig(thread_config);
    // It returns the new one if both use the same PLL.
    others_config = previous == thread_config ? RfConfig.wifi_pll : previous;
    rf_is_ours = true;
}

void rf_for_others()
{
    enum ubyte automatic = 0;
    if (!rf_is_ours)
        return;
    rfconfig_exit_thread_mode();
    rwnx_cal_set_rfconfig(others_config);
    sys_hal_rf_ctrl(automatic);
    rf_is_ours = false;
}

void send()
{
    stop_then(check_air ? Step.measure : Step.send);
}

void fill_fifo(const(ubyte)[] frame)
{
    // It takes the frame in halfwords, after its length. The read empties it.
    read(Reg.transmit_fifo);
    for (size_t i = 0; i <= frame.length; i += 2)
    {
        immutable uint low = i ? frame[i - 1] : cast(uint)(frame.length + wpan_fcs_length);
        write(Reg.transmit_fifo, low | (i < frame.length ? frame[i] << 8 : 0));
    }
}

// The receiver may first have a frame or an acknowledgement to finish, whose interrupt then takes the step.
void stop_then(Step step)
{
    enum uint receiver = 0xf00;
    next = step;
    command(Command.receive_stop);
    if (!replying && !(read(Reg.state) & receiver))
        proceed();
}

void proceed()
{
    immutable step = next;
    next = Step.none;
    if (retune && (step == Step.measure || step == Step.send))
        tune();
    if (step == Step.measure)
    {
        checking = true;
        write(Reg.energy_threshold, cca_threshold);
        write(Reg.energy_time_low, 8);
        write(Reg.energy_time_high, 0);
        command(Command.energy_start);
    }
    else if (step == Step.send)
        transmit();
    else if (!transmitting)
        listen();
}

void listen()
{
    if (retune)
        tune();
    command(Command.receive);
}

void tune()
{
    retune = false;
    write(Reg.channel, 5 * (config.channel - 10) | 0x80);
    thread_cal_on_802154_channel_set(config.channel);
    tuned_channel = config.channel;
}

void apply_filter()
{
    if (!up && !radio_started)
        return;
    write(Reg.pan_id, config.pan_id);
    write(Reg.short_address, config.short_address);
    foreach (uint i; 0 .. 4)
        write(Reg.extended_address + i * 4, config.extended_address[7 - i * 2] | config.extended_address[6 - i * 2] << 8);
    choose_acknowledger();
}

// The MAC's own acknowledgements tell every neighbour that a frame waits, which keeps sleeping ones awake.
void choose_acknowledger()
{
    if (!up && !radio_started)
        return;
    write(Reg.control, (read(Reg.control) & ~(Control.promiscuous | Control.auto_ack)) | Control.always | Control.append_rssi |
        (config.promiscuous ? Control.promiscuous : answers_sleepers ? 0 : Control.auto_ack));
}

void acknowledge(ubyte sequence, bool pending)
{
    enum ubyte fcf_pending = 1 << 4;
    immutable ubyte[3] reply = [cast(ubyte)(fcf_ack | (pending ? fcf_pending : 0)), 0, sequence];
    acknowledging = true;
    fill_fifo(reply);
    command(Command.transmit);
}

bool sender_sleeps(const(ubyte)[] frame)
{
    static uint size(uint mode) => mode == 2 ? 2 : mode == 3 ? 8 : 0;
    immutable to = size(frame[1] >> 2 & 3), from = size(frame[1] >> 6);
    immutable same_pan = (frame[0] & 1 << 6) != 0;
    immutable at = 3 + (to ? 2 + to : 0) + (same_pan ? 0 : 2);
    if (!from || frame.length < at + from)
        return false;
    ulong address = 0;
    foreach_reverse (b; frame[at .. at + from])
        address = address << 8 | b;
    foreach (ref s; sleepers)
        if (s.length == from && s.address == address)
            return true;
    return false;
}

// Publish only after the MAC has confirmed the ACK or abandoned it.
void publish_frame(bool sent)
{
    if (!sent)
        queue[head % $].info.ack_pending = false;
    replying = acknowledging = false;
    ++head;
    signal();
}

void acknowledged(bool sent)
{
    publish_frame(sent);
    if (lost_ack)
        finish(WpanTxError.no_ack);
    else
        proceed();
}

void transmit()
{
    write(Reg.power, (read(Reg.power) & 0xff00) | thread_cal_get_thread_ll_txpwr_ctrl_idx());
    waiting = (outgoing[0] & fcf_ack_request) != 0;
    fill_fifo(outgoing[0 .. outgoing_length]);
    command(Command.transmit);
}

void interrupt(uint)
{
    immutable events = read(Reg.interrupts);
    write(Reg.interrupts, events);
    if (borrowers)
        return;

    // A software ACK uses the transmitter too. Its completion must not
    // complete a data frame queued while the receiver was busy.
    immutable was_waiting = waiting;
    if (events & Event.transmitted)
        read(Reg.transmit_fifo);
    if (events & Event.transmit_aborted)
    {
        if (replying)
            acknowledged(false);
        else if (transmitting && !checking && next == Step.none)
            finish(WpanTxError.aborted);
    }
    else if (events & Event.transmitted)
    {
        if (acknowledging)
            acknowledged(true);
        else if (transmitting && !checking && !waiting && next == Step.none)
            finish(WpanTxError.none);
    }
    if (events & Event.ack_received && was_waiting && waiting)
        take_ack();
    else if (events & (Event.received | Event.ack_received))
        take_frame();
    if (events & Event.ack_sent && replying && !acknowledging)
        acknowledged(true);
    // A matching ACK in the same snapshot wins over the timer.
    if (events & Event.timer && was_waiting && waiting)
        finish(WpanTxError.no_ack);
    if (events & Event.receive_aborted)
    {
        immutable reason = read(Reg.abort_reason) & 15;
        if (replying)
            acknowledged(false);
        else
            aborted(reason);
    }
    if (events & Event.energy_measured && checking)
    {
        checking = false;
        if (read(Reg.energy) & energy_busy)
            finish(WpanTxError.cca_busy);
        else
            transmit();
    }
}

void finish(WpanTxError error)
{
    transmitting = waiting = lost_ack = false;
    result = error;
    if (error)
        ack_length = 0;
    done = true;
    listen();
    signal();
}

void aborted(uint reason)
{
    enum uint stopped = 7;
    if (lost_ack || waiting && reason && reason != 6 && reason != stopped)
        finish(WpanTxError.no_ack);
    else if (next || !transmitting)
    {
        if (reason > 1 && reason != stopped)
            command(Command.receive_stop);
        proceed();
    }
}

// Each frame comes with its length first, then its bytes without the checksum, then its strength.
uint take(ubyte[] to, out byte rssi)
{
    immutable first = read(Reg.receive_fifo);
    uint length = first & 0x7f;
    if (length < 3)
        return 0;
    length -= 2;
    ubyte[wpan_max_frame + 1] spare = void;
    if (to.length < length)
        to = spare[];
    to[0] = cast(ubyte)(first >> 8);
    for (uint i = 1; i < length; i += 2)
    {
        immutable value = read(Reg.receive_fifo);
        to[i] = cast(ubyte)value;
        if (i + 1 < length)
            to[i + 1] = cast(ubyte)(value >> 8);
    }
    rssi = cast(byte)read(Reg.receive_fifo);
    return length;
}

void take_frame()
{
    // Any other frame ends the wait for an acknowledgement.
    immutable was_waiting = waiting;
    waiting = false;
    immutable full = head - tail == queue.length;
    auto slot = &queue[head % $];
    auto page = full ? null : slot.page;
    ubyte[1] none;
    if (page)
        page.length = wpan_max_frame - wpan_fcs_length;
    byte rssi;
    immutable length = take(page ? cast(ubyte[])page.data : none[], rssi);
    const frame = page ? (cast(ubyte[])page.data)[0 .. length] : null;
    if (!page)
        ++drops;
    else if (length && (config.promiscuous || (frame[0] & 7) != fcf_ack))
    {
        page.length = cast(ushort)length;
        slot.info = info(rssi);
        if (!config.promiscuous && length > 2 && (frame[0] & fcf_ack_request))
        {
            // Software can only reply to frames using the legacy ACK format.
            if (!answers_sleepers || (frame[1] >> 4 & 3) < 2)
            {
                lost_ack = was_waiting;
                replying = true;
                slot.info.ack_pending = !answers_sleepers || sender_sleeps(frame);
                if (answers_sleepers)
                    acknowledge(frame[2], slot.info.ack_pending);
                return;
            }
        }
        publish_frame(false);
    }
    if (was_waiting)
        finish(WpanTxError.no_ack);
    else
        proceed();
}

void take_ack()
{
    byte rssi;
    immutable length = take(ack[], rssi);
    immutable good = length >= 3 && (ack[0] & 7) == fcf_ack && ack[2] == outgoing[2];
    ack_length = length;
    ack_info = info(rssi);
    finish(good ? WpanTxError.none : WpanTxError.invalid_ack);
}

WpanRxInfo info(byte rssi)
{
    immutable quality = (rssi + 94) * 4;
    return WpanRxInfo(rssi, cast(ubyte)(quality < 0 ? 0 : quality > 255 ? 255 : quality), tuned_channel);
}

bool deliver_result()
{
    if (!done)
        return false;
    immutable error = result;
    immutable length = ack_length;
    ubyte[wpan_max_frame] copy = ack;
    const about = ack_info;
    ack_length = 0;
    ack_info = WpanRxInfo.init;
    done = false;       // the callback may send the next frame
    if (completed)
        completed(Wpan(0), error, copy[0 .. length], about);
    return true;
}

bool deliver_frame()
{
    if (tail == head)
        return false;
    auto slot = &queue[tail % $];
    auto page = received ? slot.page : null;
    const about = slot.info;
    if (page)
    {
        auto next = new_page();
        if (next)
            slot.page = next;
        else
        {
            page = null;
            ++drops;
        }
    }
    {
        auto guard = irq_critical();
        ++tail;
    }
    if (page)
        received(Wpan(0), page, about);
    return true;
}

Page* new_page()
    => page_alloc(wpan_max_frame - wpan_fcs_length, 8, headroom);

void clear_queues()
{
    foreach (ref slot; queue)
    {
        if (slot.page)
            page_free(slot.page);
        slot.page = null;
    }
    head = tail = drops = ack_length = 0;
    transmitting = checking = waiting = acknowledging = replying = lost_ack = retune = done = failed = false;
    sleepers[] = Sleeper.init;
    answers_sleepers = false;
    next = Step.none;
    ++session;
}

void signal()
{
    if (ready)
        ready();
}

void wake_start()
{
    if (opened && !up)
        signal();
}
