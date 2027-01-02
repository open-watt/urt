module urt.driver.bk7231.wifi;

version (Beken):

import urt.driver.bk7231.pbuf : beken_ethernet_input_handler;
import urt.driver.bk7231.timer : mtime_freq_hz;
version (BekenNative)
{
    import urt.driver.bk7231.osdep;
    import ap_security = urt.driver.bk7231.wlan_ap;
}
import urt.driver.irq : irq_critical;
import urt.driver.wifi;
import urt.driver.wpa : wpa2_psk_ccmp_rsn_ie, wpa_max_eapol_len;
import urt.driver.wpa.supplicant : WpaStaSupplicant, WpaKeyMgmt;
import urt.log;
import urt.mem : memcpy;
import urt.mem.pagepool : Page, page_alloc, page_free;
import urt.result : Result;
import urt.time : MonoTime, Duration, getTime, msecs, seconds;

nothrow @nogc:

enum uint num_wifi = 1;
enum ubyte wifi_max_ap_clients = native_ap ? remote_station_capacity : 0;
enum ubyte wifi_default_ap_clients = wifi_max_ap_clients;
enum bool wifi_supports_apsta = native_ap && wifi_max_ap_clients > 1;
version (BekenNative) enum ubyte wifi_max_aps = ap_security.max_aps;
else enum ubyte wifi_max_aps = 1;
enum bool wifi_ap_follows_sta_channel = wifi_supports_apsta;
version (BekenNative) enum bool wifi_has_four_address = true;
else enum bool wifi_has_four_address = false;
version (BekenNative) enum remote_station_capacity = ap_security.max_peers;
else enum remote_station_capacity = 1;

version (BekenNative) enum native_ap = true;
else enum native_ap = false;

version (BekenNative)
{
    private __gshared bool radio_ready, configuring;

    private bool ensure_radio()
    {
        if (platform_is_in_interrupt_context() || configuring)
            return false;
        if (!radio_ready)
            wifi_hw_radio_init();
        return radio_ready;
    }

    package bool prepare_controller()
    {
        if (!ensure_radio())
            return false;
        prepare_radio();
        return true;
    }

    package bool wifi_servicing_radio() => _open;

    /// No station, access point or monitor uses the radio.
    package bool radio_idle() => _mode == WifiMode.none;
}

// Both controllers need the same bias, filter and crystal calibration.
// The first service or Wi-Fi open owns the one-time work on the main loop.
private void prepare_radio()
{
    if (_initialized)
        return;
    _sta_vif = no_vif;
    _channel = 1;
    mr_kmsg_init();
    cfg_param_init();
    char[6] mac = void;
    wifi_get_mac_address(mac.ptr, bk_role_null);
    version (BK7231N)
        manual_cal_load_bandgap_calm();
    rwnxl_init();
    // Calibration polls the ADC FIFO and deadlocks if the vendor ISR drains it concurrently.
    {
        version (BekenNative)
            calibration_polling(true);
        else auto guard = irq_critical();
        scope (exit)
        {
            version (BekenNative)
                calibration_polling(false);
        }
        calibration_main();
        uint tab_in_flash = manual_cal_load_txpwr_tab_flash();
        manual_cal_load_default_txpwr_tab(tab_in_flash);
        version (BekenNative)
        {
            manual_cal_load_adc_cali_flash();
            manual_cal_load_temp_tag_flash();
        }
        manual_cal_load_lpf_iq_tag_flash();
        manual_cal_load_xtal_tag_flash();
        rwnx_cal_initial_calibration();
    }
    _initialized = true;
}

void wifi_hw_radio_init()
{
    version (BekenNative)
    {
        if (radio_ready || configuring || platform_is_in_interrupt_context())
            return;
        configuring = true;
        scope (exit) configuring = false;
        init_devices();
    }
    else
        init_devices();
}

private void init_devices()
{
    version (BekenNative)
    {
        import urt.driver.bk7231.calibration : register_calibration;
        if (drv_model_init() != 0 || !register_calibration())
            return;
        // The BK7238 SDK selects ROM bypass in sctrl_init. Keep recovery
        // and watchdog resets on the loader path used by the board.
        import core.volatile : volatileLoad, volatileStore;

        auto sleep = cast(uint*)0x0080_0104;
        enum skip_boot = 1u << 24;
        sctrl_init();
        volatileStore(sleep, volatileLoad(sleep) & ~skip_boot);
        if (volatileLoad(sleep) & skip_boot)
            return;
        radio_icu_init();
        cal_init();
        // RF calibration queries the MAC bypass bit for hardware power control.
        mpb_init();
    }
    gpio_init();
    saradc_init();
    sctrl_sta_ps_init();
    version (BekenNative)
        radio_ready = true;
}

void wifi_hw_sta_init()
{
    _sta_ops = &sta_ops;
}

void wifi_hw_ap_init()
{
    static if (native_ap)
        _ap_ops = &ap_ops;
}

void wifi_hw_set_ready_callback(WifiReadyCallback cb)
{
    _ready_cb = cb;
    if (cb && needs_service_wake())
        cb();
}

bool wifi_hw_open(ubyte port, ref const WifiConfig cfg)
{
    if (port >= num_wifi || _open || cfg.channel > 14 || cfg.tx_power != 0 || cfg.country != ubyte[2].init || (cfg.band != WifiBand.any && cfg.band != WifiBand._2_4ghz))
        return false;
    version (BekenNative)
        if (!ensure_radio())
            return false;

    _mode = WifiMode.none;
    _sta_status = StaStatus.idle;
    _events.clear();
    _open = true;
    ++_service_epoch;

    prepare_radio();
    if (_mac_state == MacState.stopped)
        mac_start();

    if (cfg.channel)
    {
        if (bk_wlan_set_channel(cfg.channel) != 0)
        {
            wifi_hw_close(port);
            return false;
        }
        _channel = cfg.channel;
    }
    beken_ethernet_input_handler(&ethernet_input);
    if (_ready_cb && needs_service_wake())
        _ready_cb();
    return true;
}

void wifi_hw_close(ubyte port)
{
    if (!_open)
        return;

    ++_service_epoch;
    stop_tap();
    if (_mode == WifiMode.monitor)
    {
        bk_wlan_stop_monitor();
        release_raw_rx_pages();
    }
    _scanning = false;
    stop_sta();
    _sta_state = StaState.offline;
    beken_ethernet_input_handler(null);
    _mode = WifiMode.none;
    _open = false;
    version (BekenNative)
    {
        cancel_radio_timers();
        _scan.clear();
    }
    _rx_cb = null;
    _raw_rx_cb = null;
    _event_cb = null;
    request_mac_reset();
    if (!_servicing)
        mac_reset();
}

bool wifi_hw_set_mode(ubyte port, WifiMode mode)
{
    if (!_open || (!native_ap && mode == WifiMode.ap) || (!wifi_supports_apsta && mode == WifiMode.apsta))
        return false;
    if (mode == _mode)
        return true;
    if (_mac_state != MacState.ready)
        return false;
    if (_scanning)
    {
        wifi_hw_scan_stop(port);
        return false;
    }

    static if (wifi_supports_apsta)
        if (mode == WifiMode.apsta && _mode == WifiMode.sta)
        {
            // STA owns the channel. Adding the AP must preserve its live link.
            _mode = mode;
            return true;
        }

    ++_service_epoch;
    stop_tap();
    if (_mode == WifiMode.monitor)
    {
        bk_wlan_stop_monitor();
        release_raw_rx_pages();
    }
    if (mode_has_sta(_mode))
    {
        stop_sta();
        if (_sta_state >= StaState.idle)
            push_event(WifiEventRecord(WifiEvent.sta_stopped));
        _sta_state = StaState.offline;
    }
    if (_mac_state == MacState.ready && _ap_ops && _ap_ops.channel())
        request_mac_reset();
    _mode = WifiMode.none;
    if (_mac_state != MacState.ready)
        return false;

    // The SDK powers down the RF unless its host holds it for the active mode.
    version (BekenNative)
        bk_wlan_user_set_rf_wakeup();
    scope (exit)
    {
        version (BekenNative)
            if (_mode == WifiMode.none)
                bk_wlan_user_reset_rf_wakeup();
    }

    final switch (mode)
    {
        case WifiMode.none:
            break;

        case WifiMode.monitor:
            if (!prepare_raw_rx_pages())
                return false;
            bk_wlan_register_monitor_cb(&monitor_callback);
            urt_rw_monitor_start(_channel);
            break;

        case WifiMode.sta:
        case WifiMode.apsta:
            if (!_sta_ops || !_sta_ops.vif_up())
                return false;
            if (_sta_state >= StaState.idle)
                push_event(WifiEventRecord(WifiEvent.sta_started));
            break;

        case WifiMode.ap:
            break;
    }

    _mode = mode;
    update_tap();
    return true;
}

bool wifi_hw_sta_configure(ubyte port, ref const WifiStaConfig cfg)
{
    if (!_open || _sta_state > StaState.idle)
        return false;
    if (cfg.ssid.length == 0 || cfg.ssid.length > 32 || cfg.password.length > 63 || (cfg.band != WifiBand.any && cfg.band != WifiBand._2_4ghz))
    {
        _sta_status = StaStatus.configuration_rejected;
        return false;
    }

    bool same = cast(const(ubyte)[])cfg.ssid[] == _sta_ssid_buf[0 .. _sta_ssid_len] && cast(const(ubyte)[])cfg.password[] == _sta_pass_buf[0 .. _sta_pass_len];
    bool reuse_pmk = same && _supp.pmk_ready && _supp.profile.key_mgmt == WpaKeyMgmt.wpa2_psk;

    _sta_ssid_buf[0 .. cfg.ssid.length] = cast(const(ubyte)[])cfg.ssid[];
    _sta_ssid_len = cast(ubyte)cfg.ssid.length;
    _sta_pass_buf[0 .. cfg.password.length] = cast(const(ubyte)[])cfg.password[];
    _sta_pass_len = cast(ubyte)cfg.password.length;
    _sta_bssid = cfg.bssid;
    _sta_four_address = cfg.four_address;

    WifiStaConfig local = cfg;
    local.ssid = cast(const(char)[])_sta_ssid_buf[0 .. _sta_ssid_len];
    local.password = cast(const(char)[])_sta_pass_buf[0 .. _sta_pass_len];
    Result r = reuse_pmk ? _supp.configure_precomputed(local, _supp.pmk[]) : _supp.configure_deferred(local);
    if (!r)
    {
        _sta_ssid_len = 0;
        _sta_pass_len = 0;
        _sta_status = cfg.pmf_required ? StaStatus.unsupported_security : StaStatus.configuration_rejected;
        return false;
    }
    _supp.hooks.send_eapol = &sta_send_eapol;
    _supp.hooks.install_pairwise_key = &sta_install_pairwise;
    _supp.hooks.install_group_key = &sta_install_group;
    _supp.hooks.auth_done = &sta_auth_done;
    _supp.fourway.hooks.deferred_group_install = true;
    return true;
}

const(char)[] wifi_hw_sta_status_message(ubyte port)
{
    return sta_status_message(_sta_status);
}

bool wifi_hw_sta_connect(ubyte port)
{
    if (!_open || _mac_state != MacState.ready || !mode_has_sta(_mode) || _scanning || _sta_state != StaState.idle || _sta_ssid_len == 0)
        return false;

    if (!_supp.pmk_ready)
    {
        _sta_state = StaState.deriving;
        _sta_status = StaStatus.deriving_key;
        return true;
    }
    _sta_status = StaStatus.connecting;
    return sta_scan();
}

bool wifi_hw_sta_disconnect(ubyte port)
{
    if (!_open)
        return false;

    stop_sta();
    _sta_status = StaStatus.disconnected;
    return true;
}

bool wifi_hw_ap_configure(ubyte port, WifiVif vif, ref const WifiApConfig cfg)
{
    static if (native_ap)
    {
        import urt.driver.wpa.beacon : build_beacon_head, build_beacon_tail;

        immutable slot = ap_slot(vif);
        if (!_open || !mode_has_ap(_mode) || _mac_state != MacState.ready || slot >= wifi_max_aps || _aps[slot].state != ApState.idle ||
            cfg.max_clients > wifi_max_ap_clients || !cfg.ssid.length || cfg.ssid.length > 32)
            return false;
        immutable shared_channel = ap_channel();
        ubyte channel = cfg.channel ? cfg.channel : shared_channel ? shared_channel : _channel;
        ubyte clients = cfg.max_clients;
        if (shared_channel && channel != shared_channel)
            return false;
        static if (wifi_supports_apsta)
            if (_mode == WifiMode.apsta)
            {
                if (slot || _sta_state != StaState.connected || channel != _channel || urt_rw_ap_peer_capacity() != wifi_max_ap_clients)
                    return false;
                if (clients == wifi_max_ap_clients)
                    --clients;
            }
        if (!channel || channel > 13)
            return false;
        ubyte[6] mac = void;
        wifi_hw_get_mac(port, vif, mac);
        bool privacy = cfg.auth != WifiAuth.open;
        version (BekenNative)
        {
            if (!ap_security.prepare_security(slot, cfg, mac))
                return false;
        }
        else if (privacy)
            return false;
        if (!shared_channel)
            urt_rw_ap_reset();
        with (_aps[slot])
        {
            tim_offset = cast(ushort)build_beacon_head(beacon[], mac, cfg.hidden ? null : cfg.ssid, channel, privacy);
            static immutable ubyte[6] tim = [5, 4, 0, 2, 0, 0];
            beacon[tim_offset .. tim_offset + tim.length] = tim[];
            auto tail = beacon[tim_offset + tim.length .. $];
            beacon_length = cast(ushort)(tim_offset + tim.length + build_beacon_tail(tail, privacy));
            hidden_ssid_length = cfg.hidden ? cast(ubyte)cfg.ssid.length : 0;
            hidden_ssid[0 .. hidden_ssid_length] = cfg.ssid[0 .. hidden_ssid_length];
            max_clients = clients;
            stopping = false;
            state = ApState.waiting;
            version (BekenNative)
                if (ap_security.deriving(slot))
                    state = ApState.deriving;
        }
        _ap_channel = channel;
        if (_ready_cb)
            _ready_cb();
        return true;
    }
    else
        return false;
}

bool wifi_hw_ap_stop(ubyte port, WifiVif vif)
{
    static if (native_ap)
    {
        immutable slot = ap_slot(vif);
        if (!_open || slot >= wifi_max_aps)
            return false;
        if (_aps[slot].state <= ApState.waiting)
            ap_stopped(slot);
        else
        {
            _aps[slot].stopping = true;
            if (_ready_cb)
                _ready_cb();
        }
        return true;
    }
    else
        return false;
}

version (BekenNative)
void wifi_hw_ap_forget_devices(ubyte port, WifiVif vif)
{
    _clients.forget(ap_slot(vif));
}

bool wifi_hw_ap_set_max_clients(ubyte port, ubyte max_clients)
    => false;

size_t wifi_hw_ap_get_clients(ubyte port, WifiStaInfo[] buf)
    => 0;

bool wifi_hw_scan_start(ubyte port, ref const WifiScanConfig cfg)
{
    if (mode_has_ap(_mode))
        return false;
    bool has_bssid;
    foreach (b; cfg.bssid)
        has_bssid |= b != 0;
    if (!_open || _mac_state != MacState.ready || _mode == WifiMode.monitor || _scanning || (_sta_state != StaState.offline && _sta_state != StaState.idle) || cfg.ssid.length || has_bssid || cfg.channel || cfg.passive || cfg.dwell_ms || (cfg.band != WifiBand.any && cfg.band != WifiBand._2_4ghz))
        return false;

    if (urt_rw_scan(no_vif, null, 0) != 0)
        return false;
    version (BekenNative)
        _scan.clear();
    _scanning = true;
    arm_deadline(10.seconds);
    return true;
}

void wifi_hw_scan_stop(ubyte port)
{
    if (_scanning)
    {
        _scanning = false;
        version (BekenNative)
            _scan.clear();
        request_mac_reset();
    }
}

version (BekenNative)
{
    import urt.driver.bk7231.wlan_scan : RadioScan;

    private __gshared RadioScan _scan;

    extern(C) void urt_scan_frame(const(ubyte)* data, ushort length, ushort mhz, byte rssi)
    {
        if (_scanning)
            _scan.receive(data[0 .. length], mhz, rssi);
    }

    size_t wifi_hw_scan_get_results(ubyte port, WifiScanResult[] buf)
        => _open && !_scanning ? _scan.copy(buf) : 0;
}
else
{
    size_t wifi_hw_scan_get_results(ubyte port, WifiScanResult[] buf)
    {
        if (!_open || buf.length == 0)
            return 0;

        ubyte avail = bk_wlan_get_scan_ap_result_numbers();
        if (avail == 0)
            return 0;

        StaScanResult[8] scratch;
        size_t count = avail < buf.length ? avail : buf.length;
        if (count > scratch.length)
            count = scratch.length;

        bk_wlan_get_scan_ap_result(scratch.ptr, cast(ubyte)count);

        foreach (i; 0 .. count)
        {
            const(StaScanResult)* r = &scratch[i];
            WifiScanResult* d = &buf[i];
            *d = WifiScanResult.init;
            d.bssid[] = r.bssid[];
            d.channel = cast(ubyte)r.channel;
            d.rssi = cast(byte)r.level;
            d.auth = scan_auth(r.security);
            d.band = WifiBand._2_4ghz;

            size_t n = 0;
            while (n < r.ssid.length && r.ssid[n] != 0)
                ++n;
            d.ssid_len = cast(ubyte)n;
            d.ssid_buf[0 .. n] = r.ssid[0 .. n];
        }

        return count;
    }
}

bool wifi_hw_tx(ubyte port, WifiVif vif, const(ubyte)[] data)
{
    if (!_open || _mac_state != MacState.ready || data.length < 14 || data.length > max_frame)
        return false;

    if (vif != WifiVif.sta)
        return _ap_ops && ap_slot(vif) < wifi_max_aps && _ap_ops.transmit(ap_slot(vif), data);
    if (_sta_state != StaState.connected)
        return false;
    version (BekenNative)
    {
        if (_sta_four_address && data[0] & 1)
            _uplink.sent(data[6 .. 12], uplink_clock());
        if (_uplink.bridges || (_sta_four_address && data[6 .. 12] != _supp.own_mac[]))
            return urt_rw_transfer_four_address(_sta_vif, _sta_ap_idx, data.ptr, cast(uint)data.length) == 0;
    }
    return urt_rw_transfer(_sta_vif, cast(ubyte*)data.ptr, cast(uint)data.length) == 0;
}

void wifi_hw_set_rx_callback(ubyte port, WifiRxCallback cb)
{
    _rx_cb = cb;
}

uint wifi_hw_take_rx_drops(ubyte port)
    => take_drop_count(_rx_drops);

bool wifi_hw_raw_tx(ubyte port, const(ubyte)[] frame)
{
    if (!_open || _mac_state != MacState.ready || frame.length < 10 || frame.length > max_raw_frame)
        return false;
    return rwm_raw_frame_with_cb(cast(ubyte*)frame.ptr, cast(int)frame.length, null, null) != 0;
}

void wifi_hw_set_raw_rx_callback(ubyte port, WifiRawRxCallback cb)
{
    _raw_rx_cb = cb;
    if (!cb)
        discard_raw_rx();
    update_tap();
}

uint wifi_hw_take_raw_rx_drops(ubyte port)
    => take_drop_count(_raw_rx_drops);

bool wifi_hw_get_mac(ubyte port, WifiVif vif, ref ubyte[6] mac)
{
    if (!_open || (vif != WifiVif.sta && (!native_ap || ap_slot(vif) >= wifi_max_aps)))
        return false;
    // The chip has two addresses. A second access point takes the station's, because the two never run together.
    wifi_get_mac_address(cast(char*)mac.ptr, vif == WifiVif.ap ? bk_role_ap : bk_role_sta);
    return true;
}

ubyte wifi_hw_get_channel(ubyte port)
    => _channel;

bool wifi_hw_set_channel(ubyte port, ubyte primary)
{
    if (_ap_ops)
        if (ubyte ap_channel = _ap_ops.channel())
            return primary == ap_channel;
    static if (wifi_supports_apsta)
        if (_mode == WifiMode.apsta && _sta_state == StaState.connected)
            return primary == _channel;
    if (!_open || primary == 0 || primary > 14)
        return false;
    if (bk_wlan_set_channel(primary) != 0)
        return false;
    _channel = primary;
    return true;
}

byte wifi_hw_get_rssi(ubyte port)
    => _rssi;

bool wifi_hw_get_sta_link_info(ubyte port, ref WifiStaLinkInfo info)
{
    if (!_open || _sta_state != StaState.connected)
        return false;
    info = WifiStaLinkInfo.init;
    info.bssid[] = _supp.profile.bssid[];
    info.rssi = _rssi;
    info.band = WifiBand._2_4ghz;
    info.phy_mode = WifiPhyMode.n;
    info.bandwidth = WifiBandwidth.bw_20mhz;
    info.nss = 1;
    return true;
}

bool wifi_hw_get_capability(ubyte port, WifiBand band, ref WifiCapability caps)
{
    if (!_open || band != WifiBand._2_4ghz)
        return false;
    caps = WifiCapability.init;
    caps.band = band;
    caps.phy_mode = WifiPhyMode.n;
    caps.bandwidth = WifiBandwidth.bw_20mhz;
    caps.nss = 1;
    return true;
}

bool wifi_hw_set_tx_power(ubyte port, byte power_dbm)
    => false;

void wifi_hw_set_event_callback(ubyte port, WifiEventCallback cb)
{
    _event_cb = cb;
}

uint wifi_hw_take_event_drops(ubyte port)
    => take_drop_count(_event_drops);

bool wifi_hw_service(ubyte port, size_t budget)
{
    if (!_open)
        return false;

    assert(!_servicing);
    _servicing = true;
    scope(exit)
    {
        _servicing = false;
        if (_mac_state == MacState.reset_pending)
            mac_reset();
    }
    if (_mac_state == MacState.reset_pending)
        mac_reset();
    MonoTime now = getTime();
    version (BekenNative)
    {
        import urt.driver.vendor_tasks : service_tasks;

        service_radio_timer(now);
        service_tasks();
        if (!service_power())
        {
            writeWarning("Unsupported radio power command. Restarting MAC.");
            request_mac_reset();
        }
        if (!_open || _mac_state == MacState.reset_pending)
            return _open;
    }
    if (_ap_ops)
        _ap_ops.service(now);
    if (_deadline && now >= _deadline)
    {
        if (_mac_state == MacState.retry)
            mac_start();
        else if (_mac_state == MacState.leaving)
            request_mac_reset();
        else if (_sta_state != StaState.confirming)
            firmware_timeout();
        else
        {
            // The confirmation may be waiting to be delivered.
            ke_evt_core_scheduler();
            if (_sta_state == StaState.confirming)
                _sta_ops.login_undelivered();
        }
    }
    uint epoch = _service_epoch;
    size_t served;
    ke_evt_core_scheduler();
    if (epoch != _service_epoch)
        return _open && needs_service_wake();
    while (served < budget && urt_rw_receive())
    {
        ++served;
        if (epoch != _service_epoch)
            return _open && needs_service_wake();
    }
    ke_evt_none_core_scheduler();
    if (epoch != _service_epoch)
        return _open && needs_service_wake();
    version (BekenNative)
        if (_announce_at && now >= _announce_at)
            announce(now);

    if (_sta_state == StaState.deriving)
        _sta_ops.derive();

    while (_rx_pending && served < budget)
    {
        _rx_pending = false;
        rxl_cntrl_evt(0);
        if (epoch != _service_epoch)
            return _open && needs_service_wake();
        ++served;
    }

    while (served < budget)
    {
        Page* page = pop_raw_rx();
        if (!page)
            break;

        uint pool_epoch = _raw_rx_epoch;
        if (_raw_rx_cb)
        {
            RawRxInfo* info = raw_rx_info(page);
            Wifi wifi = Wifi(port);
            _raw_rx_cb(wifi, cast(const(ubyte)[])page.data, info.rssi, info.channel);
        }
        else
            ++_raw_rx_drops;
        if (pool_epoch == _raw_rx_epoch)
            release_raw_rx_page(page);
        else
            page_free(page);
        if (epoch != _service_epoch)
            return _open && needs_service_wake();
        ++served;
    }

    while (served < budget && !_events.empty)
    {
        WifiEventRecord event = _events.pop();
        if (_event_cb)
        {
            Wifi wifi = Wifi(port);
            WifiStaDisconnectInfo disconnect_info;
            const(void)* data = null;
            if (event.event == WifiEvent.sta_disconnected)
            {
                disconnect_info.reason = event.reason;
                disconnect_info.message = _sta_ops.status_message(event.status);
                data = &disconnect_info;
            }
            else if (event.event == WifiEvent.ap_sta_connected || event.event == WifiEvent.ap_sta_disconnected)
                data = event.client.ptr;
            else if (event.event == WifiEvent.ap_started || event.event == WifiEvent.ap_stopped)
                data = &event.ap;
            _event_cb(wifi, event.event, data);
            if (epoch != _service_epoch)
                return _open && needs_service_wake();
        }
        ++served;
    }
    return (budget && served == budget) || !_events.empty || _rx_pending || _raw_rx_head !is null || _sta_state == StaState.deriving;
}

private:
ubyte ap_slot(WifiVif vif) pure
    => cast(ubyte)(vif - WifiVif.ap);

enum ubyte bk_role_null = 0;
enum ubyte bk_role_ap = 1;
enum ubyte bk_role_sta = 2;

static if (native_ap)
{
    enum ApState : ubyte { idle, deriving, waiting, adding, starting, running, leaving, stopping, removing }

    struct AccessPoint
    {
        ApState state;
        bool stopping;
        ubyte vif;
        ubyte max_clients;
        ubyte hidden_ssid_length;
        ubyte notices;
        ushort beacon_length, tim_offset;
        MonoTime deadline;
        char[32] hidden_ssid = 0;
        align(4) ubyte[128] beacon;
    }

    // A client using Bluetooth hears no Wi-Fi for up to 30 ms at a time, so it can miss only one of these.
    enum restart_notices = 3;
    enum restart_notice_interval = 50.msecs;

    __gshared AccessPoint[wifi_max_aps] _aps;
    __gshared ubyte _ap_channel;
    __gshared MonoTime _ap_poll_at;

    extern(C) int urt_rw_ap_add_interface(const(ubyte)* mac);
    extern(C) int urt_rw_ap_probe_reply(ubyte vif, const(ubyte)* beacon, ushort length, ushort tim_offset, const(ubyte)* station, const(char)* hidden_ssid, ubyte hidden_length);
    extern(C) int urt_rw_ap_manage(ubyte vif, const(ubyte)* frame, ushort length);
    extern(C) int urt_rw_ap_poll();
    extern(C) bool urt_rw_ap_disown_clients(ubyte vif);
    extern(C) void urt_rw_ap_reset();
    extern(C) int urt_rw_ap_stop(ubyte vif);
    extern(C) int urt_rw_ap_remove_interface(ubyte vif);
    extern(C) int urt_rw_ap_stop_progress(const(KeMsg)* message);
    version (BekenNative)
        extern(C) bool urt_rw_ap_rejoining();
    extern(C) void urt_rw_ap_note_rx(const(ubyte)* station);
    extern(C) bool urt_rw_ap_station_message(const(KeMsg)* message);
    version (BekenNative)
    {
        // The SDK fallback enqueues a copy for the vendor hostapd worker.
        // uRT owns AP management. Report no bytes accepted for other VIFs.
        int unclaimed_management(ubyte*, int, int) => 0;
    }
    else
    {
        extern(C) int __real_ke_mgmt_packet_tx(ubyte* frame, int length, int vif);
        alias unclaimed_management = __real_ke_mgmt_packet_tx;
    }

    extern(C) int __wrap_ke_mgmt_packet_tx(ubyte* frame, int length, int vif)
        => _ap_ops ? _ap_ops.mgmt_tx(frame, length, vif) : unclaimed_management(frame, length, vif);

    immutable ApOps ap_ops = ApOps(&ap_message, &ap_reset, &ap_service, &ap_deadline, &ap_running_vif, &ap_channel, &ap_transmit, &ap_receive, &ap_mgmt_tx, &ap_bridging);

    extern(C) uint urt_rw_ap_seconds()
        => cast(uint)(getTime().ticks / mtime_freq_hz);

    WifiVif ap_vif(ubyte slot)
        => cast(WifiVif)(WifiVif.ap + slot);

    Duration ap_poll_interval()
    {
        version (BekenNative)
        {
            // Station deletion is asynchronous. Check it within the
            // association retry window, until removal or request timeout.
            if (urt_rw_ap_rejoining())
                return 5.msecs;
        }
        return 1.seconds;
    }

    int ap_mgmt_tx(ubyte* frame, int length, int vif)
    {
        import urt.driver.wpa.beacon : is_for_ap;
        bool claimed;
        int result;
        if (length >= 24) foreach (ref ap; _aps)
        {
            if (ap.state != ApState.running)
                continue;
            // The library names the interface it last knew the sender on, which it may have left, and only one
            // for a broadcast.
            static if (wifi_max_aps > 1)
                immutable ours = is_for_ap(frame[0 .. length], ap.beacon[10 .. 16]);
            else
                immutable ours = ap.vif == vif;
            if (!ours)
                continue;
            claimed = true;
            if (manage_ap(ap, frame, length) != 0)
                result = -1;
        }
        return claimed ? result : unclaimed_management(frame, length, vif);
    }

    int manage_ap(ref AccessPoint ap, const(ubyte)* frame, int length)
    {
        if ((frame[0] & 0xfc) != 0x40)
        {
            if (!ap.max_clients)
                return 0;
            int result = urt_rw_ap_manage(ap.vif, frame, cast(ushort)length);
            auto at = getTime() + ap_poll_interval();
            if (!_ap_poll_at || at < _ap_poll_at)
            {
                _ap_poll_at = at;
                if (_ready_cb)
                    _ready_cb();
            }
            return result;
        }

        import urt.driver.wpa.beacon : matches_ap_probe;
        const(char)[] ssid = cast(const(char)[])ap.beacon[38 .. 38 + ap.beacon[37]];
        if (ap.hidden_ssid_length)
            ssid = ap.hidden_ssid[0 .. ap.hidden_ssid_length];
        if (!matches_ap_probe(frame[0 .. length], ssid, ap.hidden_ssid_length != 0))
            return 0;
        return urt_rw_ap_probe_reply(ap.vif, ap.beacon.ptr, ap.beacon_length, ap.tim_offset, frame + 10, ap.hidden_ssid.ptr, ap.hidden_ssid_length);
    }

    enum ApRejectReason : uint { full, add_pending, sdk_rejected, login_failed }

    extern(C) void urt_rw_ap_warn(ApRejectReason reason, uint detail)
    {
        // An unassociated client can keep retrying without a delay.
        static __gshared MonoTime[ApRejectReason.max + 1] next_warning;
        auto now = getTime();
        if (now < next_warning[reason])
            return;
        next_warning[reason] = now + 5.seconds;

        final switch (reason)
        {
            case ApRejectReason.full:
                writeWarning("BK7231 AP association refused. Disconnect an AP client. Slot limit=", detail);
                break;
            case ApRejectReason.add_pending:
                writeWarning("BK7231 AP association deferred while another client joins. Retry shortly.");
                break;
            case ApRejectReason.sdk_rejected:
                writeWarning("BK7231 AP association refused by the SDK. Check radio logs. Status=", detail);
                break;
            case ApRejectReason.login_failed:
                import urt.driver.wpa.fourway : wpa_handshake_reason_message;
                writeWarning("BK7231 AP refused a client. ", wpa_handshake_reason_message(cast(ushort)detail));
                break;
        }
    }

    extern(C) void urt_rw_ap_client(ubyte vif, ubyte station, const(ubyte)* mac, bool joined)
    {
        version (BekenNative)
        {
            if (!joined)
                _clients.leave(station);
            else foreach (ubyte slot, ref ap; _aps)
                if (ap.state == ApState.running && ap.vif == vif)
                    _clients.join(station, slot, mac[0 .. 6]);
        }
        push_event(WifiEventRecord(joined ? WifiEvent.ap_sta_connected : WifiEvent.ap_sta_disconnected, StaStatus.init, 0, mac[0 .. 6]));
    }

    version (BekenNative)
        extern(C) void urt_rw_ap_login_failed(ushort reason)
        {
            urt_rw_ap_warn(ApRejectReason.login_failed, reason);
        }

    extern(C) ubyte urt_rw_ap_peer_capacity();
    extern(C) int urt_rw_ap_start(ubyte vif, ubyte channel, ubyte* beacon, ushort length, ushort tim_offset, ubyte max_clients);
    extern(C) int urt_rw_ap_start_status(const(KeMsg)* message, ubyte* vif);
    version (BekenNative)
        extern(C) int urt_rw_ap_accept_clients();

    bool ap_message(KeMsg* m, OwRwMsg kind)
    {
        version (BekenNative)
        {
            if (kind == OwRwMsg.control_port_cfm)
                return ap_security.confirm_port();
            if (kind == OwRwMsg.key_add_cfm)
            {
                ubyte status;
                urt_rw_key_add_cfm(m, &status);
                immutable confirmed = ap_security.confirm_key(status);
                if (confirmed == ap_security.Confirmed.failed)
                    request_mac_reset();
                return confirmed != ap_security.Confirmed.uplink;
            }
        }
        if (ap_channel() && urt_rw_ap_station_message(m))
            return true;
        foreach (ubyte slot, ref ap; _aps)
        {
            switch (ap.state)
            {
                case ApState.adding:
                {
                    if (kind != OwRwMsg.add_if_cfm)
                        break;
                    ubyte status;
                    urt_rw_add_if_cfm(m, &status, &ap.vif);
                    if (status != 0 || urt_rw_ap_start(ap.vif, _ap_channel, ap.beacon.ptr, ap.beacon_length, ap.tim_offset, ap.max_clients) != 0)
                        request_mac_reset();
                    else
                    {
                        version (BekenNative)
                            ap_security.set_interface(slot, ap.vif);
                        ap_enter(ap, ApState.starting);
                    }
                    return true;
                }

                case ApState.starting:
                {
                    ubyte vif;
                    int status = urt_rw_ap_start_status(m, &vif);
                    if (status < 0)
                        break;
                    if (status == 0 && vif == ap.vif)
                    {
                        ap.state = ApState.running;
                        ap.notices = restart_notices;
                        ap.deadline = getTime();
                        _channel = _ap_channel;
                        push_event(WifiEventRecord(WifiEvent.ap_started, StaStatus.init, 0, (ubyte[6]).init, ap_vif(slot)));
                    }
                    else
                        request_mac_reset();
                    return true;
                }

                case ApState.stopping:
                case ApState.removing:
                {
                    int progress = urt_rw_ap_stop_progress(m);
                    if (!progress)
                        break;
                    version (BekenNative)
                        if (progress == 1 && _aps[slot ^ 1].state == ApState.running && urt_rw_ap_accept_clients() != 0)
                            progress = -1;
                    if (progress == 1 && ap.state == ApState.stopping && urt_rw_ap_remove_interface(ap.vif) == 0)
                        ap_enter(ap, ApState.removing);
                    else if (progress == 2 && ap.state == ApState.removing)
                        ap_stopped(slot);
                    else
                        request_mac_reset();
                    return true;
                }

                default:
                    break;
            }
        }
        return false;
    }

    void ap_enter(ref AccessPoint ap, ApState state)
    {
        ap.state = state;
        ap.deadline = getTime() + 2.seconds;
        if (_ready_cb)
            _ready_cb();
    }

    void ap_stopped(ubyte slot)
    {
        version (BekenNative)
        {
            ap_security.clear_security(slot);
            _clients.close(slot);
        }
        _aps[slot].state = ApState.idle;
        _aps[slot].deadline = MonoTime.init;
        push_event(WifiEventRecord(WifiEvent.ap_stopped, StaStatus.init, 0, (ubyte[6]).init, ap_vif(slot)));
    }

    void ap_reset()
    {
        // A reset discards queued events, so say it again for the ones that had just stopped.
        foreach (ubyte slot; 0 .. wifi_max_aps)
            ap_stopped(slot);
        version (BekenNative)
        {
            ap_security.clear_requests();
            _clients.clear();
        }
        _ap_poll_at = MonoTime.init;
    }

    // The library confirms a new interface without saying which one, so they are added one at a time.
    bool ap_changing()
    {
        foreach (ref ap; _aps)
            if (ap.state == ApState.adding || ap.state == ApState.starting || ap.state >= ApState.leaving)
                return true;
        return false;
    }

    void ap_service(MonoTime now)
    {
        bool running;
        foreach (ubyte slot, ref ap; _aps)
        {
            if (ap.deadline && now >= ap.deadline)
            {
                if (ap.state != ApState.running)
                {
                    firmware_timeout();
                    return;
                }
                immutable again = urt_rw_ap_disown_clients(ap.vif) && --ap.notices;
                ap.deadline = again ? now + restart_notice_interval : MonoTime.init;
            }
            version (BekenNative)
                if (ap.state == ApState.deriving && ap_security.derive_slice(slot))
                    ap.state = ApState.waiting;
            if (ap.state == ApState.waiting && !ap_changing())
            {
                if (urt_rw_ap_add_interface(&ap.beacon[10]) != 0)
                {
                    request_mac_reset();
                    return;
                }
                ap_enter(ap, ApState.adding);
            }
            if (ap.state == ApState.running && ap.stopping && !ap_changing())
            {
                ap_enter(ap, ApState.leaving);
                _ap_poll_at = now;
            }
            running |= ap.state == ApState.running || ap.state == ApState.leaving;
        }
        version (BekenNative)
            if (running && !ap_security.security_tick(now))
            {
                request_mac_reset();
                return;
            }
        if (!running || !_ap_poll_at || now < _ap_poll_at)
            return;

        int status = urt_rw_ap_poll();
        if (status < 0)
        {
            firmware_timeout();
            return;
        }
        _ap_poll_at = status ? now + ap_poll_interval() : MonoTime.init;
        foreach (ref ap; _aps)
        {
            if (ap.state != ApState.leaving)
                continue;
            status = urt_rw_ap_stop(ap.vif);
            if (status < 0)
                firmware_timeout();
            else if (status == 0)
                ap_enter(ap, ApState.stopping);
            else
                _ap_poll_at = now + 5.msecs;
            return;
        }
    }

    MonoTime ap_deadline()
    {
        MonoTime next = _ap_poll_at;
        version (BekenNative)
        {
            auto security = ap_security.security_deadline();
            if (security && (!next || security < next))
                next = security;
        }
        foreach (ref ap; _aps)
        {
            immutable due = ap.state == ApState.deriving || ((ap.state == ApState.waiting || (ap.state == ApState.running && ap.stopping)) && !ap_changing());
            auto at = due ? getTime() : ap.deadline;
            if (at && (!next || at < next))
                next = at;
        }
        return next;
    }

    ubyte ap_running_vif(ubyte slot)
        => _aps[slot].state == ApState.running ? _aps[slot].vif : no_vif;

    ubyte ap_channel()
    {
        foreach (ref ap; _aps)
            if (ap.state != ApState.idle)
                return _ap_channel;
        return 0;
    }

    version (BekenNative)
    {
        import urt.driver.four_address : FourAddress, is_announcement, Route;

        __gshared FourAddress!wifi_max_ap_clients _clients;

        bool ap_transmit(ubyte slot, const(ubyte)[] frame)
        {
            _clients.learn(slot, _clients.host, frame[6 .. 12]);
            return ap_send(slot, _clients.route(slot, _clients.host, frame[0 .. 6]), _clients.host, frame);
        }

        bool ap_send(ubyte slot, Route route, ubyte from, const(ubyte)[] frame)
        {
            immutable vif = ap_running_vif(slot);
            if (vif == no_vif)
                return false;
            bool sent;
            if (route.has_copies)
                foreach (ubyte client; 0 .. wifi_max_ap_clients)
                    if (_clients.sends(route, slot, from, client))
                        sent |= urt_rw_transfer_four_address(vif, client, frame.ptr, cast(uint)frame.length) == 0;
            if (route.air && ap_security.permit_tx(slot, frame))
                sent |= urt_rw_transfer(vif, cast(ubyte*)frame.ptr, cast(uint)frame.length) == 0;
            return sent;
        }

        void ap_bridging(ubyte station, bool encrypted)
        {
            immutable ap = _clients.access_point(station);
            if (ap < wifi_max_aps && (encrypted || !ap_security.secured(ap)))
                _clients.bridging(station);
        }

        // The MAC leaves frames between clients to the host. Returns whether the frame is also for this device.
        bool ap_receive(ubyte slot, const(ubyte)[] frame)
        {
            immutable station = urt_rw_rx_station();
            immutable ubyte[6] sender = _clients.bridges(station) ? *_clients.address(station) : frame[6 .. 12];
            if (!ap_security.permit_rx(slot, sender, frame))
                return false;
            urt_rw_ap_note_rx(sender.ptr);
            if (frame[0 .. 6] == _aps[slot].beacon[10 .. 16])
            {
                if (!_clients.bridges(station) || !is_announcement(frame, false))
                    return true;
                send_announcement(ap_running_vif(slot), station, sender, frame[0 .. 6], true);
                return false;
            }
            _clients.learn(slot, station, frame[6 .. 12]);
            immutable route = _clients.route(slot, station, frame[0 .. 6]);
            ap_send(slot, route, station, frame);
            return route.host;
        }
    }
    else
    {
        bool ap_transmit(ubyte slot, const(ubyte)[] frame)
        {
            immutable vif = ap_running_vif(slot);
            return vif != no_vif && urt_rw_transfer(vif, cast(ubyte*)frame.ptr, cast(uint)frame.length) == 0;
        }

        bool ap_receive(ubyte slot, const(ubyte)[] frame)
        {
            urt_rw_ap_note_rx(frame.ptr + 6);
            return true;
        }

        void ap_bridging(ubyte, bool)
        {
        }
    }
}

struct StaOps
{
    void function(KeMsg* m, OwRwMsg kind) nothrow @nogc message;
    void function() nothrow @nogc stop;
    void function() nothrow @nogc derive;
    void function() nothrow @nogc install_keys;
    void function() nothrow @nogc login_undelivered;
    void function(const(ubyte)[] eapol) nothrow @nogc eapol;
    bool function() nothrow @nogc vif_up;
    void function() nothrow @nogc start_failed;
    const(char)[] function(StaStatus status) nothrow @nogc status_message;
}

struct ApOps
{
    bool function(KeMsg* m, OwRwMsg kind) nothrow @nogc message;
    void function() nothrow @nogc reset;
    void function(MonoTime now) nothrow @nogc service;
    MonoTime function() nothrow @nogc deadline;
    ubyte function(ubyte slot) nothrow @nogc vif;
    ubyte function() nothrow @nogc channel;
    bool function(ubyte slot, const(ubyte)[] frame) nothrow @nogc transmit;
    bool function(ubyte slot, const(ubyte)[] frame) nothrow @nogc receive;
    int function(ubyte* frame, int length, int vif) nothrow @nogc mgmt_tx;
    void function(ubyte station, bool encrypted) nothrow @nogc bridging;
}

immutable StaOps sta_ops = StaOps(&sta_message, &sta_stop, &sta_derive_slice, &sta_install_held_keys, &sta_login_undelivered, &sta_receive_eapol, &sta_vif_up, &sta_start_failed, &sta_status_message);

bool mode_has_sta(WifiMode mode) pure
    => mode == WifiMode.sta || (wifi_supports_apsta && mode == WifiMode.apsta);

bool mode_has_ap(WifiMode mode) pure
    => mode == WifiMode.ap || (wifi_supports_apsta && mode == WifiMode.apsta);

enum uint max_frame = 1600;
enum uint max_raw_frame = 2346;
enum ubyte max_raw_rx_pending = 4;

enum ubyte no_vif = 0xFF;
enum ushort reason_deauth_leaving = 3;
enum ushort reason_too_many_stations = 5;
enum ushort status_too_many_stations = 17;

enum OwRwMsg : int
{
    other = 0,
    add_if_cfm,
    scanu_start_cfm,
    beacon_lose_ind,
    auth_fail_ind,
    assoc_fail_ind,
    disassoc_ind,
    connect_cfm,
    connect_ind,
    disconnect_ind,
    key_add_cfm,
    control_port_cfm,
    reset_cfm,
    config_cfm,
    channel_config_cfm,
    start_cfm,
}

enum StaState : ubyte
{
    offline,
    starting,
    idle,
    deriving,
    scanning,
    associating,
    keying,
    confirming,
    installing,
    control_port,
    connected,
}

struct HeldKey
{
    ubyte sta_idx, key_idx;
    ubyte[16] key;
    ubyte[6] rsc;
}

enum MacState : ubyte
{
    stopped,
    retry,
    leaving,
    reset_pending,
    reset,
    configure,
    channels,
    start,
    ready,
}

enum StaStatus : ubyte
{
    idle,
    vif_add_failed,
    unsupported_security,
    configuration_rejected,
    deriving_key,
    connecting,
    disconnected,
    scan_failed,
    network_not_found,
    connect_request_failed,
    connected,
    beacon_lost,
    auth_failed,
    association_refused,
    association_failed,
    login_failed,
    login_undelivered,
    key_install_failed,
    control_port_failed,
    firmware_timeout,
    mac_request_failed,
}

enum WifiAuth[7] scan_auths = [
    WifiAuth.open,
    WifiAuth.wep,
    WifiAuth.wpa_psk,
    WifiAuth.wpa_psk,
    WifiAuth.wpa2_psk,
    WifiAuth.wpa2_psk,
    WifiAuth.wpa2_psk,
];

struct StaScanResult
{
    ubyte[6] bssid;
    char[32] ssid;
    char on_channel;
    char channel;
    ushort beacon_int;
    ushort caps;
    int level;
    int security;
    ubyte[8] tsf;
    uint ie_len;
}

struct WifiLinkInfo
{
    byte rssi;
}

static assert(StaScanResult.sizeof == 64);
static assert(WifiLinkInfo.sizeof == 1);

struct KeMsg;

struct WifiEventRecord
{
    WifiEvent event;
    StaStatus status;
    ushort reason;
    ubyte[6] client;
    WifiVif ap;
}

struct EventQueue
{
nothrow @nogc:

    enum ubyte capacity = 16;

    bool empty() const pure => _count == 0;

    void clear()
    {
        _head = _count = 0;
    }

    bool push(WifiEventRecord event)
    {
        if (_count == capacity)
            return false;
        _events[(_head + _count) % capacity] = event;
        ++_count;
        return true;
    }

    WifiEventRecord pop()
    {
        WifiEventRecord event = _events[_head];
        _head = cast(ubyte)((_head + 1) % capacity);
        --_count;
        return event;
    }

private:
    WifiEventRecord[capacity] _events;
    ubyte _head;
    ubyte _count;
}

struct RawRxInfo
{
    byte rssi;
    ubyte channel;
}

alias MonitorDataCallback = extern(C) void function(ubyte* data, int len, WifiLinkInfo* info) nothrow @nogc;

immutable const(char)[][StaStatus.max + 1] sta_status_messages = [
    "idle",
    "vif add failed",
    "unsupported security",
    "configuration rejected",
    "deriving key",
    "connecting",
    "disconnected",
    "scan failed",
    "network not found",
    "connect request failed",
    "connected",
    "beacon lost",
    "auth failed",
    "association refused",
    "association failed",
    "WPA2 login failed, check the password",
    "last login message not delivered",
    "key install failed",
    "control port failed",
    "firmware timeout; recovering MAC",
    "MAC request failed; recovering",
];

__gshared
{
    MonoTime _deadline;
    uint _service_epoch;
    MacState _mac_state;
    WifiMode _mode;
    bool _initialized;
    bool _open;
    bool _servicing;
    bool _scanning;
    ubyte _channel;

    const(StaOps)* _sta_ops;
    const(ApOps)* _ap_ops;

    StaState _sta_state;
    StaStatus _sta_status;
    byte _rssi;
    ubyte _sta_vif;

    EventQueue _events;
    uint _event_drops;
    WifiEventCallback _event_cb;
    WifiReadyCallback _ready_cb;

    WifiRxCallback _rx_cb;
    uint _rx_drops;
    bool _rx_pending;

    WifiRawRxCallback _raw_rx_cb;
    Page* _raw_rx_head;
    Page* _raw_rx_tail;
    Page* _raw_rx_free;
    uint _raw_rx_epoch;
    uint _raw_rx_drops;
    bool _tapping;
}

__gshared
{
    WpaStaSupplicant _supp;
    ubyte _sta_ap_idx;
    ubyte _key_pending;
    ubyte _logins_unsent;
    ubyte _held_key_count;
    HeldKey[2] _held_keys;
    ubyte[32] _sta_ssid_buf;
    ubyte _sta_ssid_len;
    ubyte[64] _sta_pass_buf;
    ubyte _sta_pass_len;
    ubyte[6] _sta_bssid;
    bool _sta_four_address;
    version (BekenNative)
        Uplink _uplink;
    ubyte _announcements;
    MonoTime _announce_at;
}

extern(C) nothrow @nogc
{
    ubyte bk_wlan_get_scan_ap_result_numbers();
    void bk_wlan_get_scan_ap_result(StaScanResult* table, ubyte count);
    int bk_wlan_set_channel(int channel);
    void urt_rw_monitor_start(ubyte channel);
    void urt_rw_tap(bool enable);
    int bk_wlan_stop_monitor();
    void bk_wlan_register_monitor_cb(MonitorDataCallback fn);
    void wifi_get_mac_address(char* mac, ubyte role);

    int urt_rw_receive();
    void ke_evt_core_scheduler();
    void ke_evt_none_core_scheduler();
    void rxl_cntrl_evt(int dummy);
    version (BekenNative)
    {
        uint drv_model_init();
        void sctrl_init();
        void radio_icu_init();
        void cal_init();
        void mpb_init();
        void bk_wlan_user_set_rf_wakeup();
        void bk_wlan_user_reset_rf_wakeup();
        void ps_set_mac_reset_prevent();
        void ps_clear_mac_reset_prevent();
        uint manual_cal_load_adc_cali_flash();
        uint manual_cal_load_temp_tag_flash();
    }
    void gpio_init();
    void saradc_init();
    void sctrl_sta_ps_init();
    void mr_kmsg_init();

    uint cfg_param_init();
    version (BK7231N)
        void manual_cal_load_bandgap_calm();
    void rwnxl_init();
    void calibration_main();
    uint manual_cal_load_txpwr_tab_flash();
    uint manual_cal_load_default_txpwr_tab(uint is_ready_flash);
    void manual_cal_load_lpf_iq_tag_flash();
    void manual_cal_load_xtal_tag_flash();
    void rwnx_cal_initial_calibration();

    int urt_rw_mac_step(uint step);
    void urt_rw_mac_quiesce();
    int urt_rw_add_if(const(ubyte)* mac);
    int urt_rw_scan(ubyte vif_idx, const(ubyte)* ssid, ubyte ssid_len);
    int urt_rw_transfer(ubyte vif_idx, ubyte* buf, uint len);
    int urt_rw_send_login(ubyte vif_idx, ubyte* buf, uint len);
    byte urt_rw_get_rssi();
    int urt_rw_connect(ubyte vif_idx, const(ubyte)* ssid, ubyte ssid_len, const(ubyte)* bssid, const(ubyte)* ie, ushort ie_len, int psk, byte* rssi, ubyte* channel);
    int urt_rw_disconnect(ubyte vif_idx, ushort reason);
    int urt_rw_key_add_ccmp(ubyte vif_idx, ubyte sta_idx, ubyte key_idx, const(ubyte)* key, ubyte len, const(ubyte)* rsc);
    int urt_rw_control_port(ubyte sta_idx, int open);
    version (BekenNative)
    {
        int urt_rw_transfer_four_address(ubyte vif_idx, ubyte sta_idx, const(ubyte)* buf, uint len);
        ubyte urt_rw_rx_station();
        bool urt_rw_rx_four_address();
    }
    int urt_rw_classify(const(KeMsg)* m);
    void urt_rw_add_if_cfm(const(KeMsg)* m, ubyte* status, ubyte* vif_idx);
    void urt_rw_scanu_start_cfm(const(KeMsg)* m, ubyte* status, ubyte* vif_idx);
    void urt_rw_connect_cfm(const(KeMsg)* m, ubyte* status);
    void urt_rw_connect_ind(const(KeMsg)* m, ushort* status, ubyte* vif_idx, ubyte* ap_idx, ubyte* bssid);
    void urt_rw_disconnect_ind(const(KeMsg)* m, ubyte* vif_idx, ushort* reason);
    void urt_rw_fail_ind(const(KeMsg)* m, ushort* status);
    void urt_rw_key_add_cfm(const(KeMsg)* m, ubyte* status);
    int rwm_raw_frame_with_cb(ubyte* buffer, int len, void* cb, void* param);
}

void ethernet_input(uint iface, Page* pages)
{
    if (!pages)
        return;

    Page* frame_page = pages;
    if (pages.next)
    {
        size_t length;
        for (Page* page = pages; page; page = page.next)
            length += page.length;
        frame_page = length <= max_frame ? page_alloc(length, ubyte.alignof) : null;
        if (frame_page)
        {
            ubyte* output = cast(ubyte*)frame_page.data.ptr;
            for (Page* page = pages; page; page = page.next)
            {
                memcpy(output, page.data.ptr, page.length);
                output += page.length;
            }
        }
        free_pages(pages);
    }

    ubyte slot = wifi_max_aps;
    if (_ap_ops)
        for (slot = 0; slot < wifi_max_aps && iface != _ap_ops.vif(slot);)
            ++slot;
    immutable bool ap = slot < wifi_max_aps;
    immutable vif = ap ? cast(WifiVif)(WifiVif.ap + slot) : WifiVif.sta;
    immutable bool sta = _sta_state >= StaState.keying && iface == _sta_vif;
    if (!frame_page || frame_page.length < 14 || frame_page.length > max_frame || _mac_state != MacState.ready || (!ap && !sta))
    {
        if (frame_page)
            page_free(frame_page);
        ++_rx_drops;
        return;
    }

    const(ubyte)[] frame = cast(const(ubyte)[])frame_page.data;
    _rssi = urt_rw_get_rssi();
    if (ap)
    {
        if (!_ap_ops.receive(slot, frame))
        {
            page_free(frame_page);
            return;
        }
    }
    if (sta && frame[12] == 0x88 && frame[13] == 0x8E)
        _sta_ops.eapol(frame[14 .. $]);
    else if (_rx_cb && (ap || _sta_state == StaState.connected))
    {
        version (BekenNative)
            immutable wanted = ap || !_sta_four_address || uplink_receive(frame);
        else
            enum wanted = true;
        if (wanted)
            _rx_cb(Wifi(0), vif, frame);
    }
    else
        ++_rx_drops;

    page_free(frame_page);
}

void free_pages(Page* pages)
{
    while (pages)
    {
        Page* next = pages.next;
        pages.next = null;
        page_free(pages);
        pages = next;
    }
}

RawRxInfo* raw_rx_info(Page* page)
    => cast(RawRxInfo*)(cast(ubyte*)page.data.ptr - RawRxInfo.sizeof);

bool prepare_raw_rx_pages()
{
    release_raw_rx_pages();
    foreach (_; 0 .. max_raw_rx_pending)
    {
        Page* page = page_alloc(max_raw_frame, ubyte.alignof, RawRxInfo.sizeof);
        if (!page)
            break;
        page.next = _raw_rx_free;
        _raw_rx_free = page;
    }
    return _raw_rx_free !is null;
}

Page* take_raw_rx_page()
{
    auto guard = irq_critical();
    Page* page = _raw_rx_free;
    if (page)
    {
        _raw_rx_free = page.next;
        page.next = null;
    }
    return page;
}

void release_raw_rx_page(Page* page)
{
    auto guard = irq_critical();
    page.next = _raw_rx_free;
    _raw_rx_free = page;
}

Page* pop_raw_rx()
{
    auto guard = irq_critical();
    Page* page = _raw_rx_head;
    if (page)
    {
        _raw_rx_head = page.next;
        page.next = null;
        if (!_raw_rx_head)
            _raw_rx_tail = null;
    }
    return page;
}

void discard_raw_rx()
{
    Page* page;
    while ((page = pop_raw_rx()) !is null)
        release_raw_rx_page(page);
}

void release_raw_rx_pages()
{
    Page* pages;
    {
        auto guard = irq_critical();
        ++_raw_rx_epoch;
        if (_raw_rx_tail)
        {
            _raw_rx_tail.next = _raw_rx_free;
            pages = _raw_rx_head;
        }
        else
            pages = _raw_rx_free;
        _raw_rx_head = null;
        _raw_rx_tail = null;
        _raw_rx_free = null;
    }
    free_pages(pages);
}

// Monitor mode owns the radio, but raw frames can also be copied beside an access point or station.
void update_tap()
{
    version (BekenNative)
    {
        immutable tap = _raw_rx_cb && (mode_has_sta(_mode) || mode_has_ap(_mode));
        if (_mac_state != MacState.ready || tap == _tapping)
            return;
        if (!tap)
            stop_tap();
        else if (prepare_raw_rx_pages())
        {
            _tapping = true;
            urt_rw_tap(true);
        }
        else
            writeWarning("BK7231 cannot monitor. Free some memory, then set monitor again.");
    }
}

void stop_tap()
{
    if (!_tapping)
        return;
    _tapping = false;
    version (BekenNative)
        urt_rw_tap(false);
    release_raw_rx_pages();
}

extern(C) void monitor_callback(ubyte* data, int len, WifiLinkInfo* info)
{
    if (Page* page = raw_rx_page(data ? len : 0))
    {
        (cast(ubyte[])page.data)[] = data[0 .. len];
        queue_raw_rx(page, info ? info.rssi : 0);
    }
}

version (BekenNative)
{
    // The vendor's rx_pbd
    struct RxBuffer
    {
        enum length = 512;
        enum ushort last = 1, done = 2;

        uint pattern;
        const(RxBuffer)* next;
        const(ubyte)* data;
        const(ubyte)* end;
        ushort status;
        ushort reserved;
    }

    extern(C) void urt_raw_rx_frame(const(RxBuffer)* first, uint length, byte rssi)
    {
        Page* page = raw_rx_page(is_complete(first, length) ? length : 0);
        if (!page)
            return;
        auto rest = cast(ubyte[])page.data;
        for (; rest.length; first = first.next)
        {
            immutable used = rest.length < RxBuffer.length ? rest.length : RxBuffer.length;
            rest[0 .. used] = first.data[0 .. used];
            rest = rest[used .. $];
        }
        queue_raw_rx(page, rssi);
    }

    // Past a frame's last buffer, the chain goes on into the next frame.
    bool is_complete(const(RxBuffer)* buffer, uint length)
    {
        for (uint held = RxBuffer.length; buffer && (buffer.status & RxBuffer.done) && held < max_raw_frame + RxBuffer.length; held += RxBuffer.length)
        {
            if (buffer.status & RxBuffer.last)
                return length <= held;
            buffer = buffer.next;
        }
        return false;
    }
}

/// Null, counted as a drop, when the frame cannot be captured.
Page* raw_rx_page(uint length)
{
    Page* page = _open && (_tapping || _mode == WifiMode.monitor) && _raw_rx_cb && length && length <= max_raw_frame ? take_raw_rx_page() : null;
    if (page)
        page.length = cast(ushort)length;
    else
    {
        ++_raw_rx_drops;
        if (_ready_cb)
            _ready_cb();
    }
    return page;
}

void queue_raw_rx(Page* page, byte rssi)
{
    RawRxInfo* rx_info = raw_rx_info(page);
    rx_info.rssi = rssi;
    rx_info.channel = _channel;
    {
        auto guard = irq_critical();
        if (_raw_rx_tail)
            _raw_rx_tail.next = page;
        else
            _raw_rx_head = page;
        _raw_rx_tail = page;
    }
    if (_ready_cb)
        _ready_cb();
}

const(char)[] sta_status_message(StaStatus status)
    => sta_status_messages[status];

WifiAuth scan_auth(int security)
    => cast(uint)security < scan_auths.length ? scan_auths[security] : WifiAuth.wpa_wpa2_psk;

public MonoTime wifi_hw_service_deadline(ubyte port)
{
    if (!_open)
        return MonoTime.init;
    MonoTime next = _deadline;
    version (BekenNative)
    {
        import urt.driver.vendor_tasks : next_task_deadline;

        immutable task = next_task_deadline();
        if (task != ulong.max && (!next || task < next.ticks))
            next = task ? MonoTime(task) : getTime();
        MonoTime radio = radio_deadline();
        if (radio && (!next || radio < next))
            next = radio;
        if (_announce_at && (!next || _announce_at < next))
            next = _announce_at;
    }
    if (_ap_ops)
    {
        MonoTime ap = _ap_ops.deadline();
        if (ap && (!next || ap < next))
            return ap;
    }
    return next;
}

void arm_deadline(Duration timeout)
{
    _deadline = getTime() + timeout;
    if (_ready_cb)
        _ready_cb();
}

void mac_submit_step()
{
    if (urt_rw_mac_step(_mac_state - MacState.reset) == 0)
        arm_deadline(2.seconds);
    else
    {
        request_mac_reset();
        _sta_status = StaStatus.mac_request_failed;
    }
}

void mac_start()
{
    version (BekenNative)
        bk_wlan_user_set_rf_wakeup();
    _mac_state = MacState.reset;
    mac_submit_step();
}

void request_mac_reset()
{
    if (_mac_state != MacState.reset_pending && _mac_state != MacState.leaving)
        _events.clear();
    _mac_state = MacState.reset_pending;
    if (_ready_cb)
        _ready_cb();
}

void mac_reset()
{
    stop_tap();
    version (BekenNative)
    {
        // Temperature sampling can gate the modem clock even with no
        // station. Hold it through the reset handshake and queue flush.
        ps_set_mac_reset_prevent();
        bk_wlan_user_set_rf_wakeup();
    }
    urt_rw_mac_quiesce();
    version (BekenNative)
    {
        ps_clear_mac_reset_prevent();
        bk_wlan_user_reset_rf_wakeup();
        clear_power();
    }
    ++_service_epoch;
    _mac_state = _open ? MacState.retry : MacState.stopped;
    _sta_vif = no_vif;
    if (_scanning)
        finish_scan(false);
    _rx_pending = 0;
    if (_sta_ops)
        _sta_ops.stop();
    _rssi = 0;
    if (_sta_state >= StaState.idle)
        push_event(WifiEventRecord(WifiEvent.sta_stopped));
    _sta_state = StaState.offline;
    if (_ap_ops)
        _ap_ops.reset();
    _deadline = MonoTime.init;
    if (_open)
        arm_deadline(1.seconds);
}

void finish_scan(bool success)
{
    _deadline = MonoTime.init;
    _scanning = false;
    version (BekenNative)
    {
        if (!success)
            _scan.clear();
    }
    push_event(WifiEventRecord(success ? WifiEvent.scan_done : WifiEvent.scan_failed));
}

void firmware_timeout()
{
    request_mac_reset();
    _sta_status = StaStatus.firmware_timeout;
    if (_sta_state >= StaState.deriving)
        push_event(WifiEventRecord(WifiEvent.sta_disconnected, _sta_status));
    mac_reset();
}

void stop_sta()
{
    // A reset would discard the goodbye before it is sent, and the network would keep the station's place.
    if (_sta_state >= StaState.keying && _mac_state == MacState.ready && urt_rw_disconnect(_sta_vif, reason_deauth_leaving) == 0)
    {
        _events.clear();
        _mac_state = MacState.leaving;
        arm_deadline(200.msecs);
    }
    else if (_sta_state != StaState.offline && _mac_state != MacState.leaving)
        request_mac_reset();
    if (_sta_ops)
        _sta_ops.stop();
    _sta_state = _sta_state >= StaState.idle ? StaState.idle : StaState.offline;
    _rssi = 0;
}

void sta_left(ubyte vif)
{
    if (vif == _sta_vif)
        request_mac_reset();
}

void sta_stop()
{
    _supp.disconnected(reason_deauth_leaving);
    forget_keys();
}

void sta_receive_eapol(const(ubyte)[] eapol)
{
    _supp.receive_eapol(eapol);
}

bool sta_vif_up()
{
    if (_sta_state != StaState.offline)
        return true;
    ubyte[6] mac = void;
    wifi_get_mac_address(cast(char*)mac.ptr, bk_role_sta);
    if (urt_rw_add_if(mac.ptr) != 0)
        return false;
    _sta_state = StaState.starting;
    arm_deadline(2.seconds);
    return true;
}

void sta_derive_slice()
{
    import urt.driver.bk7231.timer : mtime_read;
    enum ulong slice_ticks = 26_000_000 / 1000 * 4;
    ulong until = mtime_read() + slice_ticks;
    bool done;
    do
        done = _supp.pmk_step(8);
    while (!done && mtime_read() < until);
    if (!done)
        return;

    _sta_status = StaStatus.connecting;
    if (!sta_scan())
        sta_failed(StaStatus.scan_failed, 0);
}

bool sta_scan()
{
    if (urt_rw_scan(_sta_vif, _sta_ssid_buf.ptr, _sta_ssid_len) != 0)
    {
        _sta_state = StaState.idle;
        _sta_status = StaStatus.scan_failed;
        return false;
    }
    arm_deadline(10.seconds);
    _sta_state = StaState.scanning;
    return true;
}

void sta_join()
{
    ubyte[6] mac = void;
    bool psk = _supp.profile.key_mgmt == WpaKeyMgmt.wpa2_psk;
    wifi_get_mac_address(cast(char*)mac.ptr, bk_role_sta);
    forget_keys();
    _supp.begin_association(mac, psk ? wpa2_psk_ccmp_rsn_ie[] : null);

    bool any_bssid = true;
    foreach (b; _sta_bssid)
        any_bssid &= b == 0;
    const(ubyte)* bssid = any_bssid ? null : _sta_bssid.ptr;
    const(ubyte)* ie = psk ? wpa2_psk_ccmp_rsn_ie.ptr : null;
    ushort ie_length = psk ? cast(ushort)wpa2_psk_ccmp_rsn_ie.length : 0;
    int rc = urt_rw_connect(_sta_vif, _sta_ssid_buf.ptr, _sta_ssid_len, bssid, ie, ie_length, psk, &_rssi, &_channel);
    if (rc != 0)
    {
        StaStatus status = rc == -2 ? StaStatus.network_not_found : StaStatus.connect_request_failed;
        sta_failed(status, 0);
        return;
    }
    _sta_state = StaState.associating;
    arm_deadline(15.seconds);
}

// Networks answer a wrong password by dropping the station.
StaStatus dropped_status()
    => _sta_state == StaState.keying && _supp.profile.key_mgmt == WpaKeyMgmt.wpa2_psk ? StaStatus.login_failed : StaStatus.disconnected;

void sta_failed(StaStatus status, ushort reason)
{
    request_mac_reset();
    _supp.disconnected(reason);
    _sta_state = StaState.idle;
    _rssi = 0;
    forget_keys();
    _sta_status = status;
    push_event(WifiEventRecord(WifiEvent.sta_disconnected, status, reason));
}

void sta_start_failed()
{
    _sta_state = StaState.offline;
    _rssi = 0;
    _mode = WifiMode.none;
    _sta_status = StaStatus.vif_add_failed;
    push_event(WifiEventRecord(WifiEvent.sta_start_failed, _sta_status));
}

bool sta_send_eapol(const(ubyte)[] eapol)
{
    if (_sta_vif == no_vif || eapol.length > wpa_max_eapol_len)
        return false;
    ubyte[14 + wpa_max_eapol_len] frame = void;
    frame[0 .. 6] = _supp.fourway.bssid[];
    frame[6 .. 12] = _supp.own_mac[];
    frame[12] = 0x88;
    frame[13] = 0x8E;
    frame[14 .. 14 + eapol.length] = eapol[];
    if (urt_rw_send_login(_sta_vif, frame.ptr, cast(uint)(eapol.length + 14)) != 0)
        return false;
    ++_logins_unsent;
    if (_sta_state == StaState.confirming)
        arm_deadline(3.seconds);
    return true;
}

extern(C) void urt_wifi_login_sent(bool delivered)
{
    // A MAC reset retires the messages of the association it ends.
    if (!_logins_unsent)
        return;
    if (!--_logins_unsent && delivered && _sta_state == StaState.confirming)
        _sta_ops.install_keys();
}

void sta_login_undelivered()
{
    urt_rw_disconnect(_sta_vif, reason_deauth_leaving);
    sta_failed(StaStatus.login_undelivered, 0);
}

bool sta_install_pairwise(const(ubyte)[] tk, const(ubyte)[] rsc)
    => sta_install_key(_sta_ap_idx, 0, tk, rsc);

bool sta_install_group(ubyte key_idx, const(ubyte)[] gtk, const(ubyte)[] rsc)
    => sta_install_key(no_vif, key_idx, gtk, rsc);

// A frame is encrypted if the key is there when it leaves. The network cannot read an encrypted login message
// until its own side is done, so the keys wait until the last one has been delivered.
bool sta_install_key(ubyte sta_idx, ubyte key_idx, const(ubyte)[] key, const(ubyte)[] rsc)
{
    if (key.length != 16 || rsc.length != 6)
        return false;
    if (_sta_state != StaState.keying)
        return sta_add_key(sta_idx, key_idx, key.ptr, rsc.ptr);
    if (_held_key_count == _held_keys.length)
        return false;
    _held_keys[_held_key_count++] = HeldKey(sta_idx, key_idx, key[0 .. 16], rsc[0 .. 6]);
    return true;
}

void sta_install_held_keys()
{
    _sta_state = StaState.installing;
    foreach (ref k; _held_keys[0 .. _held_key_count])
    {
        if (sta_add_key(k.sta_idx, k.key_idx, k.key.ptr, k.rsc.ptr))
            continue;
        urt_rw_disconnect(_sta_vif, reason_deauth_leaving);
        sta_failed(StaStatus.key_install_failed, 0);
        return;
    }
    _held_keys = _held_keys.init;
    _held_key_count = 0;
}

void forget_keys()
{
    _key_pending = 0;
    _logins_unsent = 0;
    _held_keys = _held_keys.init;
    _held_key_count = 0;
}

bool sta_add_key(ubyte sta_idx, ubyte key_idx, const(ubyte)* key, const(ubyte)* rsc)
{
    if (urt_rw_key_add_ccmp(_sta_vif, sta_idx, key_idx, key, 16, rsc) != 0)
        return false;
    version (BekenNative)
        ap_security.expect_uplink_key();
    ++_key_pending;
    arm_deadline(2.seconds);
    return true;
}

bool sta_auth_done(ushort reason)
{
    if (reason != 0)
    {
        writeDebug("wifi: sta auth failed reason=", reason);
        urt_rw_disconnect(_sta_vif, reason);
        sta_failed(StaStatus.auth_failed, reason);
        return true;
    }
    if (_held_key_count)
    {
        // The network asks again when the message was lost.
        _sta_state = StaState.confirming;
        arm_deadline(3.seconds);
        return true;
    }
    return sta_auth_complete();
}

bool sta_auth_complete()
{
    if (urt_rw_control_port(_sta_ap_idx, 1) != 0)
    {
        urt_rw_disconnect(_sta_vif, reason_deauth_leaving);
        sta_failed(StaStatus.control_port_failed, 0);
        return false;
    }
    _sta_state = StaState.control_port;
    arm_deadline(2.seconds);
    return true;
}

void sta_connected()
{
    _sta_state = StaState.connected;
    _sta_status = StaStatus.connected;
    _deadline = MonoTime.init;
    version (BekenNative)
    {
        _uplink = Uplink.init;
        _announcements = _sta_four_address ? 4 : 0;
        _announce_at = _sta_four_address ? getTime() : MonoTime.init;
    }
    push_event(WifiEventRecord(WifiEvent.sta_connected));
}

version (BekenNative)
{
    import urt.driver.four_address : announcement, is_announcement, Uplink;

    // An access point only learns that a client bridges from a four-address frame, and may still be finishing the login
    // when this one arrives. It answers in kind if it is ours. The type is for experiments, so others ignore it.
    void announce(MonoTime now)
    {
        _announce_at = MonoTime.init;
        if (_sta_state != StaState.connected || !_announcements || _uplink.repeats)
            return;
        if (--_announcements)
            _announce_at = now + 300.msecs;
        send_announcement(_sta_vif, _sta_ap_idx, _supp.fourway.bssid, _supp.own_mac, false);
    }

    void send_announcement(ubyte vif, ubyte station, ref const ubyte[6] to, ref const ubyte[6] from, bool reply)
    {
        const frame = announcement(to, from, reply);
        urt_rw_transfer_four_address(vif, station, frame.ptr, frame.length);
    }

    uint uplink_clock()
        => cast(uint)(getTime().ticks / (mtime_freq_hz / 1000));

    // Returns whether to pass the frame on.
    bool uplink_receive(const(ubyte)[] frame)
    {
        immutable four = urt_rw_rx_four_address();
        if (_uplink.bridges && four && frame[0 .. 6] == _supp.own_mac[] && frame[6 .. 12] == _supp.fourway.bssid[] && is_announcement(frame, true))
        {
            _uplink.repeats = true;
            return false;
        }
        return !(frame[0] & 1) || !_uplink.copied(frame, four, uplink_clock());
    }

    // Whether an ordinary broadcast is a copy, or the station's own coming back.
    extern(C) bool urt_ignores_broadcast(ubyte station, const(ubyte)* source)
        => _sta_four_address && _sta_state == StaState.connected && station == _sta_ap_idx
            && _uplink.spare(source[0 .. 6], uplink_clock());

    extern(C) void urt_four_address_heard(ubyte station, bool encrypted)
    {
        if (_sta_state == StaState.connected && station == _sta_ap_idx)
        {
            if (!_sta_four_address || (!encrypted && _supp.profile.key_mgmt == WpaKeyMgmt.wpa2_psk))
                return;
            _uplink.bridges = true;
        }
        else if (_ap_ops)
            _ap_ops.bridging(station, encrypted);
    }
}

bool mac_confirmation(OwRwMsg kind)
{
    if (kind < OwRwMsg.reset_cfm)
        return false;
    if (_mac_state >= MacState.reset && _mac_state <= MacState.start && kind == OwRwMsg.reset_cfm + _mac_state - MacState.reset)
    {
        if (++_mac_state == MacState.ready)
        {
            version (BekenNative)
                if (_mode == WifiMode.none)
                    bk_wlan_user_reset_rf_wakeup();
            _deadline = MonoTime.init;
            if (mode_has_sta(_mode) && !_sta_ops.vif_up())
                _sta_ops.start_failed();
            update_tap();
        }
        else
            mac_submit_step();
    }
    return true;
}

extern(C) void urt_wifi_message(KeMsg* m)
{
    if (_mac_state == MacState.reset_pending || !_open)
        return;
    OwRwMsg kind = cast(OwRwMsg)urt_rw_classify(m);
    if (mac_confirmation(kind))
        return;
    if (_mac_state == MacState.leaving && kind == OwRwMsg.disconnect_ind)
    {
        ushort reason;
        ubyte vif;
        urt_rw_disconnect_ind(m, &vif, &reason);
        sta_left(vif);
    }
    if (_mac_state != MacState.ready)
        return;
    if (_ap_ops && _ap_ops.message(m, kind))
        return;
    if (kind == OwRwMsg.scanu_start_cfm && _scanning)
    {
        ubyte status, vif;
        urt_rw_scanu_start_cfm(m, &status, &vif);
        if (vif == no_vif)
        {
            finish_scan(status == 0);
            return;
        }
    }
    if (_sta_ops)
        _sta_ops.message(m, kind);
}

void sta_message(KeMsg* m, OwRwMsg kind)
{
    switch (kind)
    {
        case OwRwMsg.add_if_cfm:
        {
            if (_sta_state != StaState.starting)
                break;
            ubyte status, idx;
            urt_rw_add_if_cfm(m, &status, &idx);
            _deadline = MonoTime.init;
            if (status == 0)
            {
                _sta_vif = idx;
                _sta_state = StaState.idle;
                if (mode_has_sta(_mode))
                    push_event(WifiEventRecord(WifiEvent.sta_started));
            }
            else
                sta_start_failed();
            break;
        }
        case OwRwMsg.scanu_start_cfm:
        {
            ubyte status, vif;
            urt_rw_scanu_start_cfm(m, &status, &vif);
            if (_sta_state == StaState.scanning && vif == _sta_vif)
            {
                if (status == 0)
                    sta_join();
                else
                    sta_failed(StaStatus.scan_failed, status);
            }
            break;
        }
        case OwRwMsg.beacon_lose_ind:
            if (_sta_state >= StaState.keying)
                sta_failed(StaStatus.beacon_lost, 0);
            break;
        case OwRwMsg.auth_fail_ind:
        {
            ushort status;
            urt_rw_fail_ind(m, &status);
            if (_sta_state == StaState.associating)
            {
                StaStatus failure = status == reason_too_many_stations ? StaStatus.association_refused : StaStatus.auth_failed;
                sta_failed(failure, status);
            }
            break;
        }
        case OwRwMsg.assoc_fail_ind:
        {
            ushort status;
            urt_rw_fail_ind(m, &status);
            if (_sta_state == StaState.associating)
            {
                StaStatus failure = status == status_too_many_stations ? StaStatus.association_refused : StaStatus.association_failed;
                sta_failed(failure, status);
            }
            break;
        }
        case OwRwMsg.disassoc_ind:
        {
            ushort status;
            urt_rw_fail_ind(m, &status);
            if (_sta_state >= StaState.keying)
                sta_failed(dropped_status(), status);
            break;
        }
        case OwRwMsg.connect_cfm:
        {
            ubyte status;
            urt_rw_connect_cfm(m, &status);
            if (status != 0 && _sta_state == StaState.associating)
                sta_failed(StaStatus.connect_request_failed, status);
            break;
        }
        case OwRwMsg.connect_ind:
        {
            ushort status;
            ubyte vif, ap_idx;
            ubyte[6] bssid = void;
            urt_rw_connect_ind(m, &status, &vif, &ap_idx, bssid.ptr);
            if (vif != _sta_vif || _sta_state != StaState.associating)
                break;
            if (status != 0)
            {
                writeDebug("wifi: sta assoc failed status=", status);
                sta_failed(StaStatus.association_failed, status);
                break;
            }
            _sta_ap_idx = ap_idx;
            _sta_state = StaState.keying;
            arm_deadline(10.seconds);
            _supp.associated(bssid);
            break;
        }
        case OwRwMsg.disconnect_ind:
        {
            ushort reason;
            ubyte vif;
            urt_rw_disconnect_ind(m, &vif, &reason);
            writeDebug("wifi: sta disconnect ind reason=", reason);
            if (vif == _sta_vif && _sta_state >= StaState.associating)
                sta_failed(dropped_status(), reason);
            break;
        }
        case OwRwMsg.key_add_cfm:
        {
            ubyte status;
            urt_rw_key_add_cfm(m, &status);
            if (_key_pending == 0 || (_sta_state != StaState.installing && _sta_state != StaState.connected))
                break;
            --_key_pending;
            if (_sta_state == StaState.connected)
            {
                _deadline = MonoTime.init;
                _supp.fourway.group_key_installed(status == 0);
            }
            else if (status != 0)
            {
                urt_rw_disconnect(_sta_vif, reason_deauth_leaving);
                sta_failed(StaStatus.key_install_failed, status);
            }
            else if (_key_pending == 0)
                sta_auth_complete();
            break;
        }
        case OwRwMsg.control_port_cfm:
            if (_sta_state == StaState.control_port)
                sta_connected();
            break;
        default:
            break;
    }
}

void push_event(WifiEventRecord event)
{
    if (!_events.push(event))
        ++_event_drops;
    else if (_ready_cb)
        _ready_cb();
}

uint take_drop_count(ref uint count)
{
    auto guard = irq_critical();
    uint result = count;
    count = 0;
    return result;
}

bool needs_service_wake()
    => _mac_state == MacState.reset_pending || wifi_hw_service_deadline(0) || _rx_pending || _raw_rx_head || !_events.empty || _sta_state == StaState.deriving;

extern(C) int ethernetif_init(void* netif)
    => 0;

extern(C) int lwip_netif_init(void* netif)
    => 0;

extern(C) int lwip_netif_uap_init(void* netif)
    => 0;

// The vendor invokes this wake from interrupt context, so it may only signal service.
extern(C) void __wrap_app_set_sema()
{
    version (BekenNative)
    {
        import urt.driver.bk7231.ble : controller_wake;
        if (!_open)
            controller_wake();
    }
    if (_ready_cb)
        _ready_cb();
}

extern(C) void __wrap_bmsg_null_sender()
{
    if (_ready_cb)
        _ready_cb();
}

// The MAC sends this for each batch it receives, and again itself while frames are left, so one flag loses none.
extern(C) void __wrap_bmsg_rx_sender(void*)
{
    _rx_pending = true;
    if (_ready_cb)
        _ready_cb();
}

extern(C) int __wrap_bmsg_is_empty()
    => _rx_pending ? 0 : 1;

extern(C) void urt_log_vendor(const(char)* msg, size_t len) nothrow @nogc
{
    const(char)[] s = msg[0 .. len];
    while (s.length && (s[$-1] == '\r' || s[$-1] == '\n'))
        s = s[0 .. $-1];
    if (s.length)
        writeDebug(s);
}

unittest
{
    EventQueue events;
    foreach (i; 0 .. EventQueue.capacity)
    {
        WifiEventRecord event = WifiEventRecord(WifiEvent.sta_disconnected, StaStatus.disconnected, cast(ushort)i);
        assert(events.push(event));
    }
    assert(!events.push(WifiEventRecord(WifiEvent.scan_done)));

    foreach (i; 0 .. EventQueue.capacity)
    {
        WifiEventRecord event = events.pop();
        assert(event.event == WifiEvent.sta_disconnected);
        assert(event.status == StaStatus.disconnected);
        assert(event.reason == i);
    }
    assert(events.empty);

    assert(events.push(WifiEventRecord(WifiEvent.scan_done)));
    assert(events.pop().event == WifiEvent.scan_done);
    assert(events.empty);

    static void close_rx(Wifi wifi, const(ubyte)[] frame, byte rssi, ubyte channel) nothrow @nogc
    {
        wifi_hw_close(0);
    }

    static void reopened_rx(Wifi wifi, const(ubyte)[] frame, byte rssi, ubyte channel) nothrow @nogc
    {
        assert(false, "old service invocation dispatched a new session's RX");
    }

    static void reopen_rx(Wifi wifi, const(ubyte)[] frame, byte rssi, ubyte channel) nothrow @nogc
    {
        wifi_hw_close(0);
        WifiConfig cfg;
        assert(wifi_hw_open(0, cfg));
        assert(prepare_raw_rx_pages());
        _mode = WifiMode.monitor;
        _raw_rx_cb = &reopened_rx;
        ubyte[24] packet;
        monitor_callback(packet.ptr, cast(int)packet.length, null);
    }

    _mac_state = MacState.ready;
    _initialized = true;
    foreach (callback; [&close_rx, &reopen_rx])
    {
        WifiConfig cfg;
        assert(wifi_hw_open(0, cfg));
        assert(prepare_raw_rx_pages());
        _mode = WifiMode.monitor;
        _raw_rx_cb = callback;
        ubyte[24] packet;
        monitor_callback(packet.ptr, cast(int)packet.length, null);
        wifi_hw_service(0, 32);
        if (callback == &close_rx)
            assert(!_open && _raw_rx_free is null && _raw_rx_head is null);
        else
        {
            assert(_open && _raw_rx_head && !_raw_rx_head.next);
            size_t count = 1;
            for (Page* page = _raw_rx_free; page; page = page.next)
                ++count;
            assert(count == max_raw_rx_pending);
            wifi_hw_close(0);
        }
    }
    auto saved_sta_ops = _sta_ops;
    scope (exit) _sta_ops = saved_sta_ops;

    static immutable StaOps station = {
        stop: &sta_stop,
        install_keys: &sta_install_held_keys,
        login_undelivered: &sta_login_undelivered,
        vif_up: &sta_vif_up,
        start_failed: &sta_start_failed,
    };
    _sta_ops = &station;
    _mode = WifiMode.none;
    _open = true;
    // Raw frames arrive beside a station, and stop when nobody listens or the MAC restarts.
    static uint raw_frames;
    static void raw_receive(Wifi wifi, const(ubyte)[] frame, byte rssi, ubyte channel) nothrow @nogc
    {
        assert(frame.length == 520 && frame[511] == 1 && frame[512] == 2 && frame[519] == 2 && rssi == -40);
        ++raw_frames;
    }
    _mac_state = MacState.ready;
    _mode = WifiMode.sta;
    version (BekenNative)
    {
        import urt.driver.bk7231.sdk_stubs : tapped;
        immutable ubyte[RxBuffer.length] first = 1, second = 2;
        enum length = RxBuffer.length + 8;
        RxBuffer[2] split;
        split[0].next = &split[1];
        split[0].data = first.ptr;
        split[1].data = second.ptr;
        void receive(ushort first_status, ushort second_status, uint length = length)
        {
            split[0].status = first_status;
            split[1].status = second_status;
            urt_raw_rx_frame(split.ptr, length, -40);
        }
        foreach (restart; [false, true])
        {
            _raw_rx_drops = 0;
            receive(RxBuffer.done, RxBuffer.done | RxBuffer.last);
            assert(!tapped);
            wifi_hw_set_raw_rx_callback(0, &raw_receive);
            receive(RxBuffer.done, RxBuffer.done | RxBuffer.last);
            // No last buffer, an unfinished one, a last buffer too early, too long a frame, and no buffer at all
            receive(RxBuffer.done, RxBuffer.done);
            receive(RxBuffer.done, RxBuffer.last);
            receive(0, RxBuffer.done | RxBuffer.last);
            receive(RxBuffer.done | RxBuffer.last, RxBuffer.done | RxBuffer.last);
            receive(RxBuffer.done, RxBuffer.done | RxBuffer.last, max_raw_frame + 1);
            urt_raw_rx_frame(null, length, -40);
            assert(tapped && wifi_hw_take_raw_rx_drops(0) == 7);
            wifi_hw_service(0, 32);
            assert(raw_frames == 1 + restart);
            if (restart)
                stop_tap();
            wifi_hw_set_raw_rx_callback(0, null);
            assert(!tapped && !_tapping && _raw_rx_free is null);
        }
    }
    _raw_rx_drops = 0;
    _mode = WifiMode.none;
    struct ReceiveGate
    {
        static uint packets;
        static void receive(Wifi wifi, WifiVif vif, const(ubyte)[] frame) nothrow @nogc
        {
            ++packets;
        }
    }
    _mac_state = MacState.ready;
    _sta_vif = 0;
    _rx_cb = &ReceiveGate.receive;
    foreach (state; [StaState.keying, StaState.control_port, StaState.connected])
    {
        _sta_state = state;
        Page* frame = page_alloc(14, ubyte.alignof);
        assert(frame);
        (cast(ubyte[])frame.data)[] = 0;
        ethernet_input(0, frame);
        assert(ReceiveGate.packets == (state == StaState.connected ? 1 : 0));
    }
    _rx_cb = null;
    _sta_state = StaState.idle;
    foreach (step; 0 .. 4)
    {
        mac_start();
        foreach (prior; 0 .. step)
            assert(mac_confirmation(cast(OwRwMsg)(OwRwMsg.reset_cfm + prior)));
        assert(_mac_state == MacState.reset + step && wifi_hw_service_deadline(0));
        assert(mac_confirmation(step == 3 ? OwRwMsg.reset_cfm : OwRwMsg.start_cfm));
        assert(_mac_state == MacState.reset + step);

        _deadline = getTime();
        wifi_hw_service(0, 32);
        assert(_mac_state == MacState.retry);
        assert(_sta_status == StaStatus.firmware_timeout);
        assert(mac_confirmation(OwRwMsg.start_cfm));
        assert(_mac_state != MacState.ready);
        _deadline = getTime();
        wifi_hw_service(0, 32);
        assert(_mac_state == MacState.reset);
        foreach (confirmation; OwRwMsg.reset_cfm .. OwRwMsg.start_cfm + 1)
            assert(mac_confirmation(cast(OwRwMsg)confirmation));
        assert(_mac_state == MacState.ready && !wifi_hw_service_deadline(0));
    }
    foreach (state; [StaState.scanning, StaState.associating, StaState.keying, StaState.installing, StaState.control_port, StaState.connected])
    {
        mac_start();
        foreach (confirmation; OwRwMsg.reset_cfm .. OwRwMsg.start_cfm + 1)
            mac_confirmation(cast(OwRwMsg)confirmation);
        _sta_state = state;
        _sta_vif = 0;
        _key_pending = state == StaState.connected ? 1 : 0;
        _deadline = getTime();
        wifi_hw_service(0, 32);
        assert(_mac_state == MacState.retry && _sta_vif == no_vif);
        assert(_sta_state == StaState.offline && !_key_pending);
    }

    foreach (state; [StaState.offline, StaState.starting])
    {
        _sta_state = state;
        firmware_timeout();
        assert(_events.empty);
    }

    // Power command failures reset the MAC without a firmware timeout.
    _scanning = true;
    request_mac_reset();
    mac_reset();
    mac_reset();
    assert(!_scanning && _events.pop().event == WifiEvent.scan_failed);
    assert(_events.empty);

    _scanning = true;
    firmware_timeout();
    assert(!_scanning && _events.pop().event == WifiEvent.scan_failed);
    assert(_events.empty);
    foreach (success; [false, true])
    {
        _scanning = true;
        _deadline = getTime();
        finish_scan(success);
        assert(!_scanning && _deadline == MonoTime.init);
        assert(_events.pop().event == (success ? WifiEvent.scan_done : WifiEvent.scan_failed));
        assert(_events.empty);
    }

    _mode = WifiMode.sta;
    mac_start();
    foreach (confirmation; OwRwMsg.reset_cfm .. OwRwMsg.start_cfm + 1)
        mac_confirmation(cast(OwRwMsg)confirmation);
    assert(_mac_state == MacState.ready && _sta_state == StaState.starting);
    WifiScanConfig scan;
    MonoTime vif_deadline = _deadline;
    assert(!wifi_hw_scan_start(0, scan));
    assert(_deadline == vif_deadline && !_scanning);

    // Keys wait for the last login message to be delivered, however often it takes, and are never used without it.
    import urt.driver.bk7231.sdk_stubs : confirm_logins, deliver_on_schedule, logins_queued;
    ubyte[16] key;
    ubyte[8] login;
    void log_in() nothrow @nogc
    {
        mac_reset();
        mac_start();
        foreach (confirmation; OwRwMsg.reset_cfm .. OwRwMsg.start_cfm + 1)
            mac_confirmation(cast(OwRwMsg)confirmation);
        _sta_vif = 0;
        _sta_state = StaState.keying;
        assert(!_logins_unsent && !_held_key_count);
        assert(sta_send_eapol(login[]) && sta_send_eapol(login[]));
        assert(sta_install_pairwise(key[], key[0 .. 6]) && sta_install_group(1, key[], key[0 .. 6]) && sta_auth_done(0));
        assert(_sta_state == StaState.confirming && !_key_pending);
        _events.clear();
    }

    log_in();
    urt_wifi_login_sent(true);
    urt_wifi_login_sent(false);
    assert(_sta_state == StaState.confirming && !_key_pending);
    logins_queued = 0;
    assert(sta_send_eapol(login[]));
    confirm_logins(true);
    assert(_sta_state == StaState.installing && _key_pending == 2);

    // A confirmation that waits at the deadline still counts. Without one, or after a failure, the station leaves.
    foreach (outcome; 0 .. 3)
    {
        log_in();
        if (outcome == 1)
            confirm_logins(false);
        _deadline = getTime();
        if (outcome == 2)
            deliver_on_schedule = true;
        wifi_hw_service(0, 0);
        if (outcome == 2)
        {
            assert(_sta_state == StaState.installing && _key_pending == 2);
            continue;
        }
        assert(_sta_status == StaStatus.login_undelivered && !_key_pending && !_held_key_count);
        assert(_events.pop().event == WifiEvent.sta_disconnected);
        assert(!logins_queued);
    }

    // The reset between associations retires every message, so none can confirm the next login.
    log_in();
    stop_sta();
    assert(_mac_state == MacState.leaving && wifi_hw_service_deadline(0));
    stop_sta();
    sta_left(1);
    assert(_mac_state == MacState.leaving);
    urt_wifi_login_sent(true);
    assert(!_key_pending && !_logins_unsent);
    sta_left(0);
    assert(_mac_state == MacState.reset_pending);
    mac_reset();
    assert(!logins_queued && !_key_pending);
    log_in();
    logins_queued = 0;
    stop_sta();
    _deadline = getTime();
    wifi_hw_service(0, 32);
    assert(_mac_state != MacState.leaving);
    log_in();
    logins_queued = 0;
    static if (native_ap && wifi_supports_apsta)
    {
        __gshared ApOps running_ap = { channel: &ap_channel, reset: &ap_reset };
        _ap_ops = &running_ap;
        _mode = WifiMode.apsta;
        _aps[0].state = ApState.running;
        _ap_channel = 1;
        assert(!wifi_hw_set_mode(0, WifiMode.ap) && _mac_state == MacState.leaving);
        mac_reset();
        assert(_aps[0].state == ApState.idle);
        _ap_ops = null;
    }
    wifi_hw_close(0);
    assert(!wifi_hw_service_deadline(0));
    _initialized = false;
}
