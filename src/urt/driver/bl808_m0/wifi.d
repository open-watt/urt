module urt.driver.bl808_m0.wifi;

version (BL808_M0):

import core.volatile : volatileLoad, volatileStore;
import urt.driver.bl808_m0.bl_ops;
import urt.driver.bl808_m0.wifi_lmac;
import urt.driver.bl808_m0.wifi_pm;
version (WifiMacOwn) import urt.driver.bl808_m0.wifi_radio : radio_message, radio_sent;
import urt.driver.bl808_m0.wifi_wpa;
import urt.attribute : fast_data, section;
import urt.driver.vendor_tasks : service_tasks, Task, task_create, task_notify;
import urt.mem.alloc : alloc, free;
import urt.driver.wifi;
import urt.driver.wpa.eapol;

enum uint num_wifi = 1;
enum ubyte wifi_max_ap_clients = 5;
enum bool wifi_supports_apsta = true;
enum bool wifi_ap_follows_sta_channel = true;

nothrow @nogc:


// TODO(bl808-wifi)
// - Replace the hardcoded base MAC with the chip OTP/efuse MAC and derive
//   STA/AP VIF MACs from it.
// - Push STA/AP connect and auth failure reasons up through the API/status
//   path consistently.
// - Add GTK rekey support to the STA four-way path.
// - Handle msg-3 retransmit/replay and key reinstall rules with complete WPA
//   semantics before adding more AKM/cipher suites.
// - Replace magic vendor offsets/probes with mirrored structs or static
//   drift checks where possible, especially WifiConnectParmView,
//   _wpa_parse_wpa_ie output layout, hwhdr offsets, and SM_CONNECT_IND tails.
// - Rework event delivery so connect/disconnect bounces cannot be coalesced
//   by the generic baremetal polling layer.
// - Confirm bl_ops allocation/free semantics under AllocTracking and blob DMA
//   use.
// - Revisit ISR/FPU save requirements for LDC-generated code.
// - Move AP-side WPA out of this driver once the shape settles.
// - Update vendor/wifi/PATCHES.md whenever vendor C divergences change.


// ====================================================================
// WiFi driver API
// ====================================================================

version (WifiMacOwn) {} else
{
void wifi_hw_sta_init()
{
    wpa_sta_install();
    sm_hdlrs[MSG_I(SM_CONNECT_IND)]    = &on_sm_connect_ind;
    sm_hdlrs[MSG_I(SM_DISCONNECT_IND)] = &on_sm_disconnect_ind;
    _sta_ops = &sta_ops;
}

void wifi_hw_ap_init()
{
    wpa_ap_install();
    apm_hdlrs[MSG_I(APM_STA_ADD_IND)]             = &on_apm_sta_add_ind;
    apm_hdlrs[MSG_I(APM_STA_DEL_IND)]             = &on_apm_sta_del_ind;
    apm_hdlrs[MSG_I(APM_STA_CONNECT_TIMEOUT_IND)] = &on_apm_sta_connect_timeout_ind;
    _ap_ops = &ap_ops;
}
}

void wifi_hw_set_ready_callback(WifiReadyCallback cb)
{
    urt.driver.bl808_m0.bl_ops.wifi_set_ready_callback(cb);
}

private bool failed(const(char)[] step)
{
    import urt.log : writeError;
    writeError("wifi: ", step, " failed");
    return false;
}

version (WifiMacOwn) {} else
{
bool wifi_hw_open(ubyte port, ref const WifiConfig cfg)
{
    if (port != 0)
        return false;
    reset_queues();
    _configured_channel = cfg.channel;
    _current_channel = 0;
    if (_sta_ops)
        _sta_ops.reset();
    if (!bring_up())
        return false;
    if (!add_vif_sta())
        return failed("add_vif_sta");
    return true;
}
}

// The library does this too, but waits for it forever with interrupts off.
private bool soft_reset()
{
    import urt.driver.bl618.timer : mtime_freq_hz, mtime_read;
    auto reset = cast(uint*)cast(size_t)0x24B0_8050;
    volatileStore(reset, 1);
    const start = mtime_read();
    while (volatileLoad(reset) & 1)
        if (mtime_read() - start > mtime_freq_hz / 1000)
            return false;
    return true;
}

// Resets the whole Wi-Fi block, and sets up again what the library only does as its task starts.
private void reset_block()
{
    enum uint wifi_block = 1 << 4;
    enum uint library_events = 0x1F03;
    auto blocks = cast(uint*)cast(size_t)0x2000_0540;
    auto lines = cast(uint*)cast(size_t)0x2480_0114, unmask = cast(uint*)cast(size_t)0x2480_010C;
    auto mac = cast(uint*)cast(size_t)0x24B0_0400;
    const used = volatileLoad(lines), others = volatileLoad(blocks) & ~wifi_block;
    volatileStore(blocks, others);
    volatileStore(blocks, others | wifi_block);
    volatileStore(blocks, others);
    volatileStore(mac, volatileLoad(mac) | 1);
    sysctrl_init();
    intc_init();
    volatileStore(lines, used);
    volatileStore(unmask, library_events);
}

__gshared bool trial_started;
package void* trial_hw() => &_bl_hw;

// Starts the library, without any interface.
package bool bring_up()
{
    import urt.driver.bl618.timer : mtime_freq_hz, mtime_read;
    import urt.driver.bl808_m0.bl_ops : trial_mark, trial_next_tail, trial_shown, trial_since, trial_tail, trial_task;
    import urt.driver.bl618.irq : clic_irq_tail;
    trial_mark('b');
    if (clic_irq_tail !is &trial_tail)
    {
        trial_next_tail = clic_irq_tail;
        clic_irq_tail = &trial_tail;
    }
    trial_shown = 0;
    trial_since = mtime_read();
    scope (exit)
        trial_since = 0;
    import urt.driver.irq : irq_global_disable, irq_global_set, irq_handler_set, irq_line_enable;

    enum uint GLB_WIFI_PLL_CFG0 = 0x2000_0810;
    enum uint PU_WIFIPLL_POSTDIV = 1u << 4;
    {
        uint pll0_pre = *cast(uint*)cast(size_t)GLB_WIFI_PLL_CFG0;
        *cast(uint*)cast(size_t)GLB_WIFI_PLL_CFG0 = pll0_pre | PU_WIFIPLL_POSTDIV;
        ulong start = mtime_read();
        while (mtime_read() - start < 100 * (mtime_freq_hz / 1_000_000)) {}
    }

    version (WifiMacOwn) {} else
        bl_wifi_register_wpa_cb_internal(&_wpa_stub_table);

    trial_mark('b', 1);
    install_msg_hdlrs();

    foreach (ref slot; _tx_slots)
        slot.used = false;
    trial_mark('b', 2);
    if (bl_shim_ipc_init(&_bl_hw, &ipc_shared_env) != 0)
        return failed("ipc_init");
    ipc_emb2app_ack_clear(0xFFFFFFFF);

    trial_mark('b', 3);
    if (bl_irqs_init(&_bl_hw) != 0)
        return failed("irqs_init");

    {
        auto reg = cast(uint*)cast(size_t)0x200003B0;
        *reg = (*reg & ~0xFu) | 1u;
    }

    ipc_emb2app_unmask_set(IPC_IRQ_E2A_ALL);

    irq_handler_set(70, &_wifi_mac_irq_thunk);
    irq_handler_set(79, &_wifi_ipc_irq_thunk);
    irq_line_enable(70);
    irq_line_enable(79);

    {
        byte[14] zero_offset = 0;
        byte[4]  tpc_11b = [0x14, 0x14, 0x14, 0x12];
        byte[8]  tpc_11g = [0x12, 0x12, 0x12, 0x12, 0x12, 0x12, 0xe, 0xe];
        byte[8]  tpc_11n = [0x12, 0x12, 0x12, 0x12, 0x12, 0x10, 0xe, 0xe];
        phy_powroffset_set(zero_offset.ptr);
        bl_tpc_update_power_rate_11b(tpc_11b.ptr);
        bl_tpc_update_power_rate_11g(tpc_11g.ptr);
        bl_tpc_update_power_rate_11n(tpc_11n.ptr);
    }

    trial_mark('b', 4);
    wifi_hosal_pm_init();

    // The LMAC task never exits, so it stays across close and reopen.
    if (!_wifi_task)
        _wifi_task = task_create(&wifi_main, "fw", 6 * 1024, null, 30);
    if (!_wifi_task)
        return failed("spawn wifi_main");

    // wifi_main configures the IPC as it starts, which would clear a trigger sent earlier.
    foreach (_; 0 .. 32)
    {
        if (_wifi_main_ready)
            break;
        service_tasks();
    }
    if (!_wifi_main_ready)
        return failed("wifi_main start");

    _bl_hw.mod_params = &bl_mod_params;
    _bl_hw.vifs.next = &_bl_hw.vifs;
    _bl_hw.vifs.prev = &_bl_hw.vifs;

    trial_task = _wifi_task;
    trial_mark('b', 5);
    if (trial_started)
    {
        import urt.driver.bl618.timer : mtime_read;
        import urt.driver.bl808_m0.bl_ops : ke_env, trial_dump;
        trial_dump(1, cast(void*)0x2480_0100, 8);
        trial_dump(2, cast(void*)0x2491_0000, 8);
        trial_dump(3, cast(void*)0x24B0_8068, 8);
        trial_dump(4, ke_env.ptr, 8);
        trial_mark('x', 0x20);
        task_notify(_wifi_task);        // whatever it still has from before the stop
        service_tasks();
        trial_dump(5, ke_env.ptr, 8);
        trial_mark('x', 0x21);
        const masked = irq_global_disable();
        const start = mtime_read();
        const idle = soft_reset();
        const took = cast(uint)(mtime_read() - start);
        irq_global_set(masked);
        trial_dump(6, &took, 1);
        trial_mark('x', idle ? 0x22 : 0x23);
    }
    trial_started = true;
    if (bl_send_reset(&_bl_hw) != 0)
        return failed("bl_send_reset");

    {
        import urt.driver.bl618.timer : mtime_freq_hz, mtime_read;
        ulong start = mtime_read();
        while (mtime_read() - start < 5_000 * (mtime_freq_hz / 1_000_000))
            service_tasks();
    }

    ubyte[128] version_cfm = 0;
    trial_mark('b', 6);
    if (bl_send_version_req(&_bl_hw, version_cfm.ptr) != 0)
        return failed("bl_send_version_req");

    trial_mark('b', 7);
    if (bl_handle_dynparams(&_bl_hw) != 0)
        return failed("bl_handle_dynparams");

    trial_mark('b', 8);
    if (bl_send_me_config_req(&_bl_hw) != 0)
        return failed("bl_send_me_config_req");

    trial_mark('b', 9);
    bl_msg_update_channel_cfg("CN".ptr);

    trial_mark('b', 10);
    if (bl_send_me_chan_config_req(&_bl_hw) != 0)
        return failed("bl_send_me_chan_config_req");

    trial_mark('b', 11);
    if (bl_send_start(&_bl_hw) != 0)
        return failed("bl_send_start");

    trial_mark('b', 12);
    _bl_hw.is_up = 1;
    return true;
}

package void take_down()
{
    import urt.driver.irq : irq_handler_set, irq_line_disable, irq_line_unpend;

    irq_line_disable(70);
    irq_line_disable(79);
    irq_line_unpend(70);
    irq_line_unpend(79);
    irq_handler_set(70, null);
    irq_handler_set(79, null);
    ipc_emb2app_unmask_set(0);
    ipc_emb2app_ack_clear(0xFFFFFFFF);
    wifi_hosal_pm_deinit();
    _bl_hw.is_up = 0;
}

version (WifiMacOwn) {} else
{
void wifi_hw_close(ubyte port)
{
    if (_bl_hw.vif_index_sta >= 0)
    {
        bl_send_remove_if(&_bl_hw, cast(ubyte)_bl_hw.vif_index_sta);
        _bl_hw.vif_index_sta = -1;
    }
    if (_bl_hw.vif_index_ap >= 0)
    {
        if (_ap_ops)
            _ap_ops.stop(cast(ubyte)_bl_hw.vif_index_ap);
        bl_send_remove_if(&_bl_hw, cast(ubyte)_bl_hw.vif_index_ap);
        _bl_hw.vif_index_ap = -1;
    }

    wifi_hw_set_raw_rx_callback(port, null);
    take_down();
    if (_ap_ops)
        _ap_ops.reset();
    _event_cb = null;
    _rx_cb = null;
    reset_queues();
    _sta_started = false;
    _sta_ap_idx = ubyte.max;
    _bl_hw.sta_idx = -1;
    if (_sta_ops)
        _sta_ops.reset();
}

bool wifi_hw_set_mode(ubyte port, WifiMode mode)
{
    if (((mode == WifiMode.sta || mode == WifiMode.apsta) && !_sta_ops) || ((mode == WifiMode.ap || mode == WifiMode.apsta) && !_ap_ops))
        return false;
    _monitor_alone = false;
    final switch (mode)
    {
        case WifiMode.none:
            return tear_down_vif_ap() && stop_sta();
        case WifiMode.monitor:
            return tear_down_vif_ap() && stop_sta() && start_monitor();
        case WifiMode.sta:
            return start_sta() && tear_down_vif_ap();
        case WifiMode.ap:
            return ensure_vif_ap() && stop_sta();
        case WifiMode.apsta:
            return start_sta() && ensure_vif_ap();
    }
}

bool wifi_hw_sta_configure(ubyte port, ref const WifiStaConfig cfg)
{
    _sta_last_auth_reason = 0;
    _sta_status_message = null;
    if (cfg.pmf_required)
    {
        _sta_last_auth_reason = cast(ushort)WpaHandshakeReason.pmf_required_unsupported;
        _sta_status_message = wpa_handshake_reason_message(_sta_last_auth_reason);
        return false;
    }
    if (cfg.ssid.length > _sta_cfg_ssid_buf.length)
    {
        _sta_status_message = "STA SSID is too long";
        return false;
    }
    if (cfg.password.length > _sta_cfg_pw_buf.length)
    {
        _sta_status_message = "STA password is too long";
        return false;
    }
    bool same_psk = _sta_cfg_ssid_len == cfg.ssid.length &&
        _sta_cfg_pw_len == cfg.password.length;
    if (same_psk)
    {
        foreach (i; 0 .. cfg.ssid.length)
            if (_sta_cfg_ssid_buf[i] != cast(ubyte)cfg.ssid[i])
                same_psk = false;
        foreach (i; 0 .. cfg.password.length)
            if (_sta_cfg_pw_buf[i] != cast(ubyte)cfg.password[i])
                same_psk = false;
    }
    _sta_cfg_ssid_buf[0 .. cfg.ssid.length] = cast(ubyte[])cfg.ssid;
    _sta_cfg_ssid_len = cast(ubyte)cfg.ssid.length;
    _sta_cfg_pw_buf[0 .. cfg.password.length] = cast(ubyte[])cfg.password;
    _sta_cfg_pw_len = cast(ubyte)cfg.password.length;
    _sta_cfg_bssid = cfg.bssid;
    _sta_cfg_band = cfg.band;
    _sta_cfg_pmf  = cfg.pmf_required;
    if (!same_psk)
    {
        _sta_deriving = false;
        _sta_pending_pmk_hex_len = 0;
        _sta_candidate_channel = 0;
    }
    return true;
}

const(char)[] wifi_hw_sta_status_message(ubyte port)
{
    if (_sta_status_message.length != 0)
        return _sta_status_message;
    if (_sta_last_auth_reason != 0)
        return wpa_handshake_reason_message(_sta_last_auth_reason);
    return null;
}

bool wifi_hw_sta_connect(ubyte port)
{
    if (!start_sta())
        return false;

    if (_sta_pending_pmk_hex_len == 0 && _sta_ops.derive_pmk())
    {
        wifi_signal_ready();
        return true;
    }
    return sta_connect();
}

bool wifi_hw_sta_disconnect(ubyte port)
{
    if (_sta_deriving)
    {
        _sta_deriving = false;
        return true;
    }
    if (_sta_ap_idx < STA_TABLE_LEN)
        return bl_send_sm_disconnect_req(&_bl_hw) == 0;
    // The firmware does not answer a disconnect while it is still connecting.
    sm_connect_abort_cfm cfm;
    return bl_send_sm_connect_abort_req(&_bl_hw, &cfm) == 0;
}

bool wifi_hw_ap_configure(ubyte port, ref const WifiApConfig cfg)
{
    if (!ensure_vif_ap())
        return false;

    if (cfg.ssid.length >= _ap_ssid_buf.length)
        return false;
    if (cfg.password.length >= _ap_pw_buf.length)
        return false;
    ap_auth_reset();
    if (cfg.max_clients != 0 && !wifi_hw_ap_set_max_clients(port, cfg.max_clients))
        return false;

    _ap_channel = cfg.channel == 0 ? 4 : cfg.channel;
    _ap_hidden = cfg.hidden;
    _ap_ssid_buf[0 .. cfg.ssid.length] = cast(ubyte[])cfg.ssid;
    _ap_ssid_buf[cfg.ssid.length] = 0;
    if (cfg.auth == WifiAuth.open || cfg.password.length == 0)
    {
        _ap_pw_buf[0] = 0;
        return ap_start();
    }

    _ap_pw_buf[0 .. cfg.password.length] = cast(ubyte[])cfg.password;
    _ap_pw_buf[cfg.password.length] = 0;
    if (!ap_auth_configure())
        return false;
    wifi_signal_ready();
    return true;
}

bool wifi_hw_ap_set_max_clients(ubyte port, ubyte max_clients)
{
    if (port != 0 || !_bl_hw.is_up)
        return false;

    ubyte max_sta = max_clients == 0 || max_clients > NX_REMOTE_STA_MAX
        ? cast(ubyte)NX_REMOTE_STA_MAX
        : max_clients;
    int r = bl_send_apm_conf_max_sta_req(&_bl_hw, max_sta);
    return r == 0;
}

size_t wifi_hw_ap_get_clients(ubyte port, WifiStaInfo[] buf)
{
    size_t n;
    foreach (i; 0 .. STA_TABLE_LEN)
    {
        if (n >= buf.length) break;
        if (!is_ap_client(_bl_hw.sta_table[i])) continue;
        buf[n].mac  = _bl_hw.sta_table[i].sta_addr.array_;
        buf[n].rssi = _bl_hw.sta_table[i].rssi;
        ++n;
    }
    return n;
}
}

version (WifiMacOwn) {} else
{
bool wifi_hw_scan_start(ubyte port, ref const WifiScanConfig cfg)
{
    if (_scan_in_progress)
        return false;

    _scan_results_count = 0;
    _scan_in_progress = true;

    bl_send_scanu_para p;
    if (cfg.channel != 0)
    {
        _scan_channel_one[0] = channel_to_freq(cfg.channel, cfg.band);
        p.channels = _scan_channel_one.ptr;
        p.channel_num = 1;
    }
    p.duration_scan = cfg.dwell_ms == 0 ? 110 : cfg.dwell_ms;
    p.scan_mode = cfg.passive ? 1 : 0;

    if (bl_send_scanu_req(&_bl_hw, &p) != 0)
    {
        _scan_in_progress = false;
        return false;
    }
    return true;
}

void wifi_hw_scan_stop(ubyte port)
{
    _scan_in_progress = false;
}

size_t wifi_hw_scan_get_results(ubyte port, WifiScanResult[] buf)
{
    size_t n = _scan_results_count;
    if (n > buf.length) n = buf.length;
    buf[0 .. n] = _scan_results[0 .. n];
    return n;
}

bool wifi_hw_tx(ubyte port, WifiVif vif, const(ubyte)[] data)
{
    if (port != 0 || data.length < 14 || data.length > 1614 || !_bl_hw.is_up)
        return false;

    if (fw_vif_index(vif) < 0 || (vif == WifiVif.sta && _sta_ap_idx >= STA_TABLE_LEN))
        return false;

    if (_wifi_tx_head == _wifi_tx_tail && send_frame(vif, data))
        return true;

    if (_wifi_tx_head - _wifi_tx_tail >= wifi_tx_cap)
        return false;
    ubyte[] copy = cast(ubyte[])alloc(data.length);
    if (!copy)
        return false;
    copy[] = data[];
    _wifi_tx_queue[_wifi_tx_head++ % wifi_tx_cap] = WifiQueuedTx(copy, vif);
    return true;
}

private void send_queued()
{
    while (_wifi_tx_head != _wifi_tx_tail)
    {
        WifiQueuedTx* queued = &_wifi_tx_queue[_wifi_tx_tail % wifi_tx_cap];
        if (!send_frame(queued.vif, queued.data))
            return;
        free(queued.data);
        ++_wifi_tx_tail;
    }
}

private void discard_queued_tx(WifiVif vif)
{
    uint kept = _wifi_tx_tail;
    for (uint i = _wifi_tx_tail; i != _wifi_tx_head; ++i)
    {
        WifiQueuedTx queued = _wifi_tx_queue[i % wifi_tx_cap];
        if (queued.vif == vif)
            free(queued.data);
        else
            _wifi_tx_queue[kept++ % wifi_tx_cap] = queued;
    }
    _wifi_tx_head = kept;
}

private tx_slot* free_tx_slot()
{
    foreach (ref slot; _tx_slots)
        if (!slot.used)
            return &slot;
    return null;
}

// Fails only while the firmware has no room.
private bool send_frame(WifiVif vif, const(ubyte)[] data)
{
    tx_slot* slot = free_tx_slot();
    if (!slot)
        return false;
    txdesc_host* txdesc = ipc_host_txdesc_get(_bl_hw.ipc_env);
    if (txdesc is null)
        return false;

    auto payload_len = data.length - 14;

    ubyte* dst = cast(ubyte*)txdesc.eth_packet.ptr;
    foreach (i; 0 .. payload_len)
        dst[i] = data[14 + i];

    hostdesc host = hostdesc.init;
    host.pbuf_addr = cast(uint)cast(size_t)&slot.pb;
    host.packet_addr = 0x1111_1111;
    host.packet_len = cast(ushort)payload_len;
    host.status_addr = cast(uint)cast(size_t)&slot.hdr.status;
    host.eth_dest_addr.array_[] = data[0 .. 6];
    host.eth_src_addr.array_[] = data[6 .. 12];
    host.ethertype = cast(ushort)(cast(ushort)data[12] | (cast(ushort)data[13] << 8));
    host.tid = 0;
    // The firmware takes 1 for station and 0 for AP here, then finds the interface and peer itself.
    host.vif_idx = vif == WifiVif.sta;
    int fw_staid = vif == WifiVif.sta
        ? _sta_ap_idx
        : bl_utils_idx_lookup(&_bl_hw, cast(ubyte*)data.ptr);
    host.staid = cast(ubyte)fw_staid;
    host.flags = 0;
    host.pbuf_chained_ptr[0] = cast(uint)cast(size_t)txdesc.eth_packet.ptr;
    host.pbuf_chained_len[0] = cast(uint)payload_len;

    slot.used = true;
    slot.pb = pbuf.init;
    slot.pb.payload = &slot.hdr;
    slot.pb.tot_len = cast(ushort)data.length;
    slot.pb.len = cast(ushort)data.length;
    slot.pb.ref_ = 1;

    slot.hdr = bl_txhdr.init;
    slot.hdr.status = 0;
    slot.hdr.p = cast(uint*)&slot.pb;
    slot.hdr.host = host;

    txdesc.ready = 0;
    txdesc.host = host;

    ipc_host_txdesc_push(_bl_hw.ipc_env, &slot.pb);
    return true;
}

void wifi_hw_set_rx_callback(ubyte port, WifiRxCallback cb)
{
    _rx_cb = cb;
}

uint wifi_hw_take_rx_drops(ubyte port)
{
    if (port != 0)
        return 0;
    uint drops = _wifi_rx_drops;
    _wifi_rx_drops = 0;
    return drops;
}

bool wifi_hw_raw_tx(ubyte port, const(ubyte)[] frame)
{
    return bl_send_scanu_raw_send(&_bl_hw, cast(ubyte*)frame.ptr, cast(int)frame.length) == 0;
}

void wifi_hw_set_raw_rx_callback(ubyte port, WifiRawRxCallback cb)
{
    _raw_rx_cb = cb;
    if (!cb)
        discard_raw_rx();
    update_rx_filter(_raw_rx_cb !is null);
}

uint wifi_hw_take_raw_rx_drops(ubyte port)
{
    uint drops = _raw_rx_drops;
    _raw_rx_drops = 0;
    return drops;
}

bool wifi_hw_get_mac(ubyte port, WifiVif vif, ref ubyte[6] mac)
{
    int idx = vif == WifiVif.sta ? _bl_hw.vif_index_sta : _bl_hw.vif_index_ap;
    if (idx < 0 || idx >= VIF_TABLE_LEN)
        return false;
    // bl_vif doesn't carry its own MAC; the add_if call passed one in.
    // We saved it in _vif_mac_*. Return that.
    mac = vif == WifiVif.sta ? _vif_mac_sta : _vif_mac_ap;
    return true;
}

ubyte wifi_hw_get_channel(ubyte port)
{
    return _current_channel;
}

bool wifi_hw_set_channel(ubyte port, ubyte primary)
{
    // A station or access point chooses the channel while there is one.
    if (!_monitor_alone)
        return false;
    mm_monitor_channel_cfm cfm;
    if (bl_send_monitor_channel_set(&_bl_hw, &cfm, primary, 0) != 0 || cfm.status != 0)
        return false;
    _configured_channel = _current_channel = primary;
    return true;
}

bool wifi_hw_get_sta_link_info(ubyte port, ref WifiStaLinkInfo info)
{
    if (_sta_ap_idx >= STA_TABLE_LEN)
        return false;
    info = WifiStaLinkInfo.init;
    info.bssid = _bl_hw.sta_table[_sta_ap_idx].sta_addr.array_;
    info.rssi = wifi_hw_get_rssi(port);
    info.band = WifiBand._2_4ghz;
    return true;
}

byte wifi_hw_get_rssi(ubyte port)
{
    // STA RSSI lands in sta_table[ap_idx].rssi via SM_CONNECT_IND. We
    // saved ap_idx at connect time.
    if (_sta_ap_idx >= STA_TABLE_LEN) return 0;
    return _bl_hw.sta_table[_sta_ap_idx].rssi;
}

bool wifi_hw_set_tx_power(ubyte port, byte power_dbm)
{
    // No direct vendor call; goes through mod_params at start time.
    return false;
}

void wifi_hw_set_event_callback(ubyte port, WifiEventCallback cb)
{
    _event_cb = cb;
}

uint wifi_hw_take_event_drops(ubyte port)
{
    if (port != 0)
        return 0;
    uint drops = _wifi_evt_drops;
    _wifi_evt_drops = 0;
    return drops;
}

bool wifi_hw_service(ubyte port, size_t budget)
{
    if (port != 0)
        return false;
    if (_servicing)
        return queues_pending();

    _servicing = true;
    if (_bl_hw.is_up)
        bl_irq_bottomhalf(&_bl_hw);
    service_tasks();
    if (_sta_deriving)
        _sta_ops.derive_slice();
    update_rx_filter(_raw_rx_cb !is null);
    send_queued();
    uint generation = _queue_generation;
    dispatch_queued_callbacks(budget, generation);
    if (generation == _queue_generation && _ap_ops)
        _ap_ops.tick();
    bool pending = queues_pending();
    _servicing = false;
    return pending;
}
}


package:

// ====================================================================
// Module state
// ====================================================================

__gshared WifiRxCallback     _rx_cb;
__gshared WifiRawRxCallback  _raw_rx_cb;
__gshared WifiEventCallback  _event_cb;

struct WifiQueuedEvent
{
    WifiEvent event;
    ubyte[6] mac;
    bool has_mac;
    WifiStaDisconnectInfo disconnect;
}
enum size_t wifi_evt_cap = 16;
__gshared WifiQueuedEvent[wifi_evt_cap] _wifi_evt_queue;
__gshared uint _wifi_evt_head;
__gshared uint _wifi_evt_tail;
__gshared uint _wifi_evt_drops;

enum size_t wifi_rx_frame_max = 1518;
// The vendor owns RX storage only until tcpip_stack_input() returns. This
// PSRAM copy queue preserves frames for budgeted main-context delivery.
align(4) struct WifiQueuedRx
{
    ubyte[wifi_rx_frame_max] data;
    ushort length;
    ubyte vif;
}
// Eight maximum-sized frames consume about 12 KiB of the 1 MiB M0 PSRAM.
enum size_t wifi_rx_cap = 8;
__gshared WifiQueuedRx[wifi_rx_cap] _wifi_rx_queue;
__gshared ubyte[wifi_rx_frame_max] _wifi_rx_dispatch_buffer;
__gshared uint _wifi_rx_head;
__gshared uint _wifi_rx_tail;
__gshared uint _wifi_rx_drops;

struct WifiQueuedTx
{
    ubyte[] data;
    WifiVif vif;
}
enum size_t wifi_tx_cap = 64;
__gshared WifiQueuedTx[wifi_tx_cap] _wifi_tx_queue;
__gshared uint _wifi_tx_head;
__gshared uint _wifi_tx_tail;

struct WifiQueuedRawRx
{
nothrow @nogc:
    ushort length;
    byte rssi;
    ubyte channel;

    ubyte[] data()
        => (cast(ubyte*)&this)[WifiQueuedRawRx.sizeof .. WifiQueuedRawRx.sizeof + length];
    void[] memory()
        => (cast(void*)&this)[0 .. WifiQueuedRawRx.sizeof + length];
}
enum size_t raw_rx_cap = 8;
enum size_t raw_rx_frame_max = 2346;
__gshared WifiQueuedRawRx*[raw_rx_cap] _raw_rx_queue;
__gshared uint _raw_rx_head;
__gshared uint _raw_rx_tail;
__gshared uint _raw_rx_drops;
__gshared uint _normal_rx_filter;
__gshared uint _wide_rx_filter;    // zero while the firmware's own filter is in place
__gshared bool _monitor_alone;
__gshared rx_header* _captured_beacon;

__gshared ubyte _service_cursor;
__gshared bool _servicing;
__gshared uint _queue_generation;
__gshared Task* _wifi_task;
__gshared bool _wifi_main_ready;

@section(".sram_data.wifi") __gshared bl_hw _bl_hw;

__gshared ubyte[6] _default_mac  = [0xC0, 0x49, 0xEF, 0x00, 0x00, 0x01];
__gshared ubyte[6] _vif_mac_sta;
__gshared ubyte[6] _vif_mac_ap;
__gshared ubyte    _wifi_dummy_netif;

__gshared ubyte[32] _sta_cfg_ssid_buf;
__gshared ubyte     _sta_cfg_ssid_len;
__gshared ubyte[64] _sta_cfg_pw_buf;
__gshared ubyte     _sta_cfg_pw_len;
__gshared ubyte[6]  _sta_cfg_bssid;
__gshared WifiBand  _sta_cfg_band;
__gshared bool      _sta_cfg_pmf;
__gshared bool      _sta_started;
__gshared bool      _sta_deriving;
__gshared ubyte     _sta_ap_idx = ubyte.max;
__gshared ubyte     _sta_candidate_channel;
__gshared ubyte     _configured_channel;

__gshared ubyte[32] _sta_pending_pmk;
// The vendor STA connect struct expects the PMK as 64 ASCII hex bytes.
__gshared ubyte[64] _sta_pending_pmk_hex;
__gshared ubyte     _sta_pending_pmk_hex_len;
__gshared ubyte[16] _sta_pending_tk;
__gshared ubyte[32] _sta_pending_gtk;
__gshared ubyte[6]  _sta_pending_pair_rsc;
__gshared ubyte[6]  _sta_pending_group_rsc;
__gshared ubyte     _sta_pending_tk_len;
__gshared ubyte     _sta_pending_gtk_len;
__gshared ubyte     _sta_pending_pair_rsc_len;
__gshared ubyte     _sta_pending_group_rsc_len;
__gshared ubyte     _sta_pending_gtk_idx;
__gshared bool      _sta_pending_keys;
__gshared bool      _sta_pending_auth;
__gshared ushort    _sta_pending_auth_reason;
__gshared ushort    _sta_last_auth_reason;
__gshared const(char)[] _sta_status_message;

__gshared ubyte[33] _ap_ssid_buf;
__gshared ubyte[65] _ap_pw_buf;
__gshared ubyte     _ap_channel;
__gshared bool      _ap_hidden;
__gshared bool      _ap_deriving;

__gshared bool _scan_in_progress;
__gshared WifiScanResult[16] _scan_results;
__gshared size_t _scan_results_count;
__gshared ushort[1] _scan_channel_one;

__gshared ubyte _current_channel;

struct StaOps
{
    void function() nothrow @nogc reset;
    bool function() nothrow @nogc derive_pmk;
    void function() nothrow @nogc derive_slice;
    bool function(WifiVif rx_vif, const(ubyte)* eth, uint eth_len) nothrow @nogc receive_eapol;
    void function() nothrow @nogc eapol_sent;
    const(char)[] function() nothrow @nogc status_message;
    void function(const(ubyte)[] ssid, ubyte channel) nothrow @nogc scan_result;
}

struct ApOps
{
    void function() nothrow @nogc reset;
    void function() nothrow @nogc tick;
    void function(ubyte vif) nothrow @nogc stop;
}

__gshared const(StaOps)* _sta_ops;
__gshared const(ApOps)* _ap_ops;

version (WifiMacOwn) {} else
{
immutable StaOps sta_ops = StaOps(&sta_reset, &sta_derive_pmk, &sta_derive_slice, &sta_receive_eapol, &sta_flush_pending_auth, &sta_status_message, &sta_scan_result);
immutable ApOps ap_ops = ApOps(&ap_auth_reset, &ap_auth_tick, &ap_stop);

void ap_stop(ubyte vif)
{
    _ap_deriving = false;
    bl_send_apm_stop_req(&_bl_hw, vif);
    foreach (ref sta; _bl_hw.sta_table)
        if (sta.vif_idx == vif)
            sta.is_used = 0;
}

bool ap_start()
{
    apm_start_cfm cfm;
    int r = bl_send_apm_start_req(
        &_bl_hw, &cfm,
        cast(char*)_ap_ssid_buf.ptr,
        cast(char*)_ap_pw_buf.ptr,
        _ap_channel,
        cast(ubyte)_bl_hw.vif_index_ap,
        _ap_hidden,
        100,
    );
    if (r != 0 || cfm.status != 0)
        return false;
    _bl_hw.ap_bcmc_idx = cfm.bcmc_idx;
    if (cfm.vif_idx < _bl_hw.vif_table.length)
        _bl_hw.vif_table[cfm.vif_idx].variant.ap.bcmc_index = cfm.bcmc_idx;

    queue_event(WifiEvent.ap_started, null);
    return true;
}

bool sta_connect()
{
    ubyte* bssid;
    foreach (b; _sta_cfg_bssid)
    {
        if (b) { bssid = _sta_cfg_bssid.ptr; break; }
    }
    ushort freq = 0;
    enum NL80211_AUTHTYPE_AUTOMATIC = 8;

    int r = bl_shim_sta_connect(
        &_bl_hw,
        _sta_cfg_ssid_buf.ptr, _sta_cfg_ssid_len,
        bssid,
        cast(char*)_sta_cfg_pw_buf.ptr, _sta_cfg_pw_len,
        _sta_pending_pmk_hex.ptr, _sta_pending_pmk_hex_len,
        NL80211_AUTHTYPE_AUTOMATIC, freq,
    );
    if (r != 0)
    {
        queue_event(WifiEvent.sta_disconnected, null);
        return false;
    }
    return true;
}

void sta_reset()
{
    _sta_deriving = false;
    _sta_candidate_channel = 0;
    _sta_pending_pmk[] = 0;
    _sta_pending_pmk_hex[] = 0;
    _sta_pending_pmk_hex_len = 0;
    _sta_pending_tk_len = 0;
    _sta_pending_gtk_len = 0;
    _sta_pending_pair_rsc_len = 0;
    _sta_pending_group_rsc_len = 0;
    _sta_pending_keys = false;
    _sta_pending_auth = false;
    _sta_pending_auth_reason = 0;
}

bool sta_receive_eapol(WifiVif rx_vif, const(ubyte)* eth, uint eth_len)
{
    if (!sta_wpa_owns_eapol_key(rx_vif, eth, eth_len))
        return false;
    _wpa_sta_rx_eapol_real(cast(ubyte*)(eth + 6), cast(ubyte*)(eth + 14), eth_len - 14);
    return true;
}

const(char)[] sta_status_message()
    => wifi_hw_sta_status_message(0);

void sta_scan_result(const(ubyte)[] ssid, ubyte channel)
{
    if (bytes_equal(ssid, _sta_cfg_ssid_buf[0 .. _sta_cfg_ssid_len]))
        _sta_candidate_channel = channel;
}
}

package:

// ====================================================================
// Blob callback surface
// ====================================================================

// The table also holds the access point that the station joined.
bool is_ap_client(ref const bl_sta sta)
    => sta.is_used && sta.vif_idx == _bl_hw.vif_index_ap;

extern(C) int bl_utils_idx_lookup(bl_hw* hw, ubyte* mac)
{
    foreach (i; 0 .. STA_TABLE_LEN)
    {
        if (is_ap_client(hw.sta_table[i]) && hw.sta_table[i].sta_addr.array_[] == mac[0..6])
            return cast(int)i;
    }
    return hw.ap_bcmc_idx;
}

extern(C) void bl_utils_dump() {}

extern(C) void bl_main_event_handle()
{
    bl_irq_bottomhalf(&_bl_hw);
}

extern(C) int  bl_supplicant_init(void* arg) { return 0; }

extern(C) int  bl_sleep_check(void* arg)
{
    _wifi_main_ready = true;
    return 0;
}

extern(C) ubyte bl_radarind(void* pthis, void* hostid)   { return 1; }

extern(C) ubyte bl_msgackind(void* pthis, void* hostid)
{
    auto hw  = cast(bl_hw*)pthis;
    auto cmd = cast(bl_cmd*)hostid;
    if (hw is null || cmd is null)
        return 0;
    hw.cmd_mgr.llind(&hw.cmd_mgr, cmd);
    return 0;
}

extern(C) ubyte bl_dbgind(void* pthis, void* hostid)     { return 1; }
// The library offers every frame it holds, and stops at the first one that is not finished. The radio gives up on a frame
// that is never acknowledged, so a finished frame has not always arrived.
extern(C) int   bl_txdatacfm(void* pthis, void* host_id)
{
    enum uint tx_successful = 1 << 23;

    foreach (ref slot; _tx_slots)
    {
        if (&slot.pb != host_id)
            continue;
        if (slot.used && !slot.hdr.status)
            return -1;
        const sent = (slot.hdr.status & tx_successful) != 0;
        version (WifiMacOwn)
            radio_sent(host_id);
        else
        {
            slot.used = false;
            if (sent && slot.hdr.host.vif_idx && slot.hdr.host.ethertype == 0x8e88 && _sta_ops)
                _sta_ops.eapol_sent();
        }
        return sent;
    }
    return 0;
}
extern(C) void  bl_prim_tbtt_ind(void* pthis)            {}
extern(C) void  bl_sec_tbtt_ind(void* pthis)             {}


// ====================================================================
// C ABI callbacks: IPC, IRQ, TX confirmation, and RX
// ====================================================================

extern(C) void bl_rx_e2a_handler(void* arg)
{
    ipc_e2a_msg* msg = cast(ipc_e2a_msg*)arg;
    version (WifiMacOwn)
        if (radio_message(*msg))
            return;
    uint task = MSG_T(msg.id);
    uint idx  = MSG_I(msg.id);

    msg_cb_fct cb;
    if (task < msg_hdlrs.length && idx < msg_hdlrs[task].length)
        cb = msg_hdlrs[task][idx];

    _bl_hw.cmd_mgr.msgind(&_bl_hw.cmd_mgr, msg, cb);
}

extern(C) void mac_irq();
extern(C) void sysctrl_init();
extern(C) void intc_init();
extern(C) void bl_irq_handler();

extern(C) void phy_powroffset_set(byte* power_offset);
extern(C) void bl_tpc_update_power_rate_11b(byte* power_rate_table);
extern(C) void bl_tpc_update_power_rate_11g(byte* power_rate_table);
extern(C) void bl_tpc_update_power_rate_11n(byte* power_rate_table);
void _wifi_mac_irq_thunk(uint /+irq+/) @nogc nothrow
{
    mac_irq();
    wifi_signal_ready();
}
void _wifi_ipc_irq_thunk(uint /+irq+/) @nogc nothrow
{
    bl_irq_handler();
    wifi_signal_ready();
}

extern(C) void bl_tx_resend()
{
}

struct wifi_pkt
{
    uint[4] pkt;
    void*[4] pbuf;
    ushort[4] len;
}

extern(C) int tcpip_stack_input(void* swdesc, ubyte status, void* hwhdr, uint msdu_offset, void* pkt, ubyte extra_status)
{
    import urt.driver.wifi : WifiVif;

    auto wp = cast(wifi_pkt*)pkt;
    if (!wp || !hwhdr || !wp.pkt[0] || wp.len[0] < msdu_offset + 14)
        return -1;

    // The flags word of hw_rxhdr: raw 802.11 frames are not for the network stack.
    uint flags = *cast(uint*)(cast(ubyte*)hwhdr + 48);
    int fw_vif = cast(ubyte)(flags >> 8);
    enum uint raw_80211 = 1 << 1;
    if ((flags & raw_80211) || (fw_vif != _bl_hw.vif_index_sta && fw_vif != _bl_hw.vif_index_ap))
        return -1;
    version (WifiMacOwn) {} else
        receive_frame(cast(ubyte)fw_vif, (cast(const(ubyte)*)cast(size_t)wp.pkt[0])[msdu_offset .. wp.len[0]]);
    return -1;
}

version (WifiMacOwn) {} else
{
void receive_frame(ubyte fw_vif, const(ubyte)[] eth)
{
    WifiVif vif = wifi_vif_from_fw_index(fw_vif);
    ushort ethertype = cast(ushort)(eth[12] << 8 | eth[13]);
    if (ethertype == eth_p_eapol)
    {
        if (_sta_ops && _sta_ops.receive_eapol(vif, eth.ptr, cast(uint)eth.length))
            return;
    }
    else if (vif == WifiVif.ap)
    {
        // The firmware leaves traffic between two clients to the host.
        bool group = (eth[0] & 1) != 0;
        bool to_client = !group && bl_utils_idx_lookup(&_bl_hw, cast(ubyte*)eth.ptr) != _bl_hw.ap_bcmc_idx;
        if (group || to_client)
            wifi_hw_tx(0, WifiVif.ap, eth);
        if (to_client)
            return;
    }

    if (_rx_cb !is null)
        queue_rx(vif, eth);
}
}

// The firmware drops a beacon of the station's network here if nothing in it changed.
extern(C) bool __wrap_mm_check_beacon(rx_header* frame, void* vif, void* sta, uint* tim)
{
    version (WifiMacOwn)
    {
        __real_mm_check_beacon(frame, vif, sta, tim);
        return true;    // the station code above listens for its access point
    }
    else
    {
        if (_raw_rx_cb)
            queue_raw_rx(frame);
        bool keep = __real_mm_check_beacon(frame, vif, sta, tim);
        _captured_beacon = keep ? frame : null;
        return keep;
    }
}

extern(C) int __wrap_rxu_cntrl_frame_handle(rx_descriptor* frame)
{
    version (WifiMacOwn)
        return __real_rxu_cntrl_frame_handle(frame);
    else
    {
        rx_header* header = frame.header;
        bool captured = header is _captured_beacon;
        _captured_beacon = null;
        if (!_raw_rx_cb || !(header.status & rx_status_success))
            return __real_rxu_cntrl_frame_handle(frame);
        if (!captured)
            queue_raw_rx(header);

        // Only the wider filter let the rest in. The firmware would take the network's frames to other
        // stations as its own. Returning 0 releases the frame.
        const(ubyte)* data = header.payload.start;
        bool management = (data[0] & 0x0C) == 0;
        bool wanted = data[4] & 1 ? management || (header.status & rx_status_known_sender) != 0
                                  : data[4 .. 10] == _vif_mac_sta[] || data[4 .. 10] == _vif_mac_ap[];
        return wanted ? __real_rxu_cntrl_frame_handle(frame) : 0;
    }
}

struct crc32_stream_ctx { uint state; }
extern(C) void utils_crc32_stream_init(crc32_stream_ctx* ctx)
{
    if (ctx) ctx.state = 0;
}
extern(C) void utils_crc32_stream_feed_block(crc32_stream_ctx* ctx, const(ubyte)* data, uint len) {}
extern(C) uint utils_crc32_stream_results(crc32_stream_ctx* ctx)            { return 0; }

// ====================================================================
@section(".sram_data.wifi") __gshared msg_cb_fct[MM_MAX_IDX]    mm_hdlrs;
@fast_data __gshared msg_cb_fct[SCANU_MAX_IDX] scanu_hdlrs;
@fast_data __gshared msg_cb_fct[ME_MAX_IDX]    me_hdlrs;
@fast_data __gshared msg_cb_fct[SM_MAX_IDX]    sm_hdlrs;
@fast_data __gshared msg_cb_fct[APM_MAX_IDX]   apm_hdlrs;
@section(".sram_data.wifi") __gshared msg_cb_fct[CFG_MAX_IDX]   cfg_hdlrs;


// ====================================================================
// LMAC message dispatch
// ====================================================================

@section(".sram_data.wifi") __gshared msg_cb_fct[][9] msg_hdlrs;

private void install_msg_hdlrs()
{
    version (WifiMacOwn) {} else
    {
        scanu_hdlrs[MSG_I(SCANU_START_CFM)]  = &on_scanu_start_cfm;
        scanu_hdlrs[MSG_I(SCANU_RESULT_IND)] = &on_scanu_result_ind;
    }

    msg_hdlrs[TASK_MM]    = mm_hdlrs[];
    msg_hdlrs[TASK_SCANU] = scanu_hdlrs[];
    msg_hdlrs[TASK_ME]    = me_hdlrs[];
    msg_hdlrs[TASK_SM]    = sm_hdlrs[];
    msg_hdlrs[TASK_APM]   = apm_hdlrs[];
    msg_hdlrs[TASK_CFG]   = cfg_hdlrs[];
}


version (WifiMacOwn) {} else
{
private void reset_queues()
{
    ++_queue_generation;
    _wifi_evt_head = 0;
    _wifi_evt_tail = 0;
    _wifi_evt_drops = 0;
    _wifi_rx_head = 0;
    _wifi_rx_tail = 0;
    _wifi_rx_drops = 0;
    discard_raw_rx();
    _raw_rx_drops = 0;
    discard_queued_tx(WifiVif.sta);
    discard_queued_tx(WifiVif.ap);
    _service_cursor = 0;
}

private bool queues_pending()
{
    return _wifi_evt_head != _wifi_evt_tail ||
           _wifi_rx_head != _wifi_rx_tail ||
           _raw_rx_head != _raw_rx_tail ||
           _sta_deriving || _ap_deriving;
}

private void queue_rx(WifiVif vif, const(ubyte)[] frame)
{
    if (frame.length > wifi_rx_frame_max ||
        _wifi_rx_head - _wifi_rx_tail >= wifi_rx_cap)
    {
        ++_wifi_rx_drops;
        wifi_signal_ready();
        return;
    }

    auto slot = &_wifi_rx_queue[_wifi_rx_head & (wifi_rx_cap - 1)];
    slot.data[0 .. frame.length] = frame;
    slot.length = cast(ushort)frame.length;
    slot.vif = cast(ubyte)vif;
    _wifi_rx_head++;
    wifi_signal_ready();
}

private void queue_raw_rx(const(rx_header)* header)
{
    size_t length = header.length;
    WifiQueuedRawRx* slot;
    if (length <= raw_rx_frame_max && _raw_rx_head - _raw_rx_tail < raw_rx_cap)
        slot = cast(WifiQueuedRawRx*)alloc(WifiQueuedRawRx.sizeof + length, WifiQueuedRawRx.alignof).ptr;
    if (!slot)
    {
        ++_raw_rx_drops;
        return;
    }

    slot.length = cast(ushort)length;
    size_t copied;
    for (const(rx_payload)* part = header.payload; part && copied < length; part = part.next)
    {
        size_t n = part.last + 1 - part.start;
        if (n > length - copied)
            n = length - copied;
        slot.data[copied .. copied + n] = part.start[0 .. n];
        copied += n;
    }
    if (copied != length)
    {
        free(slot.memory);
        ++_raw_rx_drops;
        return;
    }
    slot.rssi = header.rssi;
    phy_channel_info channel;
    phy_get_channel(&channel, 0);
    slot.channel = freq_to_channel(cast(ushort)(channel.info1 >> 16));
    _raw_rx_queue[_raw_rx_head++ % raw_rx_cap] = slot;
    wifi_signal_ready();
}

private WifiQueuedRawRx* take_raw_rx()
    => _raw_rx_head == _raw_rx_tail ? null : _raw_rx_queue[_raw_rx_tail++ % raw_rx_cap];

private void discard_raw_rx()
{
    while (WifiQueuedRawRx* frame = take_raw_rx())
        free(frame.memory);
}

package void queue_event(WifiEvent event, const(void)* data)
{
    if (_wifi_evt_head - _wifi_evt_tail >= wifi_evt_cap)
    {
        _wifi_evt_tail++;
        ++_wifi_evt_drops;
    }
    auto slot = &_wifi_evt_queue[_wifi_evt_head & (wifi_evt_cap - 1)];
    slot.event = event;
    slot.has_mac = data !is null &&
        (event == WifiEvent.ap_sta_connected || event == WifiEvent.ap_sta_disconnected);
    if (slot.has_mac)
        slot.mac[] = (cast(const(ubyte)*)data)[0 .. 6];
    if (event == WifiEvent.sta_disconnected)
    {
        slot.disconnect.reason = data is null
            ? 0
            : (cast(const(ushort)*)data)[1];
        slot.disconnect.message = _sta_ops ? _sta_ops.status_message() : null;
    }
    _wifi_evt_head++;
    wifi_signal_ready();
}

private size_t dispatch_queued_callbacks(size_t budget, uint generation)
{
    if (_event_cb is null)
        _wifi_evt_tail = _wifi_evt_head;
    if (_rx_cb is null)
        _wifi_rx_tail = _wifi_rx_head;

    size_t dispatched;
    uint empty_queues;
    while (dispatched < budget && empty_queues < 3 &&
           generation == _queue_generation)
    {
        ubyte source = _service_cursor;
        _service_cursor = cast(ubyte)((source + 1) % 3);
        bool delivered = source == 0 ? dispatch_one_event() :
                         source == 1 ? dispatch_one_rx() : dispatch_one_raw_rx();
        if (delivered)
        {
            ++dispatched;
            empty_queues = 0;
        }
        else
            ++empty_queues;
    }
    return dispatched;
}

private bool dispatch_one_event()
{
    auto cb = _event_cb;
    if (cb is null)
    {
        _wifi_evt_tail = _wifi_evt_head;
        return false;
    }
    if (_wifi_evt_head == _wifi_evt_tail)
        return false;

    auto slot = &_wifi_evt_queue[_wifi_evt_tail & (wifi_evt_cap - 1)];
    WifiQueuedEvent queued = *slot;
    _wifi_evt_tail++;
    const(void)* event_data;
    if (queued.event == WifiEvent.sta_disconnected)
        event_data = &queued.disconnect;
    else if (queued.has_mac)
        event_data = queued.mac.ptr;
    cb(Wifi(0), queued.event, event_data);
    return true;
}

private bool dispatch_one_rx()
{
    auto cb = _rx_cb;
    if (cb is null)
    {
        _wifi_rx_tail = _wifi_rx_head;
        return false;
    }
    if (_wifi_rx_head == _wifi_rx_tail)
        return false;

    auto slot = &_wifi_rx_queue[_wifi_rx_tail & (wifi_rx_cap - 1)];
    size_t length = slot.length;
    WifiVif vif = cast(WifiVif)slot.vif;
    _wifi_rx_dispatch_buffer[0 .. length] = slot.data[0 .. length];
    _wifi_rx_tail++;
    cb(Wifi(0), vif, _wifi_rx_dispatch_buffer[0 .. length]);
    return true;
}

private bool dispatch_one_raw_rx()
{
    WifiQueuedRawRx* frame = take_raw_rx();
    if (!frame)
        return false;
    _raw_rx_cb(Wifi(0), frame.data, frame.rssi, frame.channel);
    free(frame.memory);
    return true;
}

private int fw_vif_index(WifiVif vif)
{
    return vif == WifiVif.sta ? _bl_hw.vif_index_sta : _bl_hw.vif_index_ap;
}

private WifiVif wifi_vif_from_fw_index(ubyte fw_vif_idx)
{
    if (fw_vif_idx == cast(ubyte)_bl_hw.vif_index_sta)
        return WifiVif.sta;
    return WifiVif.ap;
}

private void sta_table_bind_ap(bl_hw* hw, const(sm_connect_ind_body)* body_)
{
    _sta_ap_idx = body_.ap_idx;
    hw.sta_idx = body_.ap_idx;
    if (body_.ap_idx < hw.sta_table.length)
    {
        auto sta = &hw.sta_table[body_.ap_idx];
        sta.sta_addr.array_ = body_.bssid;
        sta.is_used = 1;
        sta.sta_idx = body_.ap_idx;
        sta.vif_idx = body_.vif_idx;
        sta.vlan_idx = body_.vif_idx;
        sta.qos = cast(ubyte)body_.qos;
    }
    if (body_.vif_idx < hw.vif_table.length && body_.ap_idx < hw.sta_table.length)
        hw.vif_table[body_.vif_idx].variant.sta.ap = &hw.sta_table[body_.ap_idx];
}

private void sta_table_unbind_ap(bl_hw* hw, ubyte vif_idx)
{
    if (_sta_ap_idx < hw.sta_table.length)
        hw.sta_table[_sta_ap_idx].is_used = 0;
    if (vif_idx < hw.vif_table.length)
        hw.vif_table[vif_idx].variant.sta.ap = null;
    _sta_ap_idx = ubyte.max;
    hw.sta_idx = -1;
    discard_queued_tx(WifiVif.sta);
}

extern (C) int on_sm_connect_ind(bl_hw* hw, bl_cmd* cmd, ipc_e2a_msg* msg)
{
    auto body_ = cast(sm_connect_ind_body*)&msg.param[0];
    if (body_.status_code == 0)
    {
        if (body_.ap_idx >= hw.sta_table.length)
        {
            return 0;
        }

        ushort freq = *cast(ushort*)(cast(ubyte*)&msg.param[0] + sm_connect_ind_body.sizeof + 800 + 4);
        _current_channel = freq_to_channel(freq);
        if (_current_channel == 0 && body_.ch_idx != 0xff)
            _current_channel = cast(ubyte)(body_.ch_idx + 1);
        sta_table_bind_ap(hw, body_);
        queue_event(WifiEvent.sta_connected, body_);
    }
    else
    {
        sta_table_unbind_ap(hw, body_.vif_idx);
        queue_event(WifiEvent.sta_disconnected, body_);
    }
    return 0;
}

extern (C) int on_sm_disconnect_ind(bl_hw* hw, bl_cmd* cmd, ipc_e2a_msg* msg)
{
    auto body_ = cast(sm_disconnect_ind_body*)&msg.param[0];
    sta_table_unbind_ap(hw, body_.vif_idx);
    queue_event(WifiEvent.sta_disconnected, body_);
    return 0;
}

extern (C) int on_scanu_result_ind(bl_hw* hw, bl_cmd* cmd, ipc_e2a_msg* msg)
{
    auto body_ = cast(scanu_result_ind_body*)&msg.param[0];

    // Payload follows the body and contains the raw 802.11 frame starting
    // at the MAC header. Beacon and probe-response have the same fixed
    // layout: 24-byte MAC hdr + 8 ts + 2 bcn_int + 2 cap + IE list.
    enum size_t HDR_FIXED = 24 + 12;
    ubyte* p = cast(ubyte*)body_ + scanu_result_ind_body.sizeof;
    int frame_len = body_.length;

    const(ubyte)[] ssid;
    if (frame_len > HDR_FIXED + 2)
    {
        ubyte* ies = p + HDR_FIXED;
        int ie_room = frame_len - cast(int)HDR_FIXED;
        // SSID IE has id=0 and is conventionally first.
        if (ie_room >= 2 && ies[0] == 0)
        {
            ubyte ssid_len = ies[1];
            if (ssid_len + 2 <= ie_room)
                ssid = ies[2 .. 2 + ssid_len];
        }
    }

    if (_scan_results_count >= _scan_results.length)
        return 0;   // buffer full -- silently drop

    auto r = &_scan_results[_scan_results_count++];
    r.bssid     = body_.sa;
    r.rssi      = body_.rssi;
    r.channel   = freq_to_channel(body_.center_freq);
    r.band      = body_.band == 0 ? WifiBand._2_4ghz : WifiBand._5ghz;
    r.bandwidth = WifiBandwidth.bw_20mhz;
    r.auth      = WifiAuth.open;
    r.ssid_len  = ssid.length > r.ssid_buf.length ? cast(ubyte)r.ssid_buf.length : cast(ubyte)ssid.length;
    if (r.ssid_len)
        r.ssid_buf[0 .. r.ssid_len] = cast(char[])ssid[0 .. r.ssid_len];
    if (ssid.length != 0 && r.channel != 0 && _sta_ops)
        _sta_ops.scan_result(ssid, r.channel);

    return 0;
}

extern (C) int on_scanu_start_cfm(bl_hw* hw, bl_cmd* cmd, ipc_e2a_msg* msg)
{
    _scan_in_progress = false;
    queue_event(WifiEvent.scan_done, null);
    return 0;
}

// With WPA the firmware leaves it to the authenticator to say when a client has joined.
void ap_client_joined(ubyte sta_idx, ref const ubyte[6] mac)
{
    if (sta_idx < _bl_hw.sta_table.length)
    {
        auto sta = &_bl_hw.sta_table[sta_idx];
        sta.sta_addr.array_ = mac;
        sta.is_used = 1;
        sta.sta_idx = sta_idx;
        sta.vif_idx = cast(ubyte)_bl_hw.vif_index_ap;
        sta.vlan_idx = sta.vif_idx;
    }
    queue_event(WifiEvent.ap_sta_connected, mac.ptr);
}

extern (C) int on_apm_sta_add_ind(bl_hw* hw, bl_cmd* cmd, ipc_e2a_msg* msg)
{
    auto body_ = cast(apm_sta_add_ind_body*)&msg.param[0];
    if (body_.sta_idx < hw.sta_table.length)
    {
        auto sta = &hw.sta_table[body_.sta_idx];
        sta.sta_addr.array_ = body_.sta_addr;
        sta.is_used = 1;
        sta.sta_idx = body_.sta_idx;
        sta.vif_idx = body_.vif_idx;
        sta.vlan_idx = body_.vif_idx;
        sta.qos = cast(ubyte)((body_.flags & 1) != 0);
        sta.rssi = body_.rssi;
        sta.data_rate = body_.data_rate;
        sta.tsflo = body_.tsflo;
        sta.tsfhi = body_.tsfhi;
    }

    queue_event(WifiEvent.ap_sta_connected, body_.sta_addr.ptr);
    return 0;
}

extern (C) int on_apm_sta_del_ind(bl_hw* hw, bl_cmd* cmd, ipc_e2a_msg* msg)
{
    auto body_ = cast(apm_sta_del_ind_body*)&msg.param[0];
    ubyte[6] sta_mac = 0;
    bool have_sta_mac = false;
    if (body_.sta_idx < _bl_hw.sta_table.length)
    {
        sta_mac = _bl_hw.sta_table[body_.sta_idx].sta_addr.array_;
        have_sta_mac = _bl_hw.sta_table[body_.sta_idx].is_used != 0;
        _bl_hw.sta_table[body_.sta_idx].is_used = 0;
    }
    // DEL_IND body has no MAC, so copy it out of sta_table before clearing.
    if (have_sta_mac)
        queue_event(WifiEvent.ap_sta_disconnected, sta_mac.ptr);
    return 0;
}

extern (C) int on_apm_sta_connect_timeout_ind(bl_hw* hw, bl_cmd* cmd, ipc_e2a_msg* msg)
{
    return 0;
}

private ubyte freq_to_channel(ushort mhz) pure
{
    if (mhz == 2484)
        return 14;
    if (mhz >= 2412 && mhz <= 2472)
        return cast(ubyte)((mhz - 2412) / 5 + 1);
    if (mhz >= 5180 && mhz <= 5825)
        return cast(ubyte)((mhz - 5180) / 5 + 36);
    return 0;
}
}

package bool bytes_equal(const(ubyte)[] a, const(ubyte)[] b) pure nothrow @nogc
{
    if (a.length != b.length)
        return false;
    foreach (i; 0 .. a.length)
        if (a[i] != b[i])
            return false;
    return true;
}

// ====================================================================
// VIF lifecycle helpers
// ====================================================================

// Linux nl80211_iftype values used by bl_send_add_if.
version (WifiMacOwn) {} else
{
private enum NL80211_IFTYPE_STATION = 2;
private enum NL80211_IFTYPE_AP      = 3;
private enum NL80211_IFTYPE_MONITOR = 6;

// Station traffic only works on interface 0, so it is added first and stays until close.
private bool add_vif_sta()
{
    mm_add_if_cfm cfm;
    _vif_mac_sta = _default_mac;
    int r = bl_send_add_if(&_bl_hw, _vif_mac_sta.ptr, NL80211_IFTYPE_STATION, false, &cfm);
    if (r != 0 || cfm.status != 0)
        return false;
    _bl_hw.vif_index_sta = cfm.inst_nbr;
    _bl_hw.vif_table[cfm.inst_nbr].dev = &_wifi_dummy_netif;
    _bl_hw.vif_table[cfm.inst_nbr].up = true;
    return true;
}

private bool start_sta()
{
    if (!_sta_started)
        queue_event(WifiEvent.sta_started, null);
    _sta_started = true;
    return true;
}

private bool stop_sta()
{
    if (!_sta_started)
        return true;
    // The interface stays, so the firmware has to be told to leave.
    if (!wifi_hw_sta_disconnect(0))
        return false;
    _sta_started = false;
    queue_event(WifiEvent.sta_stopped, null);
    return true;
}

private bool ensure_vif_ap()
{
    if (_bl_hw.vif_index_ap >= 0)
        return true;
    mm_add_if_cfm cfm;
    _vif_mac_ap = _default_mac;
    _vif_mac_ap[5] ^= 1;     // the only bit the MAC lets a second interface differ in
    int r = bl_send_add_if(&_bl_hw, _vif_mac_ap.ptr, NL80211_IFTYPE_AP, false, &cfm);
    if (r != 0 || cfm.status != 0)
        return false;
    _bl_hw.vif_index_ap = cfm.inst_nbr;
    _bl_hw.vif_table[cfm.inst_nbr].dev = &_wifi_dummy_netif;
    _bl_hw.vif_table[cfm.inst_nbr].up = true;
    return true;
}

private bool tear_down_vif_ap()
{
    if (_bl_hw.vif_index_ap < 0)
        return true;
    if (_ap_ops)
        _ap_ops.stop(cast(ubyte)_bl_hw.vif_index_ap);
    bl_send_remove_if(&_bl_hw, cast(ubyte)_bl_hw.vif_index_ap);
    _bl_hw.vif_index_ap = -1;
    discard_queued_tx(WifiVif.ap);
    return true;
}

private bool start_monitor()
{
    // The firmware ignores this request's enable flag. It always restarts the PHY on channel 6 and wakes the MAC,
    // so there is nothing to turn off when leaving.
    mm_monitor_cfm cfm;
    if (bl_send_monitor_enable(&_bl_hw, &cfm) != 0 || cfm.status != 0)
        return false;
    _monitor_alone = true;
    _current_channel = 6;
    return !_configured_channel || wifi_hw_set_channel(0, _configured_channel);
}
}

// Widens the MAC's receive filter for a monitor. The firmware replaces the whole filter when an
// interface comes or goes, so this runs with every service call and takes any value but ours as the firmware's.
package void update_rx_filter(bool everything, bool networks = false)
{
    enum uint every_network = 1 << 4, every_address = 1 << 6, all_management = 0xAF00, all_data = 0x7F00_0000;

    if (!_bl_hw.is_up)
        return;
    uint filter = mm_env.host_filter;
    if (!_wide_rx_filter || filter != _wide_rx_filter)
        _normal_rx_filter = filter;
    _wide_rx_filter = everything ? _normal_rx_filter | every_network | every_address | all_management | all_data : networks ? _normal_rx_filter | every_network : 0;
    uint wanted = _wide_rx_filter ? _wide_rx_filter : _normal_rx_filter;
    if (wanted == filter)
        return;
    mm_env.host_filter = wanted;
    *cast(uint*)cast(size_t)0x24B0_0060 = wanted | mm_env.firmware_filter;
}

private ushort channel_to_freq(ubyte ch, WifiBand band) pure
{
    if (band == WifiBand._5ghz || ch >= 36)
        return cast(ushort)(5180 + (ch - 36) * 5);
    if (ch == 14)
        return 2484;
    return cast(ushort)(2412 + (ch - 1) * 5);
}
