module urt.driver.bk7231.flash;

version (Beken):

import urt.driver.flash : FlashPartition, FlashUse;
import urt.mem : strlen;

nothrow @nogc:

package(urt):

bool partition(size_t index, out FlashPartition partition)
{
    const(bk_logic_partition_t)* part = index < uses.length ? bk_flash_get_info(cast(uint)index) : null;
    if (!part)
        return false;
    partition.address = part.start;
    partition.size = part.length;
    partition.erase_size = sector_size;
    partition.program_size = 1;
    partition.name = part.description[0 .. strlen(part.description)];
    partition.use = uses[index];
    return true;
}

bool read(uint address, ubyte[] buffer)
    => flash_read(buffer.ptr, cast(uint)buffer.length, address) == 0;

bool program(uint address, const(ubyte)[] data)
    => urt_beken_flash_change(address, data.ptr, cast(uint)data.length) == 0;

bool erase(uint address, uint length)
{
    for (immutable uint end = address + length; address < end; address += sector_size)
    {
        if (urt_beken_flash_change(address, null, sector_size) != 0)
            return false;
    }
    return true;
}


private:

enum uint sector_size = 4096;

static immutable FlashUse[5] uses = [ FlashUse.bootloader, FlashUse.application, FlashUse.update, FlashUse.other, FlashUse.other ];

struct bk_logic_partition_t
{
    int owner;
    const(char)* description;
    uint start;
    uint length;
    uint options;
}

extern (C)
{
    const(bk_logic_partition_t)* bk_flash_get_info(uint partition);
    uint flash_read(void* buffer, uint length, uint address);
    int urt_beken_flash_change(uint address, const(void)* buffer, uint length);
}
