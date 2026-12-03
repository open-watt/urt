module urt.driver.esp32.ota;

version (Espressif):

import urt.driver.ota : ImageId, OtaImage;

nothrow @nogc:


bool ota_supported() => true;

size_t ota_partition_size()
{
    auto p = esp_ota_get_next_update_partition(null);
    return p ? p.size : 0;
}

int ota_begin(size_t, ref uint handle)
{
    // Whole-partition erase blocks the main-thread IP stack for several seconds.
    enum size_t OTA_WITH_SEQUENTIAL_WRITES = 0xffff_fffe;
    auto p = esp_ota_get_next_update_partition(null);
    return p ? esp_ota_begin(p, OTA_WITH_SEQUENTIAL_WRITES, handle) : -1;
}

int ota_write(uint handle, const(ubyte)[] data)
    => esp_ota_write(handle, data.ptr, data.length);

int ota_end(uint handle)
{
    int err = esp_ota_end(handle);
    if (err)
        return err;
    auto p = esp_ota_get_next_update_partition(null);
    return p ? esp_ota_set_boot_partition(p) : -1;
}

void ota_abort(uint handle)
{
    esp_ota_abort(handle);
}

bool ota_running_image(out OtaImage image)
{
    auto p = esp_ota_get_running_partition();
    if (!p || esp_partition_get_sha256(p, image.id.ptr) != 0)
        return false;
    uint state;
    // Factory and USB-flashed images need not have an OTA state entry.
    image.pending = esp_ota_get_state_partition(p, &state) == 0 && state == 1;
    return true;
}

bool ota_accept_image() => esp_ota_mark_app_valid_cancel_rollback() == 0;

bool ota_previous_image(out ImageId image)
{
    auto p = esp_ota_get_next_update_partition(null);
    return p && esp_partition_get_sha256(p, image.ptr) == 0;
}

bool ota_revert(ref const ImageId image)
{
    auto p = esp_ota_get_next_update_partition(null);
    ImageId candidate;
    if (!p || esp_partition_get_sha256(p, candidate.ptr) != 0 || candidate != image)
        return false;
    return esp_ota_set_boot_partition(p) == 0;
}

private:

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

extern (C)
{
    const(esp_partition_t)* esp_ota_get_next_update_partition(const(esp_partition_t)* start);
    const(esp_partition_t)* esp_ota_get_running_partition();
    int esp_ota_get_state_partition(const(esp_partition_t)* p, uint* state);
    int esp_partition_get_sha256(const(esp_partition_t)* p, ubyte* hash);
    int esp_ota_begin(const(esp_partition_t)* p, size_t image_size, ref uint handle);
    int esp_ota_write(uint handle, const(void)* data, size_t len);
    int esp_ota_end(uint handle);
    int esp_ota_abort(uint handle);
    int esp_ota_set_boot_partition(const(esp_partition_t)* p);
    int esp_ota_mark_app_valid_cancel_rollback();
}
