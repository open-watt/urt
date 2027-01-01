// A simulated xHCI with one full-speed device behind it, so the driver's rings, contexts and failure paths run in a
// unittest. The device echoes its bulk OUT on its bulk IN and stalls vendor requests.
module urt.driver.xhci_sim;

version (unittest):
version (BareMetal) {} else:

import urt.driver.usb : UsbSpeed;

nothrow @nogc:


enum uint xhci_irq = 0;
enum UsbSpeed xhci_max_speed = UsbSpeed.full;
enum bool xhci_mtk = false;

struct SimFaults
{
    bool hang;          // commands get no completion
    bool wont_halt;
    bool wont_reset;
    bool wont_start;
    ubyte refuse;       // the TRB type of a command to complete with an error, once
}

__gshared SimFaults sim_faults;

size_t xhci_base()
    => cast(size_t)_regs.ptr;

bool xhci_start()
{
    _regs[] = 0;
    _num_pages = 0;
    _regs[0] = 0x20;
    _regs[0x04 / 4] = 1 << 24;
    _regs[0x14 / 4] = at_doorbell;
    _regs[0x18 / 4] = at_runtime;
    _regs[(at_op + 0x04) / 4] = 1;
    _regs[(at_op + 0x08) / 4] = 1;
    if (_plugged)
        _regs[at_portsc / 4] = ccs | csc;
    return true;
}

void xhci_stop() {}

void dma_barrier() {}

size_t dma_phys(const(void)* p)
{
    size_t low = cast(uint)cast(size_t)p >> 12;
    foreach (i; 0 .. _num_pages)
        if (cast(uint)cast(size_t)_pages[i] >> 12 == low)
        {
            _pages[i] = p;
            return cast(size_t)p;
        }
    _pages[_num_pages++] = p;
    return cast(size_t)p;
}

void xhci_write(uint* r, uint v)
{
    size_t at = cast(size_t)r - xhci_base;
    if (at == at_op)
    {
        *r = v;
        if (v & 2 && sim_faults.wont_reset)
            return;
        if (v & 2)
        {
            *r = 0;
            _regs[(at_op + 0x04) / 4] = 1;
            _regs[at_portsc / 4] = _plugged ? ccs | csc : 0;
            _eps[] = SimEp.init;
            _echo_len = 0;
        }
        else if (!(v & 1) && sim_faults.wont_halt)
            return;
        else
            _regs[(at_op + 0x04) / 4] = v & 1 && !sim_faults.wont_start ? 0 : 1;
    }
    else if (at == at_op + 0x18)
    {
        _cmd = v & ~0xFu;
        _cmd_cycle = v & 1;
    }
    else if (at == at_runtime + 0x30)
    {
        _event_at = 0;
        _event_cycle = 1;
        *r = v;
    }
    else if (at == at_portsc)
    {
        uint now = *r & ~(v & changes);
        if (v & port_reset && now & ccs)
        {
            now |= ped | prc | 1 << 10;
            *r = now;
            return post(1 << 24, 0, 1 << 24, 34);
        }
        *r = now;
    }
    else if (at == at_doorbell)
        run_commands();
    else if (at == at_doorbell + 4)
        run_endpoint(v);
    else
        *r = v;
}

void sim_finish_reset()
{
    sim_faults.wont_reset = false;
    xhci_write(cast(uint*)(xhci_base + at_op), 2);
}

void sim_plug(bool plugged)
{
    _plugged = plugged;
    _regs[at_portsc / 4] = plugged ? ccs | csc : csc;
    if (_regs[at_op / 4] & 1)
        post(1 << 24, 0, 1 << 24, 34);
}


private:

enum uint at_op = 0x20, at_portsc = 0x420, at_runtime = 0x600, at_doorbell = 0x700;
enum uint ccs = 1, ped = 2, port_reset = 1 << 4, csc = 1 << 17, prc = 1 << 21, changes = 0x7F << 17;
enum uint running = 1, halted = 2, stopped = 3;

struct SimEp
{
    uint dequeue;
    uint cycle;
}

__gshared uint[0x200] _regs;
__gshared const(void)*[64] _pages;
__gshared size_t _num_pages;
__gshared SimEp[32] _eps;
__gshared ubyte[2048] _echo;
__gshared size_t _echo_len;
__gshared uint _cmd;
__gshared uint _cmd_cycle;
__gshared uint _event_at;
__gshared uint _event_cycle;
__gshared bool _plugged;

static immutable ubyte[18] device_descriptor = [ 18, 1, 0x00, 0x02, 0xFF, 0, 0, 64, 0x09, 0x12, 0x01, 0x00, 0x00, 0x01, 0, 0, 0, 1 ];
static immutable ubyte[32] config_descriptor = [ 9, 2, 32, 0, 1, 1, 0, 0x80, 50,
                                                 9, 4, 0, 0, 2, 0xFF, 0, 0, 0,
                                                 7, 5, 0x81, 2, 64, 0, 0,
                                                 7, 5, 0x02, 2, 64, 0, 0 ];

T* virt(T)(uint phys)
{
    foreach (p; _pages[0 .. _num_pages])
        if (cast(uint)cast(size_t)p >> 12 == phys >> 12)
            return cast(T*)((cast(size_t)p & ~size_t(0xFFF)) | (phys & 0xFFF));
    assert(false, "DMA to an address the driver never mapped");
}

uint* device_context(uint dci)
{
    uint* dcbaa = virt!uint(_regs[(at_op + 0x30) / 4]);
    return virt!uint(dcbaa[2]) + dci * 8;
}

void post(uint param, uint status, uint cc_status, uint type, uint extra = 0)
{
    uint* erst = virt!uint(_regs[(at_runtime + 0x30) / 4]);
    uint* ev = virt!uint(erst[0]) + _event_at * 4;
    ev[0] = param;
    ev[1] = 0;
    ev[2] = cc_status | status;
    ev[3] = type << 10 | extra | _event_cycle;
    if (++_event_at == erst[2])
    {
        _event_at = 0;
        _event_cycle ^= 1;
    }
}

void run_commands()
{
    while (true)
    {
        uint* t = virt!uint(_cmd);
        if ((t[3] & 1) != _cmd_cycle || sim_faults.hang)
            return;
        uint at = _cmd, type = t[3] >> 10 & 0x3F;
        if (type == 6)
        {
            _cmd = t[0] & ~0xFu;
            _cmd_cycle ^= t[3] >> 1 & 1;
            continue;
        }
        _cmd += 16;
        ubyte cc = 1;
        if (sim_faults.refuse == type)
        {
            sim_faults.refuse = 0;
            cc = 5;
        }
        else
            cc = execute(type, t[0], t[3]);
        post(at, 0, cc << 24, 33, 1 << 24);
    }
}

ubyte execute(uint type, uint param, uint control)
{
    uint dci = control >> 16 & 0x1F;
    switch (type)
    {
        case 10:
            _eps[] = SimEp.init;
            return 1;
        case 11:
            open_endpoint(1, virt!uint(param) + 16);
            return 1;
        case 12:
            uint* ctl = virt!uint(param);
            foreach (i; 2 .. 32)
            {
                if (ctl[0] & 1u << i)
                {
                    _eps[i] = SimEp.init;
                    device_context(i)[0] = 0;
                }
                if (ctl[1] & 1u << i)
                    open_endpoint(i, ctl + (i + 1) * 8);
            }
            return 1;
        case 14:
            if ((device_context(dci)[0] & 7) != halted)
                return 19;
            device_context(dci)[0] = stopped;
            return 1;
        case 15:
            if ((device_context(dci)[0] & 7) != running)
                return 19;
            device_context(dci)[0] = stopped;
            post(_eps[dci].dequeue, 0, 26 << 24, 32, 1 << 24 | dci << 16);
            return 1;
        case 16:
            if ((device_context(dci)[0] & 7) != stopped)
                return 19;
            _eps[dci] = SimEp(param & ~0xFu, param & 1);
            return 1;
        default:
            return 1;
    }
}

void open_endpoint(uint dci, const(uint)* input)
{
    _eps[dci] = SimEp(input[2] & ~0xFu, input[2] & 1);
    uint* c = device_context(dci);
    c[0 .. 8] = input[0 .. 8];
    c[0] = running;
}

uint* next_trb(uint dci, out uint at)
{
    SimEp* e = &_eps[dci];
    while (e.dequeue)
    {
        uint* t = virt!uint(e.dequeue);
        if ((t[3] & 1) != e.cycle)
            return null;
        if ((t[3] >> 10 & 0x3F) != 6)
        {
            at = e.dequeue;
            return t;
        }
        e.dequeue = t[0] & ~0xFu;
        e.cycle ^= t[3] >> 1 & 1;
    }
    return null;
}

void finish(uint dci, uint at, uint cc, uint residue)
{
    post(at, residue, cc << 24, 32, 1 << 24 | dci << 16);
}

void run_endpoint(uint dci)
{
    if ((device_context(dci)[0] & 7) == stopped)
        device_context(dci)[0] = running;
    if (dci == 1)
        return run_control();
    uint at;
    while (uint* t = next_trb(dci, at))
    {
        uint length = t[2] & 0x1FFFF;
        if (dci & 1)
        {
            if (!_echo_len)
                return;
            uint n = length < _echo_len ? length : cast(uint)_echo_len;
            virt!ubyte(t[0])[0 .. n] = _echo[0 .. n];
            foreach (i; n .. _echo_len)
                _echo[i - n] = _echo[i];
            _echo_len -= n;
            _eps[dci].dequeue += 16;
            finish(dci, at, n < length ? 13 : 1, length - n);
        }
        else
        {
            _echo[_echo_len .. _echo_len + length] = virt!ubyte(t[0])[0 .. length];
            _echo_len += length;
            _eps[dci].dequeue += 16;
            finish(dci, at, 1, 0);
            run_endpoint(3);
        }
    }
}

void run_control()
{
    uint at;
    const(ubyte)[] reply;
    while (uint* t = next_trb(1, at))
    {
        uint type = t[3] >> 10 & 0x3F;
        if (type == 2)
        {
            ubyte request = cast(ubyte)(t[0] >> 8);
            if (t[0] & 0x40)
            {
                device_context(1)[0] = halted;
                return finish(1, at, 6, 0);
            }
            if (request == 6)
                reply = t[0] >> 24 == 1 ? device_descriptor[] : t[0] >> 24 == 2 ? config_descriptor[] : null;
        }
        else if (type == 3 && t[3] & 1 << 16)
        {
            uint length = t[2] & 0x1FFFF;
            uint n = length < reply.length ? length : cast(uint)reply.length;
            virt!ubyte(t[0])[0 .. n] = reply[0 .. n];
            if (n < length)
                finish(1, at, 13, length - n);
        }
        else if (type == 4)
            finish(1, at, 1, 0);
        _eps[1].dequeue += 16;
    }
}
