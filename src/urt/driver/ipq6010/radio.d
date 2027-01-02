// The radio firmware's services once it operates: commands and events for each radio, and the data path's messages.
module urt.driver.ipq6010.radio;

import urt.driver.ipq6010.htc;
import urt.driver.ipq6010.htt;
import urt.driver.ipq6010.pipes;
import urt.driver.ipq6010.rxdma;
import urt.driver.ipq6010.umac;
import urt.driver.ipq6010.wmi;

nothrow @nogc:

alias RadioReceive = void function(HtcEnd from, const(ubyte)[] message) nothrow @nogc;

// Call it once the firmware operates. radio_open() turns true when the radios take commands.
bool radio_start(RadioReceive receive)
{
    _receive = receive;
    _htc.start();
    _wmi = Wmi();
    _open = false;
    if (!umac_start())
        return false;
    foreach (i, ref pipe; _out)
    {
        if (!pipe.start(out_pipes[i]))
            return false;
    }
    foreach (i, ref pipe; _in)
    {
        if (!pipe.start(cast(uint)(1 + i), &received))
            return false;
    }
    return true;
}

// Handles everything the radios have sent.
void radio_service()
{
    foreach (ref pipe; _in)
        pipe.service();
}

ref const(Htc) radio_services()
    => _htc;

ref const(Wmi) radio_description()
    => _wmi;

bool radio_open()
    => _open;

// Room for a message, or null if the firmware has yet to take earlier ones. Fill it, then call radio_send().
ubyte[] radio_message(HtcEnd to)
{
    auto message = _out[to].message;
    return message.ptr ? message[htc_header .. $] : null;
}

void radio_send(HtcEnd to, size_t length)
{
    _out[to].send(_htc.finish(_out[to].message, to, length), _htc.id(to));
}


private:

static immutable ubyte[HtcEnd.none] out_pipes = [0, 4, 3, 7];

__gshared Htc _htc;
__gshared Wmi _wmi;
__gshared OutPipe[HtcEnd.none] _out;
__gshared InPipe[2] _in;
__gshared ReceiveMemory[2] _memory;
__gshared RadioReceive _receive;
__gshared bool _open;

void received(const(ubyte)[] message)
{
    const from = _htc.receive(message);
    if (from == HtcEnd.connection)
    {
        auto pipe = &_out[HtcEnd.connection];
        auto reply = pipe.message;
        if (!reply.ptr)
            return;
        if (const length = _htc.connect(message, reply))
            pipe.send(length, 0);
    }
    else if (from == HtcEnd.control && _wmi.step < WmiStep.ready)
    {
        const step = _wmi.step;
        auto contents = message;
        _wmi.receive(contents);
        if (step != _wmi.step && _wmi.step == WmiStep.described)
            radio_send(HtcEnd.control, _wmi.initialise(radio_message(HtcEnd.control)));
        if (step != _wmi.step && _wmi.step == WmiStep.ready)
            _open = open_data();
    }
    if (from > HtcEnd.connection && from != HtcEnd.none)
        _receive(from, message);
}

bool open_data()
{
    radio_send(HtcEnd.data, ask_version(radio_message(HtcEnd.data)));
    foreach (i, ref memory; _memory[0 .. _wmi.radio_count])
    {
        if (!memory.start(cast(uint)i))
            return false;
        static immutable RadioRing[2] rings = [RadioRing.refill, RadioRing.errors];
        foreach (ring; rings)
        {
            const description = memory.describe(ring);
            radio_send(HtcEnd.data, describe_ring(description, radio_message(HtcEnd.data)));
        }
    }
    return true;
}
