module urt.driver.esp32.flash;

version (Espressif):

import urt.driver.flash : FlashAttributes, FlashPartition, FlashUse;

nothrow @nogc:

package(urt):

struct esp_partition_t
{
    void* flash_chip;
    int type;
    int subtype;
    uint address;
    uint size;
    uint erase_size;
    char[17] label;
    bool encrypted;
    bool readonly;
}

bool partition(size_t index, out FlashPartition partition)
{
    void* it = esp_partition_find(any, any, null);
    for (; it && index; --index)
        it = esp_partition_next(it);
    if (!it)
        return false;
    const(esp_partition_t)* e = esp_partition_get(it);
    esp_partition_iterator_release(it);
    partition.address = e.address;
    partition.size = e.size;
    partition.erase_size = e.erase_size;
    partition.program_size = 1;
    partition.name = e.label[0 .. 16];
    if (e.encrypted)
        partition.attributes |= FlashAttributes.encrypted;
    if (e.readonly)
        partition.attributes |= FlashAttributes.read_only;
    partition.use = e.type == 0 ? FlashUse.application : e.type == 2 ? FlashUse.bootloader : e.type == 1 && e.subtype >= 0x81 && e.subtype <= 0x83 ? FlashUse.filesystem : FlashUse.other;
    return true;
}

bool read(uint address, ubyte[] buffer)
    => esp_flash_read(null, buffer.ptr, address, cast(uint)buffer.length) == 0;

bool program(uint address, const(ubyte)[] data)
    => esp_flash_write(null, data.ptr, address, cast(uint)data.length) == 0;

bool erase(uint address, uint length)
    => esp_flash_erase_region(null, address, length) == 0;


private:

enum int any = 0xFF;

extern (C)
{
    void* esp_partition_find(int type, int subtype, const(char)* label);
    void* esp_partition_next(void* iterator);
    const(esp_partition_t)* esp_partition_get(void* iterator);
    void esp_partition_iterator_release(void* iterator);
    int esp_flash_read(void* chip, void* buffer, uint address, uint length);
    int esp_flash_write(void* chip, const(void)* buffer, uint address, uint length);
    int esp_flash_erase_region(void* chip, uint start, uint length);
}
