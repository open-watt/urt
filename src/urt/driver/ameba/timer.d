module urt.driver.ameba.timer;

nothrow @nogc:

enum uint mtime_freq_hz = 1_000_000;
enum bool has_mtime = true;
enum bool has_rtc = false;
enum bool has_mcycle = false;
enum bool has_timer_compare = false;

ulong mtime_read()
{
    assert(false, "TODO: ameba monotonic clock (extend the SDK's 32-bit us_ticker to 64 bits)");
}
