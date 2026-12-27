// The UART and event-link contracts, run against a backend compiled over its register model.
module tests.driver.contract;

import urt.attribute : isr_safe;
import urt.driver.event;
import urt.driver.gpio : GpioInterruptTrigger, GpioLine;
import urt.driver.uart;
import urt.mem.page : Page, page_chain_span;
import urt.mem.pagepool : page_alloc, page_free;
import urt.result : InternalResult, Result;
import urt.time : Duration, getTime, msecs, usecs;

import fixture;
import model.cpu : storms;
import urt.driver.posix.alloc : fail_after, live;

nothrow @nogc:

extern(C) void app_init_drivers()
{
}

int main()
{
    version (AmebaD)
        console_contract();
    else
    {
        uart_contract();
        event_contract();
        version (RP2) held_level_contract();
    }
    static if (is(typeof(&chip_contract)))
        chip_contract();
    assert(storms == 0, "an interrupt stayed asserted after its handler ran");
    import core.stdc.stdio : printf;
    printf("driver contract passed\n");
    return 0;
}

version (AmebaD) {}
else:

private:

__gshared uint rx_calls, tx_calls;

bool on_rx(Uart, UartCallbackContext)
{
    ++rx_calls;
    return false;
}

bool on_tx(Uart, UartCallbackContext)
{
    ++tx_calls;
    return false;
}

uint chars_in(ref const UartConfig cfg, UartRxTiming timing)
    => cast(uint)((ulong(timing.latency_us) * cfg.baud_rate + 10_000_000 - 1) / 10_000_000);

Duration timed(alias f)()
{
    immutable t0 = getTime();
    f();
    return getTime() - t0;
}

// a port that tells idle from the FIFO alone needs a character time of polls before it reports done
bool settles(ref Uart u)
{
    immutable deadline = getTime() + 50.msecs;
    while (!uart_tx_done(u))
    {
        if (getTime() >= deadline)
            return false;
    }
    return true;
}

// the bytes as a chain of pages of at most `size`, so a send walks page boundaries
Page* chain_of(const(void)[] data, size_t size = 100)
{
    const(ubyte)[] bytes = cast(const(ubyte)[])data;
    Page* head, tail;
    while (bytes.length)
    {
        immutable size_t n = bytes.length < size ? bytes.length : size;
        Page* page = page_alloc(n);
        (cast(ubyte[])page.data)[] = bytes[0 .. n];
        if (tail)
            tail.next = page;
        else
            head = page;
        tail = page;
        bytes = bytes[n .. $];
    }
    return head;
}

bool send(ref Uart u, const(void)[] data)
{
    Page* chain = chain_of(data);
    if (uart_send(u, chain))
        return true;
    free_chain(chain);
    return false;
}

uint pages_in_use()
{
    import urt.mem.pagepool : page_category_heap, page_pool_num_categories, page_pool_stats;
    uint pages = page_pool_stats(page_category_heap).pages_in_use;
    foreach (ubyte category; 0 .. cast(ubyte)page_pool_num_categories())
        pages += page_pool_stats(category).pages_in_use;
    return pages;
}

void free_chain(Page* page)
{
    while (page)
    {
        Page* next = page.next;
        page_free(page);
        page = next;
    }
}

// takes everything received into buf and frees the pages; gaps counts the bursts a quiet line ended, and gap says
// whether one ended the last
size_t read(ref Uart u, ubyte[] buf, bool* gap = null, size_t* gaps = null)
{
    size_t got;
    Page* chain = uart_rx_take(u);
    UartBurst burst;
    for (UartBursts bursts = UartBursts(chain); bursts.next(burst); )
    {
        assert(got + burst.length <= buf.length, "the read buffer holds what arrived");
        for (size_t at = 0; at < burst.length; )
        {
            const(ubyte)[] span = cast(const(ubyte)[])page_chain_span(chain, burst.offset + at, burst.length - at);
            buf[got + at .. got + at + span.length] = span[];
            at += span.length;
        }
        got += burst.length;
        if (gap)
            *gap = cast(bool)burst.end;
        if (gaps)
            *gaps += burst.end ? 1 : 0;
    }
    free_chain(chain);
    return got;
}

void uart_contract()
{
    import urt.mem.pagepool : page_pool_num_categories, page_pool_stats, page_pool_wake;

    reset();
    UartConfig cfg;
    Uart u, dup;

    UartConfig bad;
    bad.baud_rate = 0;
    assert(uart_open(u, uart_port, bad) == InternalResult.invalid_parameter, "a zero baud rate is refused");
    bad = cfg;
    foreach (m; DriveMode.polled .. DriveMode.auto_)
    {
        if (uart_drive_modes & 1 << m)
            continue;
        bad.drive_mode = m;
        assert(uart_open(u, uart_port, bad) == InternalResult.unsupported, "a drive mode the backend lacks is refused");
    }

    foreach (i; 0 .. 7)
    {
        bad = cfg;
        final switch (i)
        {
            case 0: bad.data_bits = 4; break;
            case 1: bad.parity = Parity.mark; break;
            case 2: bad.stop_bits = StopBits.half; break;
            case 3: bad.flow_control = FlowControl.software; break;
            case 4: bad.rs485.enabled = true; break;
            case 5: bad.tx_gpio = 1; break;
            case 6: bad.data_bits = 9; break;
        }
        if (!uart_config_supported(bad))
            assert(uart_open(u, uart_port, bad) == InternalResult.unsupported, "a setting the backend cannot honour is refused");
    }

    uint pool_slabs()
    {
        uint count;
        foreach (ubyte category; 0 .. cast(ubyte)page_pool_num_categories())
            count += page_pool_stats(category).slab_count;
        return count;
    }
    immutable int baseline = live - pool_slabs();
    assert(page_pool_num_categories() != 0, "the runtime starts the pool before the driver contract");
    immutable uint pages = pages_in_use();

    static if (uart_has_pin_select)
    {
        bad = cfg;
        bad.tx_gpio = 254;
        assert(!uart_open(u, uart_port, bad), "a pin the part lacks is refused, not asserted on");
        bad.tx_gpio = wrong_tx_pin;
        assert(!uart_open(u, uart_port, bad) && pin_function(wrong_tx_pin) == 0, "a pin that does not carry the signal is refused, untouched");
        bad = cfg;
        bad.tx_gpio = alt_tx_pin;
        bad.rx_gpio = alt_rx_pin;
        assert(uart_open(u, uart_port, bad), "a pin that carries the signal is taken");
        assert(pin_function(alt_tx_pin) == alt_tx_function && pin_function(alt_rx_pin) == alt_rx_function, "through the functions that carry them");
        uart_close(u);
    }

    bad = cfg;
    bad.baud_rate = 1;
    assert(!uart_open(u, uart_port, bad), "a rate no divider reaches is refused");
    foreach (rate; [ 300, 1200, 9600, 115_200, 921_600, 2_000_000, 10_000_000 ])
    {
        bad.baud_rate = rate;
        if (!uart_open(u, uart_port, bad))
            continue;
        immutable uint got = programmed_baud();
        uart_close(u);
        assert((got > rate ? got - rate : rate - got) * 100 <= rate * 3, "an accepted rate is the rate programmed");
    }
    bad.baud_rate = 115_200;
    version (BL618) select_crystal(); // The rate sweep used the reset-state 32 MHz RC clock.
    assert(uart_open(u, uart_port, bad), "115200 is reachable everywhere");
    assert(programmed_baud() > 115_200 * 97 / 100 && programmed_baud() < 115_200 * 103 / 100);
    uart_close(u);
    reset();

    assert(uart_open(u, uart_port, cfg, &on_rx, &on_tx));
    assert(uart_open(dup, uart_port, cfg) == InternalResult.already_exists, "an open port is not opened twice");
    assert(uart_open(u, other_port, cfg) == InternalResult.already_exists && u.port == uart_port, "an open handle is not opened again");

    UartRxTiming timing = uart_rx_timing(u);
    assert(timing.latency_us > 0 && timing.latency_us <= cfg.rx_latency_us, "an open port reports its RX timing");

    tx_calls = 0;
    assert(send(u, "hello"));
    run_line();
    assert(wire() == "hello" && uart_tx_queued(u) == 0 && settles(u), "sent bytes reach the line in order");
    assert(tx_calls == 1 && pages_in_use() == pages, "and the page is released, signalling room");

    wire_clear();
    tx_hold(true);
    __gshared ubyte[3000] big;
    foreach (i, ref b; big)
        b = cast(ubyte)(i * 7);
    tx_calls = 0;
    bool sent;
    immutable stall = timed!(() { sent = send(u, big[]); })();
    assert(sent && stall < 20.msecs, "a stalled line takes the whole chain, and the send does not wait for it");
    assert(uart_tx_queued(u) > 0 && uart_tx_queued(u) <= big.length, "and holds what has not reached the FIFO");
    assert(!uart_tx_done(u), "a stalled line is not done");
    tx_hold(false);
    run_line();
    assert(wire() == big[] && uart_tx_queued(u) == 0, "a released line sends the whole chain, in order, with no further call");
    assert(tx_calls == (big.length + 99) / 100 && pages_in_use() == pages, "releasing every page, each signalling room");

    // written bytes share pages, and go out ahead of what is sent after them
    wire_clear();
    tx_hold(true);
    foreach (i; 0 .. 200)
        assert(uart_write(u, big[i * 5 .. i * 5 + 5]) == 5);
    // the first write starts the idle line, which takes its page; the rest share
    assert(uart_tx_queued(u) > 0 && pages_in_use() <= pages + 1000 / 300 + 2, "short writes share pages");
    send(u, big[1000 .. 1100]);
    assert(uart_write(u, big[1100 .. 1200]) == 100);
    tx_hold(false);
    run_line();
    assert(wire() == big[0 .. 1200] && pages_in_use() == pages, "and everything goes out in the order it was given");

    ubyte[600] buf;
    // a reconfigure applies at once, and what is queued beyond the FIFO goes out under it
    wire_clear();
    tx_hold(true);
    send(u, big[0 .. 1000]);
    UartConfig slow = cfg;
    slow.baud_rate = 57_600;
    slow.rx_latency_us = 2000;
    slow.rx_gap = 50;
    assert(uart_reconfigure(u, slow), "an open port takes new settings in place");
    assert(programmed_baud() > 57_600 * 97 / 100 && programmed_baud() < 57_600 * 103 / 100, "programmed at once");
    tx_hold(false);
    run_line();
    assert(wire().length >= 500 && wire() == big[1000 - wire().length .. 1000], "and queued TX goes out after it, whatever the FIFO held");
    assert(pages_in_use() == pages);
    immutable UartRxTiming retimed = uart_rx_timing(u);
    assert(retimed.latency_us > timing.latency_us, "the new latency runs at once");
    static if (programs_rx_gap)
        assert(uart_gap_tenths(slow, rx_gap_bits()) == retimed.gap, "with the gap it reports programmed");
    immutable uint trigger = chars_in(slow, retimed);
    rx_calls = 0;
    foreach (i; 0 .. trigger - 1)
        rx(cast(ubyte)i);
    assert(rx_calls == 0, "a burst short of the reported threshold waits");
    rx(cast(ubyte)(trigger - 1));
    assert(rx_calls > 0, "and the threshold delivers it");
    size_t delivered = read(u, buf[]);
    assert(delivered + 1 >= trigger);
    immutable uint before_gap = rx_calls;
    line_idle();
    assert(rx_calls > before_gap, "a gap that ends a frame already taken is still heard");
    assert(delivered + read(u, buf[delivered .. $]) == trigger && buf[trigger - 1] == trigger - 1);

    static if (programs_rx_gap)
    {
        // the longest gap a port can be asked for
        slow.baud_rate = 9600;
        slow.rx_gap = 255;
        assert(uart_reconfigure(u, slow) && uart_gap_tenths(slow, rx_gap_bits()) == uart_rx_timing(u).gap);
        rx('t');
        immutable quiet = usecs(ulong(rx_gap_bits()) * 1_000_000 / slow.baud_rate), slack = usecs(uart_chars_us(slow, 1) / 10);
        immutable quieted = getTime();
        line_idle();
        immutable heard = getTime();
        Page* tagged = uart_rx_take(u);
        UartBurst frame;
        UartBursts frames = UartBursts(tagged);
        assert(frames.next(frame) && frame.length == 1 && frame.end);
        assert(frame.end >= quieted - quiet - slack && frame.end <= heard - quiet + slack, "a frame ended when its line went quiet");
        free_chain(tagged);
    }

    assert(uart_reconfigure(u, cfg) && uart_rx_timing(u) == timing, "a reconfigure back restores the timing");
    static if (programs_rx_gap)
        assert(uart_gap_tenths(cfg, rx_gap_bits()) == timing.gap);
    immutable uint threshold = chars_in(cfg, timing);
    rx_calls = 0;
    foreach (i; 0 .. threshold - 1)
        rx(cast(ubyte)i);
    assert(rx_calls == 0);
    rx(cast(ubyte)(threshold - 1));
    assert(rx_calls > 0, "and the threshold");
    size_t taken = read(u, buf[]);
    assert(taken + 1 >= threshold);
    line_idle();
    assert(taken + read(u, buf[taken .. $]) == threshold);
    static if (uart_has_pin_select)
    {
        UartConfig moved = cfg;
        moved.tx_gpio = alt_tx_pin;
        assert(uart_reconfigure(u, moved) == InternalResult.invalid_parameter, "pins stay as the port opened with them");
    }
    UartCounters counted = uart_counters(u);
    assert(counted.tx_bytes >= 1000 && counted.rx_bytes >= trigger + threshold, "the port counts what it moves");

    static if (shows_tx_busy)
    {
        wire_clear();
        shift_busy(true);
        send(u, "x");
        run_line();
        assert(!uart_tx_done(u), "a character still in the shifter is not done");
        shift_busy(false);
        run_line();
        assert(settles(u) && wire() == "x");
    }

    rx_calls = 0;
    rx('a');
    version (RP2)
    {
        tx_hold(true);
        assert(uart_write(u, big[0 .. 96]) == 96);
        assert(uart_tx_queued(u) > 0);
        tx_hold(false);
        run_line();
        assert(settles(u) && !rx_calls, "a TX interrupt leaves the single RX byte for the timeout");
    }
    line_idle();
    assert(rx_calls > 0, "a pause delivers what preceded it");
    bool gap;
    size_t idle_tags;
    assert(read(u, buf[], &gap, &idle_tags) == 1 && idle_tags == 1 && buf[0] == 'a' && gap, "received bytes are read, ended by the gap");

    immutable uint burst = chars_in(cfg, timing);
    rx_calls = 0;
    foreach (i; 0 .. burst)
        rx(cast(ubyte)('0' + i));
    assert(rx_calls > 0, "a continuous burst is delivered within the RX latency, without a pause");
    gap = true;
    size_t got = read(u, buf[], &gap);
    assert(got + 1 >= burst && !gap, "all of it, or all but the byte a FIFO keeps for its receive timeout, with no gap");
    line_idle();
    got += read(u, buf[got .. $], &gap);
    assert(got == burst && gap && buf[0] == '0' && buf[burst - 1] == '0' + burst - 1, "the gap ends it, with anything held, or alone");
    assert(uart_rx_take(u) is null, "once");

    foreach (i; 0 .. 3)
        rx(cast(ubyte)('p' + i));
    line_idle();
    foreach (i; 0 .. 2)
        rx(cast(ubyte)('x' + i));
    line_idle();
    Page* chain = uart_rx_take(u);
    UartBursts bursts = UartBursts(chain);
    UartBurst first, second, after;
    assert(chain && bursts.next(first) && bursts.next(second) && !bursts.next(after), "a gap splits the bursts");
    assert(first.length == 3 && first.end && cast(const(char)[])page_chain_span(chain, first.offset, 3) == "pqr");
    assert(second.length == 2 && second.end && cast(const(char)[])page_chain_span(chain, second.offset, 2) == "xy", "each ended by its own");
    assert(second.end >= first.end, "each carrying when its last byte arrived");
    free_chain(chain);

    // a gap after a take still ends the run taken, ahead of the run after it
    foreach (i; 0 .. burst)
        rx(cast(ubyte)('0' + i));
    size_t seen = read(u, buf[], &gap);
    assert(seen && !gap, "a take before the gap");
    line_idle();
    rx('x');
    line_idle();
    size_t gaps;
    immutable size_t tail_bytes = read(u, buf[], &gap, &gaps);
    assert(seen + tail_bytes == burst + 1 && gaps == 2 && gap, "and both gaps are reported after it");

    // bursts keep their gaps however many arrive between takes
    foreach (i; 0 .. 12)
    {
        rx(cast(ubyte)('A' + i));
        line_idle();
    }
    gaps = 0;
    assert(read(u, buf[], null, &gaps) == 12 && gaps == 12 && buf[11] == 'L', "every burst arrives with its gap");
    assert(uart_check_errors(u) == UartError.none, "and nothing is lost");

    // a burst longer than a page is one burst across pages, and nothing is held once it is read
    __gshared ubyte[4096] wide;
    foreach (i; 0 .. 3000)
        rx(cast(ubyte)i);
    line_idle();
    gaps = 0;
    immutable size_t kept = read(u, wide[], &gap, &gaps);
    assert(gaps == 1, "one burst, however many pages it fills");
    assert(kept == 3000 && gap && wide[0] == 0 && wide[2999] == cast(ubyte)2999, "in order and whole");
    assert(uart_check_errors(u) == UartError.none && pages_in_use() == pages, "with every page freed by the reader");

    rx_overrun();
    assert(uart_check_errors(u) & UartError.overrun, "a hardware overrun is reported");
    assert(uart_check_errors(u) == UartError.none, "once");
    rx('z');
    line_idle();
    assert(read(u, buf[]) == 1 && buf[0] == 'z', "reception continues after an overrun");

    wire_clear();
    send(u, "bye");
    run_line();
    assert(settles(u) && wire() == "bye", "the line is done once the last character is on it");
    wire_clear();
    tx_hold(true);
    send(u, "bye");
    rx('r');
    immutable closing = timed!(() => uart_close(u))();
    tx_hold(false);
    assert(!u.is_open && closing < 20.msecs && wire().length < 3, "a close drops what is queued and returns at once");
    assert(pages_in_use() == pages, "and releases every page it held");
    assert(uart_rx_timing(u) == UartRxTiming(), "a closed port reports no RX timing");
    assert(uart_reconfigure(u, cfg) == InternalResult.invalid_parameter, "and takes no reconfigure");
    assert(!send(u, "x") && uart_write(u, "x") == 0, "and takes nothing");

    cfg.parity = Parity.even;
    assert(uart_open(u, uart_port, cfg, &on_rx, &on_tx));
    assert(uart_rx_take(u) is null && uart_check_errors(u) == UartError.none, "a reopened port starts clean");
    foreach (e; [ UartError.parity, UartError.framing, UartError.noise, UartError.break_ ])
    {
        if (!(line_errors & e))
            continue;
        rx_calls = 0;
        rx(0x55, e);
        assert(rx_calls > 0, "a line error alone raises the RX event");
        assert(uart_check_errors(u) & e, "and is reported as what it was");
        static if (keeps_bad_bytes)
            read(u, buf[]);
        else
            assert(read(u, buf[]) == 0, "and its byte is not delivered");
        line_idle();
        read(u, buf[]);
    }

    tx_hold(true);
    send(u, big[0 .. 1000]);
    assert(timed!(() => uart_close(u))() < 20.msecs, "a close drops a long queue without waiting for the stalled line");
    assert(pages_in_use() == pages, "and releases every page, the ones it never sent among them");
    tx_hold(false);

    page_pool_wake();
    assert(live - pool_slabs() == baseline, "closed ports hold no memory, and every page came back");
    assert(tx_fifo_overflows() == 0, "the TX FIFO is never written while full");
}

__gshared Link a, b, c, replacement;
__gshared uint a_calls, b_calls, replacement_calls;

@isr_safe bool count(void* counter, LinkContext)
{
    ++*cast(uint*)counter;
    return false;
}

@isr_safe bool close_self(void*, LinkContext)
{
    ++a_calls;
    link_close(a);
    return false;
}

@isr_safe bool replace_peer(void*, LinkContext)
{
    ++a_calls;
    link_close(b);
    assert(link_open(replacement, 3, gpio_event(GpioLine(0, batch_pins[1]), GpioInterruptTrigger.rising), isr_task!count(&replacement_calls)));
    return false;
}

EventSource rising(uint pin) => gpio_event(GpioLine(0, pin), GpioInterruptTrigger.rising);

version (RP2)
{
    import urt.driver.gpio : GpioCallbackContext, GpioInterrupt, GpioInterruptConfig, gpio_interrupt_open,
        gpio_interrupt_close, gpio_interrupt_set_callback;

    __gshared uint level_calls;

    bool count_level(GpioInterrupt, GpioCallbackContext)
    {
        ++level_calls;
        return false;
    }

    void held_level_contract()
    {
        foreach (high; [true, false])
        {
            reset();
            uint edges;
            level_calls = 0;
            GpioInterrupt input;
            immutable pin = event_pins[0];
            auto config = GpioInterruptConfig(GpioLine(0, pin), high ? GpioInterruptTrigger.high : GpioInterruptTrigger.low);
            assert(gpio_interrupt_open(input, 0, config));
            assert(link_open(a, 0, rising(event_pins[1]), isr_task!count(&edges)));
            hold_level(pin, high);
            gpio_interrupt_set_callback(input, &count_level);
            edge(event_pins[1], true);
            assert(level_calls == 1 && edges == 1 && !storms, "a held level leaves the shared interrupt free");
            hold_level(pin, !high);
            hold_level(pin, high);
            assert(level_calls == 2, "a new assertion fires again");
            gpio_interrupt_set_callback(input, null);
            hold_level(pin, !high);
            hold_level(pin, high);
            assert(level_calls == 2 && !storms);
            gpio_interrupt_close(input);
            link_close(a);
        }
    }
}

void event_contract()
{
    reset();
    static if (!has_links)
    {
        assert(link_open(a, 0, rising(event_pins[0]), isr_task!count(&a_calls)) == InternalResult.unsupported, "a backend without links refuses them");
        return;
    }

    assert(link_open(a, 0, rising(event_pins[0]), isr_task!count(&a_calls), LinkTier.unmaskable) == InternalResult.unsupported, "nothing above the interrupt tier");
    assert(link_open(a, 0, gpio_event(GpioLine(0, event_pins[0]), GpioInterruptTrigger.high), isr_task!count(&a_calls)) == InternalResult.invalid_parameter, "a level is not an edge");

    assert(link_open(a, 0, rising(event_pins[0]), isr_task!count(&a_calls)));
    assert(input_enabled(event_pins[0]), "a linked pin samples its input");
    edge(event_pins[0], true);
    edge(event_pins[0], false);
    assert(a_calls == 1, "a rising link fires on rising edges only");

    assert(link_open(b, 0, rising(event_pins[2]), isr_task!count(&b_calls)) == InternalResult.already_exists, "a slot holds one link");
    assert(!link_open(b, 1, rising(event_pins[0]), isr_task!count(&b_calls)), "a pin feeds one link");
    static if (event_pins_share_line)
        assert(!link_open(b, 1, rising(event_pins[1]), isr_task!count(&b_calls)), "as does a shared interrupt line");

    assert(link_open(c, 2, gpio_event(GpioLine(0, event_pins[2]), GpioInterruptTrigger.change), gpio_task(GpioLine(0, output_pin), true)));
    edge(event_pins[2], false);
    assert(pin_level(output_pin), "a GPIO task drives its pin");
    link_close(c);

    link_close(a);
    edge(event_pins[0], true);
    assert(a_calls == 1, "a closed link does not fire");

    a_calls = 0;
    assert(link_open(a, 0, rising(event_pins[0]), Task(TaskKind.isr, 0, 0, &close_self, null)));
    edge(event_pins[0], true);
    edge(event_pins[0], true);
    assert(a_calls == 1 && !a.is_open, "a callback may close its own link");

    a = Link();
    a_calls = b_calls = 0;
    assert(link_open(a, 0, rising(batch_pins[0]), Task(TaskKind.isr, 0, 0, &replace_peer, null)));
    assert(link_open(b, 1, rising(batch_pins[1]), isr_task!count(&b_calls)));
    edges_together(batch_pins[0], batch_pins[1]);
    assert(a_calls == 1 && b_calls == 0 && replacement_calls == 0, "an edge taken before a replacement opened does not reach it");
    edge(batch_pins[1], true);
    assert(replacement_calls == 1, "the replacement takes the next edge");

    link_close(a);
    link_close(b);
    link_close(replacement);
}
