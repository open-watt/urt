/// Platform services Realtek's WLAN driver expects outside its OS layer.
///
/// Covers interrupt registration, the KM0 message channel, power management,
/// the driver's event and receive notifications, the per-interface addresses
/// it consults, and the ROM mbedTLS allocator. The SDK implements these in
/// FreeRTOS, lwIP and its wifi_conf layer; here they forward to uRT.
module urt.driver.ameba.wlan_glue;

nothrow @nogc:


/// Events the driver reports, numbered as the SDK's `WIFI_EVENT_*`.
enum WlanEvent : uint
{
    connect = 0,
    disconnect = 1,
    fourway_handshake_done = 2,
    scan_result = 3,
    scan_done = 4,
    reconnection_fail = 5,
    send_action_done = 6,
    rx_management = 7,
    station_assoc = 8,
    station_disassoc = 9,
    no_network = 14,
    icv_error = 17,
    challenge_fail = 18,
    softap_start = 19,
    softap_stop = 20,
}

alias WlanEventHandler = void function(WlanEvent event, const(ubyte)[] data, int flags) nothrow @nogc;
alias WlanReceiveHandler = void function(int netif, uint length) nothrow @nogc;

/// Receives driver events, from the driver's tasks.
__gshared WlanEventHandler wlan_event_handler;
/// Called from the receive task with a frame waiting in `rltk_wlan_get_recv_skb`; consume it before returning.
__gshared WlanReceiveHandler wlan_receive_handler;

extern(C) void wifi_indication(uint event, char* buffer, int length, int flags)
{
    if (wlan_event_handler)
        wlan_event_handler(cast(WlanEvent)event, (cast(const(ubyte)*)buffer)[0 .. buffer && length > 0 ? length : 0], flags);
}

extern(C) void netif_rx(int netif, uint length)
{
    if (wlan_receive_handler)
        wlan_receive_handler(netif, length);
}

/// Translates the driver's wireless-extension notifications, as the SDK's wifi_util does.
extern(C) void wext_wlan_indicate(uint command, void* request, char* extra)
{
    enum uint get_ap = 0x8B15, get_scan = 0x8B19, custom = 0x8C02, management = 0x8C10;

    auto point = cast(RequestPoint*)request;
    switch (command)
    {
        case get_ap:
            auto address = cast(ubyte*)request;
            if (address[1] != arphrd_ether)
                break;
            const mac = address[2 .. 8];
            if (mac == [0, 0, 0, 0, 0, 0])
                wifi_indication(WlanEvent.disconnect, cast(char*)mac.ptr, 8, 0);
            else
                wifi_indication(WlanEvent.connect, cast(char*)mac.ptr, 6, 0);
            break;
        case custom:
            if (!extra)
                break;
            if (starts_with(extra, "Softap Start"))
                return wifi_indication(WlanEvent.softap_start, null, 0, 0);
            if (starts_with(extra, "Softap Stop"))
                return wifi_indication(WlanEvent.softap_stop, null, 0, 0);
            if (request && starts_with(extra, "STA Disassoc"))
                return wifi_indication(WlanEvent.station_disassoc, cast(char*)request + 2, 6, 0);
            if (request && starts_with(extra, "STA Assoc"))
                return wifi_indication(WlanEvent.station_assoc, cast(char*)point.pointer, point.length, 0);
            foreach (ref e; custom_events)
            {
                if (starts_with(extra, e.text))
                {
                    wifi_indication(e.event, extra, cast(int)e.text.length, 0);
                    break;
                }
            }
            break;
        case get_scan:
            if (point.pointer)
                wifi_indication(WlanEvent.scan_result, cast(char*)point.pointer, point.length, 0);
            else
                wifi_indication(WlanEvent.scan_done, null, 0, 0);
            break;
        case management:
            wifi_indication(WlanEvent.rx_management, cast(char*)point.pointer, point.length, point.flags);
            break;
        default:
            break;
    }
}


private enum ubyte arphrd_ether = 1;

package struct RequestPoint
{
    void* pointer;
    ushort length;
    ushort flags;
}

private struct CustomEvent
{
    string text;
    WlanEvent event;
}

private immutable CustomEvent[5] custom_events = [
    CustomEvent("WPA/WPA2 handshake done", WlanEvent.fourway_handshake_done),
    CustomEvent("RECONNECTION FAILURE", WlanEvent.reconnection_fail),
    CustomEvent("No Assoc Network After Scan Done", WlanEvent.no_network),
    CustomEvent("ICV Eror", WlanEvent.icv_error),
    CustomEvent("Auth Challenge Fail", WlanEvent.challenge_fail),
];

private bool starts_with(const(char)* s, string prefix)
{
    foreach (i, c; prefix)
        if (s[i] != c)
            return false;
    return true;
}

version (AmebaD)
{
    public import urt.driver.ameba.wlan_station : WlanNetif, wlan_netif;

    /// Accepts IPv4 addressed to the interface, to broadcast or multicast, or anything before an address is assigned.
    extern(C) int netif_is_valid_IP(int netif, ubyte* destination)
    {
        const ref n = wlan_netif[netif];
        const ip = destination[0 .. 4];
        if (n.ip == [0, 0, 0, 0] || ip == n.ip || (ip[0] & 0xF0) == 0xE0 || ip == [255, 255, 255, 255])
            return 1;
        foreach (i; 0 .. 4)
            if ((ip[i] | n.netmask[i]) != 0xFF)
                return 0;
        return 1;
    }
}

version (AmebaD):

import urt.driver.ameba.gpio : gpio_pad_shutdown;
import urt.driver.ameba.ipc : ipc_send;
import urt.driver.irq : irq_handler_set, irq_line_disable, irq_line_enable, irq_line_set_priority;
import urt.log;
import urt.mem : memset;

void wlan_set_ipv4(int netif, const ubyte[4] ip, const ubyte[4] netmask, const ubyte[4] gateway)
{
    wlan_netif[netif].ip = ip;
    wlan_netif[netif].netmask = netmask;
    wlan_netif[netif].gateway = gateway;
}


extern(C):

alias IRQ_FUN = uint function(void* data) nothrow @nogc;

// Interrupts. The ROM versions edit the ROM vector table, which uRT does not use.

int irq_register(IRQ_FUN handler, int irq, uint data, uint priority)
{
    if (irq < 0 || irq >= handlers.length)
        return 0;
    handlers[irq] = Registration(handler, cast(void*)data);
    irq_handler_set(irq, &dispatch);
    // Callers pass the SDK's 0-7 levels already shifted left by one; spread them over uRT's 0-255 scale.
    irq_line_set_priority(irq, cast(ubyte)((priority > 15 ? 15 : priority) << 4));
    return 1;
}

int irq_unregister(int irq)
{
    if (irq < 0 || irq >= handlers.length)
        return 0;
    irq_line_disable(irq);
    irq_handler_set(irq, null);
    handlers[irq] = Registration.init;
    return 1;
}

void irq_enable(int irq)
{
    irq_line_enable(irq);
}

void irq_disable(int irq)
{
    irq_line_disable(irq);
}


/// The driver can program logical eFuse from its configuration paths; this board's eFuse is never written.
uint EFUSE_LogicalMap_Write(uint address, uint count, ubyte* data)
{
    writeWarning("wlan: refused eFuse write of ", count, " bytes at ", address);
    return 0;
}


// Driver messages printed through rtl_stdio.c, without the trailing line break.
void ameba_wlan_print(const(char)* text, size_t length)
{
    const(char)[] line = text[0 .. length];
    while (line.length && (line[$ - 1] == '\n' || line[$ - 1] == '\r'))
        line = line[0 .. $ - 1];
    if (line.length)
        writeDebug("wlan: ", line);
}

// Antenna diversity switches its pads on and off; ENABLE is 1, as in the SDK.
void PAD_CMD(ubyte pin, ubyte enable)
{
    gpio_pad_shutdown(pin, enable == 0);
}

// The driver tells KM0 about firmware and power state on the shared channels.

void ipc_send_message(ubyte channel, uint message)
{
    ipc_send(channel, message);
}


// Power management. KM4 stays awake while the driver is open, so there is nothing to suspend.

uint pmu_get_max_sleep_time() => 0;
uint pmu_get_roaming_awake() => 0;
void pmu_reset_awake(ubyte type) {}
uint pmu_set_sysactive_time(uint timeout_ms) => 0;
void pmu_register_sleep_callback(uint device, void* sleep, void* sleep_param, void* wake, void* wake_param) {}
void pmu_unregister_sleep_callback(uint device) {}

__gshared ubyte roaming_type_flag;
__gshared ubyte roaming_awake_rssi_range;
__gshared ubyte roaming_normal_rssi_range;

/// `WIFICFG_TypeDef`, with the SDK defaults.
__gshared uint[4] rtk_wifi_config = [
    0, // wifi_app_ctrl_tdma
    0, // wifi_ultra_low_power
    1, // km4_cache_enable: the driver keeps DMA buffers coherent
    1, // km0_dslp_force_reinit
];

// eFuse and flash are only touched between driver calls, which never interleave.
void device_mutex_lock(uint device) {}
void device_mutex_unlock(uint device) {}


void netif_post_sleep_processing() {}

ubyte* rltk_wlan_get_ip(int netif) => wlan_netif[netif].ip.ptr;
ubyte* rltk_wlan_get_gw(int netif) => wlan_netif[netif].gateway.ptr;
ubyte* rltk_wlan_get_gwmask(int netif) => wlan_netif[netif].netmask.ptr;


// Features this port does not build: enterprise authentication and SoftAP client management.

int get_eap_method() => 0;
int get_eap_phase() => 0;
void eap_autoreconnect_hdl(ubyte method) {}
int wext_del_station(const(char)* ifname, ubyte* mac) => -1;
int wext_set_adaptivity(uint mode) => 0;
int wifi_get_associated_client_list(void* buffer, ushort length) => -1;

// Parts of the driver that never run here. vendor.mk has the linker send the driver's own calls to these, which
// drops the originals. Networks are open or WPA2 with CCMP, without protected management frames.
int __wrap_rtw_wep_encrypt() => 0;
int __wrap_rtw_wep_decrypt() => 0;
int __wrap_rtw_tkip_encrypt() => 0;
int __wrap_rtw_tkip_decrypt() => 0;
int __wrap_rtw_gcmp_encrypt() => 0;
int __wrap_rtw_gcmp_decrypt() => 0;
int __wrap__bip_gcmp_protect() => 0;
int __wrap_omac1_aes_128() => -1;
void __wrap_phydm_dm_summary() {}


// Allocation accounting the driver keeps for its debug commands. The released
// archive is built without it and passes null for both.

void init_mem_monitor(void* table, int* used)
{
    if (table)
    {
        auto head = cast(void**)table;
        head[0] = table;
        head[1] = table;
    }
    if (used)
        *used = 0;
}

void deinit_mem_monitor(void* table, int* used) {}


// ROM mbedTLS allocates through a table in ROM-reserved RAM. Clearing it leaves the hardware
// crypto hooks unset, so the ROM uses its software ciphers.

int mbedtls_platform_set_calloc_free(void* function(size_t, size_t) nothrow @nogc calloc, void function(void*) nothrow @nogc free)
{
    memset(&rom_ssl_ram_map, 0, rom_ssl_ram_map.sizeof);
    rom_ssl_ram_map[0] = cast(void*)calloc;
    rom_ssl_ram_map[1] = cast(void*)free;
    p_rom_ssl_ram_map = &rom_ssl_ram_map;
    return 0;
}

// Sized to the ROM reservation: __rom_bss_end_ns__ less the map's address.
extern __gshared void*[16] rom_ssl_ram_map;
extern __gshared void* p_rom_ssl_ram_map;

ushort _htons(ushort x) => cast(ushort)(x << 8 | x >> 8);
ushort _ntohs(ushort x) => _htons(x);


extern(D):
private:

struct Registration
{
    IRQ_FUN handler;
    void* data;
}

__gshared Registration[64] handlers;

void dispatch(uint irq)
{
    auto r = handlers[irq];
    if (r.handler)
        r.handler(r.data);
}
