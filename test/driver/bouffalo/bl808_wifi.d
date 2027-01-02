// The radio tasks, of which only the Bluetooth controller's ever runs.
module urt.driver.bl808_m0.wifi;

import model.bluetooth : answer;
import urt.time : MonoTime;

nothrow @nogc:

enum uint num_wifi = 0;

enum LibraryUser : ubyte { wifi = 1, ble = 2, wpan = 4 }

bool library_acquire(LibraryUser) => true;

void library_release(LibraryUser)
{
}

bool library_service() => answer();

MonoTime library_deadline() => MonoTime.init;
