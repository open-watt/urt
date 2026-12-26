module urt.driver.bl618.wifi_platform;

version (BL618):

import urt.driver.baremetal.heap : free, malloc;
import urt.driver.bl_common.identity : chip_mac_address;
import urt.driver.bl_common.trng : trng_read;
import urt.driver.irq : irq_critical;
import urt.internal.stdc.errno : ETIMEDOUT, errno;

nothrow @nogc:


extern(C):

int platform_get_mac(ubyte* mac)
{
    return chip_mac_address(*cast(ubyte[6]*)mac) ? 0 : -1;
}

int bflb_trng_readlen(ubyte* data, uint length)
{
    auto guard = irq_critical();
    return trng_read(data[0 .. length]) ? 0 : -ETIMEDOUT;
}

void* platform_malloc(uint size) => malloc(size);
void platform_free(void* memory) { free(memory); }

version (StockFreeRTOS)
{
    import urt.internal.stdc.errno : urt_errno_location;
    int* __errno() => urt_errno_location();
}
else
    int* __errno() => &errno;
