// IPQ4018 USB3 controller: a DWC3 held in host role, on its high-speed PHY alone.
module urt.driver.ipq4018.usb;

import core.volatile : volatileLoad, volatileStore;

import urt.driver.usb : UsbSpeed;
import urt.system : sleep;
import urt.time : MonoTime, getTime, msecs;

nothrow @nogc:


enum size_t xhci_base = 0x08A0_0000;
enum uint xhci_irq = 32 + 132;
enum UsbSpeed xhci_max_speed = UsbSpeed.high;
enum bool xhci_mtk = false;

size_t dma_phys(const(void)* p)
    => cast(size_t)p;

void dma_barrier()
{
    asm nothrow @nogc { "dsb sy" ::: "memory"; }
}

void xhci_write(uint* r, uint v)
{
    volatileStore(r, v);
}

bool xhci_start()
{
    write(gcc + usb30_mock_utmi_cfg, 1 << 8 | 19);    // FEPLL200 / 10
    clear_set(gcc + usb30_mock_utmi_cmd, 0, 1);
    MonoTime until = getTime() + 10.msecs;
    while (read(gcc + usb30_mock_utmi_cmd) & 1)
        if (getTime() > until)
            return false;
    foreach (clock; [ usb3_master_cbcr, usb3_sleep_cbcr, usb3_mock_utmi_cbcr ])
        clear_set(gcc + clock, 0, 1);

    write(tcsr_usb_hsphy_mode, 0x00E7_00E7);

    clear_set(gcc + usb3_phy_resets, 0, hsphy_por);
    sleep(10.msecs);
    clear_set(gcc + usb3_phy_resets, 0, hsphy_srif);
    sleep(10.msecs);
    clear_set(gcc + usb3_phy_resets, hsphy_srif, 0);
    sleep(10.msecs);
    clear_set(gcc + usb3_phy_resets, hsphy_por, 0);

    clear_set(xhci_base + gusb3pipectl, pipectl_susphy | pipectl_ux_exit_px, 0);
    clear_set(xhci_base + gusb2phycfg, usb2phycfg_susphy, usb2phycfg_enblslpm);
    clear_set(xhci_base + gctl, gctl_scaledown | gctl_disscramble | gctl_prtcapdir, gctl_prtcap_host);
    return true;
}

void xhci_stop()
{
    clear_set(gcc + usb3_phy_resets, 0, hsphy_por);
    sleep(10.msecs);
    clear_set(gcc + usb3_phy_resets, 0, hsphy_srif);
}


private:

enum : uint
{
    gcc                     = 0x0180_0000,
    usb30_mock_utmi_cmd     = 0x1E000,
    usb30_mock_utmi_cfg     = 0x1E004,
    usb3_master_cbcr        = 0x1E028,
    usb3_sleep_cbcr         = 0x1E02C,
    usb3_mock_utmi_cbcr     = 0x1E030,
    usb3_phy_resets         = 0x1E038,
    hsphy_srif              = 1 << 2,
    hsphy_por               = 1 << 4,

    tcsr_usb_hsphy_mode     = 0x0194_B00C,

    gctl                    = 0xC110,
    gctl_disscramble        = 1 << 3,
    gctl_scaledown          = 3 << 4,
    gctl_prtcapdir          = 3 << 12,
    gctl_prtcap_host        = 1 << 12,
    gusb2phycfg             = 0xC200,
    usb2phycfg_susphy       = 1 << 6,
    usb2phycfg_enblslpm     = 1 << 8,
    gusb3pipectl            = 0xC2C0,
    pipectl_susphy          = 1 << 17,
    pipectl_ux_exit_px      = 1 << 27,
}

uint read(uint addr)
    => volatileLoad(cast(uint*)addr);

void write(uint addr, uint value)
{
    volatileStore(cast(uint*)addr, value);
}

void clear_set(uint addr, uint clear, uint set)
{
    write(addr, (read(addr) & ~clear) | set);
}
