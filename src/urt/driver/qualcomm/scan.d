// What a scan is told to do. The firmware of both radio generations takes these sixteen words in the same order.
module urt.driver.qualcomm.scan;

import urt.driver.wifi : WifiScanConfig;
import urt.driver.wifi_radio : channels, frequency, WifiRegion;

nothrow @nogc:

enum uint scan_id = 0xa001;

uint[16] scan_settings(uint link, bool high_band, uint events, ref const WifiScanConfig config)
{
    const uint dwell = config.dwell_ms;
    // A hidden network only answers when asked by name, and one lost frame would miss it.
    const named = config.ssid.length != 0;
    // At a lower priority the radio never leaves its own channel while more than eight access points send beacons.
    enum uint highest_priority = 4;
    return [scan_id, scan_id, link, highest_priority, events, dwell ? dwell : named ? 100 : 50, dwell ? dwell : 150, 50, 500, named ? 30 : 0, 0, 0, 20_000, 5, config.passive ? 1 : high_band ? 8 : 12, 0];
}

// Lists the frequencies to visit. Returns how many.
uint scan_frequencies(uint[] list, bool high_band, ref const WifiRegion region, ref const WifiScanConfig config)
{
    uint count;
    foreach (number; channels(high_band))
    {
        if ((!config.channel || config.channel == number) && region.limit(number).dbm)
            list[count++] = frequency(high_band, number);
    }
    return count;
}
