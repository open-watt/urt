module urt.driver.bl808_m0.ble_port;

import model.bluetooth : command_sent, deliver;
import urt.driver.bl808_m0.ble : controller_received;

nothrow @nogc:

bool start_controller()
{
    deliver = (const(ubyte)[] packet) { controller_received(packet, false); };
    return true;
}

bool controller_ready() => true;

alias controller_send = command_sent;
