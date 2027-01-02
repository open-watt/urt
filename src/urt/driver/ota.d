module urt.driver.ota;

nothrow @nogc:


// The platform stages its native firmware image. A successful end makes it eligible
// for the next boot. The caller owns transport, reboot timing and image policy.
// If publication and withdrawal both fail verification, ota_end returns this status.
enum int ota_activation_unknown = -2;

alias ImageId = ubyte[32];

struct OtaImage
{
    ImageId id;
    bool pending;
}

version (BK7231N) version = BekenRBL;
version (BK7238) version = BekenRBL;
version (BK7239N) version = BekenRBL;

version (Espressif)
{
    enum bool has_ota = true;
    public import urt.driver.esp32.ota : ota_supported, ota_partition_size, ota_begin, ota_write, ota_end, ota_abort;
}
else version (BekenRBL)
{
    enum bool has_ota = true;
    public import urt.driver.bk7231.ota : ota_supported, ota_partition_size, ota_begin, ota_write, ota_end, ota_abort;
}
else version (BK7258)
{
    enum bool has_ota = true;
    public import urt.driver.bk7258.ota : ota_supported, ota_partition_size, ota_begin, ota_write, ota_end, ota_abort;
}
else
{
    enum bool has_ota = false;
    bool   ota_supported() => false;
    size_t ota_partition_size() => 0;
    int    ota_begin(size_t image_size, ref uint handle) { handle = 0; return -1; }
    int    ota_write(uint handle, const(ubyte)[] data) => -1;
    int    ota_end(uint handle) => -1;
    void   ota_abort(uint handle) {}
}

// Boot health checks can still use the platform's slot services when upload is disabled.
version (Espressif)
    public import urt.driver.esp32.ota : ota_running_image, ota_accept_image, ota_previous_image, ota_revert;
else
{
    bool ota_running_image(out OtaImage image) => false;
    bool ota_accept_image() => false;
    bool ota_previous_image(out ImageId image) => false;
    bool ota_revert(ref const ImageId image) => false;
}
