// MT7621 SSUSB: an xHCI behind MediaTek's port-control block, with one USB3 and two USB2 T-PHY ports.
module urt.driver.mt7621.usb;

import core.volatile : volatileStore;

import urt.driver.mt7621 : mmio_read, mmio_write, sysctl_base, sysc_system_config0;
import urt.driver.usb : UsbSpeed;
import urt.system : sleep;
import urt.time : MonoTime, getTime, msecs;

nothrow @nogc:


enum size_t xhci_base = 0xBE1C_0000;
enum uint xhci_irq = 22;
enum UsbSpeed xhci_max_speed = UsbSpeed.super_;
enum bool xhci_mtk = true;

size_t dma_phys(const(void)* p)
    => cast(size_t)p & 0x1FFF_FFFF;

void dma_barrier()
{
    asm nothrow @nogc { "sync" ::: "memory"; }
}

void xhci_write(uint* r, uint v)
{
    volatileStore(r, v);
}

bool xhci_start()
{
    if (!_pll_set)
    {
        // The PHY's reset values suit a 20 MHz crystal; U-Boot's lowlevel_init carries the other two.
        uint xtal = mmio_read(sysctl_base + sysc_system_config0) >> 6 & 7;
        if (xtal >= 3)
            foreach (ref r; pll_setup)
                mmio_write(xhci_base + r.offset, xtal >= 6 ? r.mhz25 : r.mhz40);
        _pll_set = true;
    }

    clear_set(ippc + ip_pw_ctr0, 0, 1);
    sleep(1.msecs);
    clear_set(ippc + ip_pw_ctr0, 1, 0);
    clear_set(ippc + ip_pw_ctr2, 0, 1);
    uint ports = mmio_read(ippc + ip_xhci_cap);
    clear_set(ippc + ip_pw_ctr1, 1, 0);
    foreach (i; 0 .. ports & 0xFF)
        clear_set(ippc + u3_ctrl + i * 8, port_pdn | port_dis, port_host_sel);
    foreach (i; 0 .. ports >> 8 & 0xFF)
        clear_set(ippc + u2_ctrl + i * 8, port_pdn | port_dis, port_host_sel);

    uint want = sts1_syspll_stable | sts1_ref_rst | sts1_sys125_rst | sts1_xhci_rst | (ports & 0xFF ? sts1_u3_mac_rst : 0);
    MonoTime until = getTime() + 20.msecs;
    while ((mmio_read(ippc + ip_pw_sts1) & want) != want)
        if (getTime() > until)
            return false;

    foreach (com; u2_com)
    {
        clear_set(com + u2_dtm0, dtm0_force_uart | dtm0_force_suspendm, 0);
        clear_set(com + u2_dtm0, dtm0_function_mask, 0);
        clear_set(com + u2_dtm1, dtm1_uart_en, 0);
        clear_set(com + u2_acr0, 0, acr0_intr_en);
        clear_set(com + u2_acr5, acr5_hs_100u_u3_en, 0);
        clear_set(com + u2_acr4, acr4_gpio_ctl, 0);
        clear_set(com + u2_acr6, acr6_bc11_sw_en | acr6_sqth, 2);
        clear_set(com + u2_acr6, 0, acr6_otg_vbuscmp_en);
        clear_set(com + u2_dtm1, dtm1_sessend, dtm1_vbusvalid | dtm1_avalid);
    }
    return true;
}

void xhci_stop()
{
    clear_set(ippc + ip_pw_ctr1, 0, 1);
}


private:

struct PllSetup
{
    uint offset;
    uint mhz40;
    uint mhz25;
}

immutable PllSetup[13] pll_setup = [
    PllSetup(0x10784, 0x0020_201A, 0x0020_201A),
    PllSetup(0x10C20, 0x0008_0104, 0x0008_0004),
    PllSetup(0x10C1C, 0x1818_181E, 0x1818_1819),
    PllSetup(0x10C24, 0x1E40_0000, 0x1800_0000),
    PllSetup(0x10C38, 0x0025_0073, 0x0025_004A),
    PllSetup(0x10C40, 0x0071_004A, 0x0048_004A),
    PllSetup(0x10B24, 0x0000_0140, 0x0000_0190),
    PllSetup(0x10B10, 0x2380_0000, 0x1C00_0000),
    PllSetup(0x10B04, 0x2000_0005, 0x2000_0004),
    PllSetup(0x10B08, 0x1220_3200, 0x0F20_3200),
    PllSetup(0x10B2C, 0x0140_0028, 0x0140_0028),
    PllSetup(0x10A40, 0xFFFF_0001, 0xFFFF_0001),
    PllSetup(0x10A44, 0x0006_0001, 0x0006_0001),
];

immutable uint[2] u2_com = [ 0xBE1D_0800, 0xBE1D_1000 ];

enum : uint
{
    ippc            = 0xBE1D_0700,
    ip_pw_ctr0      = 0x00,
    ip_pw_ctr1      = 0x04,
    ip_pw_ctr2      = 0x08,
    ip_pw_sts1      = 0x10,
    ip_xhci_cap     = 0x24,
    u3_ctrl         = 0x30,
    u2_ctrl         = 0x50,

    port_dis        = 1 << 0,
    port_pdn        = 1 << 1,
    port_host_sel   = 1 << 2,

    sts1_syspll_stable  = 1 << 0,
    sts1_ref_rst        = 1 << 8,
    sts1_sys125_rst     = 1 << 10,
    sts1_xhci_rst       = 1 << 11,
    sts1_u3_mac_rst     = 1 << 16,

    u2_acr0         = 0x00,
    u2_acr5         = 0x14,
    u2_acr6         = 0x18,
    u2_acr4         = 0x20,
    u2_dtm0         = 0x68,
    u2_dtm1         = 0x6C,

    acr0_intr_en            = 1 << 5,
    acr5_hs_100u_u3_en      = 1 << 11,
    acr6_sqth               = 0xF,
    acr6_otg_vbuscmp_en     = 1 << 20,
    acr6_bc11_sw_en         = 1 << 23,
    acr4_gpio_ctl           = 3 << 8,
    dtm0_force_uart         = 1 << 26,
    dtm0_force_suspendm     = 1 << 18,
    dtm0_function_mask      = 1 << 23 | 1 << 21 | 1 << 20 | 1 << 19 | 1 << 17 | 0xF << 10 | 1 << 7 | 1 << 6 | 3 << 4 | 1 << 2,
    dtm1_uart_en            = 1 << 16,
    dtm1_vbusvalid          = 1 << 5,
    dtm1_sessend            = 1 << 4,
    dtm1_avalid             = 1 << 2,
}

__gshared bool _pll_set;

void clear_set(uint addr, uint clear, uint set)
{
    mmio_write(addr, (mmio_read(addr) & ~clear) | set);
}
