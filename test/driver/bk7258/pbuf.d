module urt.driver.bk7231.pbuf;

import urt.mem.pagepool : Page;

nothrow @nogc:

alias BekenEthernetInputHandler = void function(uint vif, Page* pages) nothrow @nogc;

__gshared BekenEthernetInputHandler input;

void beken_ethernet_input_handler(BekenEthernetInputHandler handler)
{
    input = handler;
}
