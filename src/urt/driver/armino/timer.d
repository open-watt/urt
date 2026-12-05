module urt.driver.armino.timer;

nothrow @nogc:

enum uint mtime_freq_hz = 1_000_000;
enum bool has_mtime = true;
enum bool has_rtc = false;
enum bool has_mcycle = false;
enum bool has_timer_compare = false;

ulong mtime_read()
    => bk_aon_rtc_get_us();


private:

extern(C) ulong bk_aon_rtc_get_us();
