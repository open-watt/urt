// What the tasks ask of the radios: only how often they want a pass.
module urt.driver.ameba.wifi;

nothrow @nogc:

enum uint num_wifi = 0;

__gshared uint requests;

void signal()
{
    ++requests;
}
