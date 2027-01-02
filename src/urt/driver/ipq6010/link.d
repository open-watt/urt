// Talks to the radio firmware's control service once its processor runs.
module urt.driver.ipq6010.link;

import urt.driver.ipq6010.glink;
import urt.driver.ipq6010.qrtr;
import urt.driver.ipq6010.smem;
import urt.driver.ipq6010.wcss;
import urt.driver.ipq6010.wlfw;

import core.volatile : volatileLoad, volatileStore;

nothrow @nogc:

ref const(Wlfw) radio_firmware()
    => _firmware;

bool link_failed()
    => _link.failed;

bool link_open()
    => _link.open;

// Call it when the processor runs, after each interrupt from it, and while a message waits for room.
void link_service()
{
    if (wcss_state() != WcssState.running)
        return;
    if (!_started)
    {
        if (!start())
            return;
        _started = true;
    }
    volatileStore(&_pending, ubyte(0));
    if (!_link.has_incoming)
        _link.set_incoming(radio_partition().find(ring_in));
    _link.service();
    if (_waiting && _link.send(_message[0 .. _waiting]))
        _waiting = 0;
}

// Hands over the board's data once the firmware has said which board it found.
bool radio_load(const(ubyte)[] board_data, const(ubyte)[] calibration)
{
    if (_firmware.step != WlfwStep.identified || board_data.length > board_data_max || calibration.length > calibration_max)
        return false;
    (cast(ubyte*)board_data_address)[0 .. board_data.length] = board_data[];
    (cast(ubyte*)calibration_address)[0 .. calibration.length] = calibration[];
    request(_firmware.load(cast(uint)board_data.length, cast(uint)calibration.length, _message[header_length .. $]));
    return true;
}

// Call it once the processor is off.
void link_stop()
{
    _started = false;
    _waiting = 0;
    _firmware = Wlfw();
    _service = Address();
}

bool link_pending()
    => volatileLoad(&_pending) != 0;


private:

enum ushort marks_item = 478, ring_out = 479, ring_in = 480;
enum uint ring_size = 0x4000;
enum uint link_bell = 8;
enum uint link_line = 32 + 321;

__gshared Glink _link;
__gshared Wlfw _firmware;
__gshared Address _service;
__gshared bool _started;
__gshared ubyte _pending;

// One request at a time: the next follows from the reply to the last.
__gshared size_t _waiting;
__gshared ubyte[header_length + wlfw_request_max + 3] _message;

bool start()
{
    import urt.driver.irq : irq_handler_set, irq_line_enable;
    import urt.driver.qualcomm.qgic2 : irq_set_edge;

    auto marks = allocate_shared(marks_item, 32);
    auto outgoing = allocate_shared(ring_out, ring_size);
    if (!marks.ptr || !outgoing.ptr)
        return false;
    irq_handler_set(link_line, (uint) { volatileStore(&_pending, ubyte(1)); });
    irq_set_edge(link_line);
    irq_line_enable(link_line);
    _link.start(marks, outgoing, () { ring_bell(link_bell); }, &received);
    return true;
}

void received(const(ubyte)[] message)
{
    Packet packet;
    if (!parse_packet(message, packet))
        return;
    if (packet.confirm)
    {
        ubyte[header_length + control_length] reply = void;
        const uint[2] arguments = [packet.to.node, packet.to.port];
        _link.send(reply[0 .. control_packet(reply[], PacketType.resume_tx, packet.to, packet.from, arguments[])]);
    }

    if (packet.type == PacketType.hello)
    {
        ubyte[header_length + control_length] reply = void;
        _link.send(reply[0 .. control_packet(reply[], PacketType.hello, Address(local_node, control_port), packet.from, null)]);
        return;
    }
    uint service, instance;
    Address address;
    if (parse_server(packet, service, instance, address))
    {
        if (service == wlfw_service && instance == wlfw_instance)
        {
            _service = address;
            request(_firmware.start(_message[header_length .. $]));
        }
        return;
    }
    if (packet.type == PacketType.data && packet.from == _service && packet.to.port == local_port)
        request(_firmware.receive(packet.data, _message[header_length .. $]));
}

void request(size_t length)
{
    if (!length)
        return;
    _waiting = finish_packet(_message[], PacketType.data, Address(local_node, local_port), _service, length);
    if (_link.send(_message[0 .. _waiting]))
        _waiting = 0;
}
