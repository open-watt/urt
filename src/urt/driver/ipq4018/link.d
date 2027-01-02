module urt.driver.ipq4018.link;

import urt.driver.qualcomm.scan : scan_frequencies, scan_settings;
import urt.driver.wifi : WifiScanConfig;
import urt.driver.wifi_radio : high_channels, low_channels, station_link, WifiRegion;

nothrow @nogc:

enum BootStep : ubyte { idle, clocks, core, halt, assert_resets, release, wait_ready, pipes, configure, request, reply, load, ready, connect_data, connect_control, capabilities, initialise, filter, data_path, running, suspend, stop, stopped, failed }

BootStep stop_step(BootStep step) pure
{
    alias S = BootStep;
    if (step == S.running)
        return S.suspend;
    return step >= S.wait_ready && step < S.running ? S.stop : step;
}

private enum uint header = 18, ssid_words = 3 + 32 / 4, bssid_words = 4;
alias ScanWords = uint[header + high_channels.length + ssid_words + bssid_words];
static assert(low_channels.length <= high_channels.length);

uint build_scan(ref ScanWords words, uint index, ref const WifiRegion region, ref const WifiScanConfig scan_config)
{
    if (scan_config.ssid.length > 32)
        return 0;
    const quiet = scan_config.passive;
    words[0 .. 16] = scan_settings(station_link, index != 0, 0x11f, scan_config);
    words[16] = 1;
    const count = scan_frequencies(words[header .. header + high_channels.length], index != 0, region, scan_config);
    words[17] = count;
    uint end = header + count;
    if (!quiet)
    {
        words[end] = 2;
        words[end + 1] = 1;
        words[end + 2] = cast(uint)scan_config.ssid.length;
        (cast(ubyte*)(words.ptr + end + 3))[0 .. scan_config.ssid.length] = cast(const(ubyte)[])scan_config.ssid;
        end += ssid_words;
    }
    words[end] = 3;
    words[end + 1] = 1;
    words[end + 2] = uint.max;
    words[end + 3] = 0xffff;
    return count ? end + bssid_words : 0;
}

unittest
{
    static immutable WifiRegion region = WifiRegion(limits: 13);
    ScanWords words = 0;
    WifiScanConfig cfg;
    cfg.ssid = "01234567890123456789012345678901";
    assert(build_scan(words, 1, region, cfg) == words.length);
    assert(words.length == 57 && words[17] == 24 && words[$ - 1] == 0xffff);
    cfg.passive = true;
    assert(build_scan(words, 0, region, cfg) == header + low_channels.length + bssid_words);
}

unittest
{
    alias S = BootStep;
    foreach (i; 0 .. S.max + 1)
    {
        const step = cast(S)i;
        const next = stop_step(step);
        if (step == S.running)
            assert(next == S.suspend);
        else if (step >= S.wait_ready && step < S.running)
            assert(next == S.stop);
        else
            assert(next == step);
    }
}
