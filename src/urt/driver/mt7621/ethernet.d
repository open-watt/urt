module urt.driver.mt7621.ethernet;

import urt.attribute : optStrategy; // code that only opens, closes or regroups ports is built for size
import urt.driver.dma;
import urt.driver.ethernet : EthernetConfig, EthLinkCallback, EthLinkEvent, EthLinkInfo, EthReadyCallback, EthRxCallback, EthRxInfo, EthSpeed;
import urt.driver.irq : irq_handler_set, irq_line_disable, irq_line_enable;
import urt.driver.mt7621 : mmio_read, mmio_write, sysctl_base;
import urt.system : sleep;
import urt.time : msecs;

nothrow @nogc:

// GE1 fronts the MT7530: frames to and from the CPU port carry the MediaTek special tag, which this
// driver adds and strips in software so callers see plain frames plus a front-port number. Opened as one port, the
// MT7530 bridges its front ports and the CPU like any other station, with no tag. GE2 is one port on an
// RGMII PHY, the AR8033 whose fibre side faces the SFP cage on the hEX S; that side is 1000BASE-X only.
enum uint num_ethernet = 2;
enum bool has_eth_timestamp = false;
enum bool has_eth_gigabit = true;
enum bool has_eth_pin_select = false;
enum bool has_eth_tx_checksum = false;

enum uint num_front_ports = 5;

const(char)[] eth_hw_name(uint mac)
    => mac == 0 ? "ge1" : "ge2";

const(char)[] eth_hw_switch_name(uint mac)
    => mac == 0 ? "switch0" : null;

uint eth_hw_ports(uint mac)
    => mac == 0 ? num_front_ports : 1;

// Runs before any interface opens, so early output can already leave the box.
void eth_hw_init()
{
    import urt.driver.mt7621 : sysctl_base, sysc_rstctrl;
    enum uint rst_eth_fe_ppe0 = (1 << 23) | (1 << 6) | (1u << 31);
    mmio_write(sysctl_base + sysc_rstctrl, mmio_read(sysctl_base + sysc_rstctrl) | rst_eth_fe_ppe0);
    sleep(1.msecs);
    mmio_write(sysctl_base + sysc_rstctrl, mmio_read(sysctl_base + sysc_rstctrl) & ~rst_eth_fe_ppe0);
    sleep(10.msecs);

    mmio_write(fe_base + gmac0_mcr, mcr_fixed_1g);
    mmio_write(fe_base + gmac1_mcr, mcr_fixed_1g & ~mcr_force_link);
    mmio_write(fe_base + gdma1_fwd_cfg, (mmio_read(fe_base + gdma1_fwd_cfg) & 0xFFFF_0000) | gdma_strip_crc);
    mmio_write(fe_base + gdma2_fwd_cfg, (mmio_read(fe_base + gdma2_fwd_cfg) & 0xFFFF_0000) | gdma_strip_crc);
    mmio_write(sysctl_base + sysc_syscfg1, mmio_read(sysctl_base + sysc_syscfg1) & ~syscfg1_ge2_mode);
    mmio_write(sysctl_base + sysc_gpio_mode, mmio_read(sysctl_base + sysc_gpio_mode) & ~gpio_mode_rgmii2);
    // The receive side neither parses nor untags the special tag: both are one switch for every GDMA,
    // and would take GE2's real 802.1Q headers with GE1's tag. Linux does the same with a MAC off the switch.
    mmio_write(fe_base + cdmp_ig_ctrl, mmio_read(fe_base + cdmp_ig_ctrl) & ~cdm_stag_en);
    mmio_write(fe_base + cdmp_eg_ctrl, 0);

    import urt.mem.alloc : alloc, free, MemFlags;
    auto packets = alloc(tx_count * tx_buf_size + rx_count * rx_buf_size, dma_buffer_alignment);
    if (!packets.ptr)
        return;
    auto dma = alloc(dma_bytes, 32, MemFlags.dma);
    if (!dma.ptr)
    {
        free(packets);
        return;
    }
    immutable base = cast(uint)dma.ptr;
    uint* fq = cast(uint*)uncached(base + fq_ring_off);
    _tx = cast(uint*)uncached(base + tx_ring_off);
    _rx = cast(uint*)uncached(base + rx_ring_off);
    _tx_buf = cast(ubyte*)packets.ptr;
    _rx_buf = _tx_buf + tx_count * tx_buf_size;
    _tx_phys = phys(base + tx_ring_off);

    immutable fq_phys = phys(base + fq_ring_off);
    immutable fq_buf_phys = phys(base + fq_buf_off);
    foreach (i; 0 .. fq_count)
    {
        fq[i * 4 + 0] = fq_buf_phys + i * fq_page;
        fq[i * 4 + 1] = fq_phys + (i + 1) * 16;
        fq[i * 4 + 2] = fq_page << 16;
        fq[i * 4 + 3] = 0;
    }
    mmio_write(fe_base + qdma_fq_head, fq_phys);
    mmio_write(fe_base + qdma_fq_tail, fq_phys + (fq_count - 1) * 16);
    mmio_write(fe_base + qdma_fq_count, (fq_count << 16) | fq_count);
    mmio_write(fe_base + qdma_fq_blen, fq_page << 16);

    foreach (i; 0 .. tx_count)
    {
        _tx[i * 4 + 0] = 0;
        _tx[i * 4 + 1] = tx_desc_phys((i + 1) % tx_count);
        _tx[i * 4 + 2] = txd3_ls0 | txd3_owner_cpu;
        _tx[i * 4 + 3] = 0;
    }
    _tx_next = 0;
    mmio_write(fe_base + qdma_ctx_ptr, tx_desc_phys(0));
    mmio_write(fe_base + qdma_dtx_ptr, tx_desc_phys(0));
    mmio_write(fe_base + qdma_crx_ptr, tx_desc_phys(tx_count - 1));
    mmio_write(fe_base + qdma_drx_ptr, tx_desc_phys(tx_count - 1));
    mmio_write(fe_base + qdma_qtx_cfg, (qdma_res_thres << 8) | qdma_res_thres);
    mmio_write(fe_base + qdma_qtx_sch, qtx_sch_leaky_bucket_en | qtx_sch_leaky_bucket_size | qtx_sch_min_rate_en | (1 << 20) | (4 << 16));
    mmio_write(fe_base + qdma_tx_sch_rate, qdma_tx_sch_max_wfq | (qdma_tx_sch_max_wfq << 16));
    mmio_write(fe_base + qdma_fc_th, fc_thres_drop_mode | fc_thres_drop_en | fc_thres_min);
    mmio_write(fe_base + qdma_hred, 0);
    mmio_write(fe_base + qdma_glo_cfg, dma_tx_en | dma_tx_bt_32dwords | dma_ndp_co_pro | dma_tx_wb_ddone);

    dma_prepare_rx(_rx_buf, rx_count * rx_buf_size);
    immutable rx_buf_phys = phys(cast(uint)_rx_buf);
    foreach (i; 0 .. rx_count)
    {
        _rx[i * 4 + 0] = rx_buf_phys + i * rx_buf_size;
        _rx[i * 4 + 1] = rx_buf_size << 16;
        _rx[i * 4 + 2] = 0;
        _rx[i * 4 + 3] = 0;
    }
    _rx_calc = rx_count - 1;
    mmio_write(fe_base + pdma_rx_ptr, phys(base + rx_ring_off));
    mmio_write(fe_base + pdma_rx_cnt, rx_count);
    mmio_write(fe_base + pdma_rst_idx, pdma_rst_drx_idx0);
    mmio_write(fe_base + pdma_rx_crx, _rx_calc);
    mmio_write(fe_base + pdma_irq_mask, 0);
    mmio_write(fe_base + pdma_glo_cfg, dma_rx_en | dma_rx_bt_32dwords | dma_multi_en);

    _ready = switch_init();
}

@optStrategy("optsize")
bool eth_hw_open(uint mac, uint port, ref const EthernetConfig cfg, EthRxCallback rx, EthLinkCallback link, void* context)
{
    if (!_ready)
        return false;
    immutable slot = mac == 0 ? port : ge2_slot;
    if (slot < cpu_slot && !_regroup)
        return false;
    if (mac == 1)
    {
        if (cfg.phy_address < 0 || cfg.phy_address > 31)
            return false;
        _ge2_phy = cast(ubyte)cfg.phy_address;
    }
    if (!port_enable(slot, true))
        return false;
    _ports[slot] = Port(rx, link, context);
    if (mac == 0)
    {
        immutable bit = 1u << slot;
        _link_samples |= bit;
        if ((_enabled & switch_ports) == bit)
        {
            irq_handler_set(switch_irq, &switch_irq_handler);
            irq_line_enable(switch_irq);
        }
    }
    if (_enabled == 1u << slot)
    {
        irq_handler_set(fe_irq, &fe_irq_handler);
        irq_line_enable(fe_irq);
        mmio_write(fe_base + pdma_irq_status, pdma_rx_done_int0);
        mmio_write(fe_base + pdma_irq_mask, pdma_rx_done_int0);
    }
    return true;
}

// A port the switch would not isolate stays open, so the close is retried rather than reported done.
pragma(inline, false)
bool eth_hw_close(uint mac, uint port)
{
    immutable slot = mac == 0 ? port : ge2_slot;
    if (!port_enable(slot, false))
        return false;
    _ports[slot] = Port.init;
    if (mac == 0)
    {
        _link_samples &= ~(1u << slot);
        if (!(_enabled & switch_ports))
        {
            irq_line_disable(switch_irq);
            _switch_irq_pending = false;
        }
    }
    if (_enabled == 0)
    {
        mmio_write(fe_base + pdma_irq_mask, 0);
        irq_line_disable(fe_irq);
    }
    return true;
}

bool eth_hw_tx(uint mac, uint port, const(ubyte)[] frame, bool insert_checksum)
    => mac == 0 ? switch_tx(frame, 1u << port) : fe_tx(frame, txd4_fport_gdm2);

bool eth_hw_checksum_insertable(uint mac, uint port, const(ubyte)[] frame)
    => false;

// The writable GDMA station registers do not identify individual ports.
bool eth_hw_get_hardware_address(uint, uint, ref ubyte[6])
    => false;

// Frames from the CPU carry their own source address, and GDMA1 forwards every frame to the CPU.
bool eth_hw_set_address(uint mac, uint port, ref const ubyte[6] address)
    => true;

bool eth_hw_set_promiscuous(uint mac, uint port, bool enable)
    => true;

bool eth_hw_get_link(uint mac, uint port, ref EthLinkInfo info)
{
    if (mac == 1)
    {
        info.speed = EthSpeed.s1000m;
        return phy_link(info.full_duplex);
    }
    uint pmsr;
    if (!port_status(port, pmsr) || !(pmsr & pmsr_link))
        return false;
    info.speed = (pmsr & pmsr_speed_1000) ? EthSpeed.s1000m : (pmsr & pmsr_speed_100) ? EthSpeed.s100m : EthSpeed.s10m;
    info.full_duplex = (pmsr & pmsr_duplex) != 0;
    return true;
}

bool eth_hw_set_link_mode(uint mac, uint port, bool autonegotiate, EthSpeed speed, bool full_duplex)
    => false;

bool eth_hw_set_port_groups(uint mac, scope const(ubyte)[] groups)
{
    if (!_ready)
        return false;
    // Only reached from here, so a program that never groups ports links none of it.
    _regroup = &switch_apply;
    _groups[] = groups[];
    return switch_apply();
}

void eth_hw_set_ready_callback(EthReadyCallback cb)
{
    _ready_callback = cb;
}

bool eth_hw_service(uint mac, size_t budget)
{
    service_links();
    size_t n;
    while (n < budget)
    {
        immutable i = (_rx_calc + 1) % rx_count;
        uint* d = _rx + i * 4;
        immutable d2 = d[1];
        if (!(d2 & rxd2_ddone))
            break;
        uint slot;
        auto buffer = _rx_buf + i * rx_buf_size;
        dma_complete_rx(buffer, rx_buf_size);
        immutable length = (d2 >> 16) & 0x3FFF;
        ubyte[] frame = length <= rx_buf_size ? rx_frame(buffer, length, (d[3] >> 19) & 7, slot) : null;
        if (frame is null)
            ++_rx_drops;
        else if (_ports[slot].rx is null)
            ++_ports[slot].drops;
        else
        {
            EthRxInfo info;
            _ports[slot].rx(_ports[slot].context, frame, info);
        }
        dma_prepare_rx(buffer, rx_buf_size);
        d[1] = rx_buf_size << 16;
        _rx_calc = i;
        ++n;
    }
    if (n)
        mmio_write(fe_base + pdma_rx_crx, _rx_calc);

    if (n == budget)
        return true;
    // Ack first: a frame completing after the ring check below would otherwise lose its interrupt.
    mmio_write(fe_base + pdma_irq_status, pdma_rx_done_int0);
    if (_rx[(_rx_calc + 1) % rx_count * 4 + 1] & rxd2_ddone)
        return true;
    mmio_write(fe_base + pdma_irq_mask, pdma_rx_done_int0);
    return false;
}

uint eth_hw_take_rx_drops(uint mac, uint port)
{
    immutable slot = mac == 0 ? port : ge2_slot;
    immutable dropped = _ports[slot].drops;
    _ports[slot].drops = 0;
    return dropped;
}

bool switch_tx(const(ubyte)[] frame, uint port_mask)
{
    if (joined)
        return fe_tx(frame, txd4_fport_gdm1);
    ubyte* f = tx_slot(frame.length + 4);
    if (f is null)
        return false;
    f[0 .. 12] = frame[0 .. 12];
    uint len;
    immutable ethertype = (frame[12] << 8) | frame[13];
    if (ethertype == 0x8100 || ethertype == 0x88A8)
    {
        // The tag replaces the TPID of an 802.1Q or 802.1ad header, which keeps its TCI.
        f[12] = ethertype == 0x8100 ? tag_tpid_8100 : tag_tpid_88a8;
        f[13] = cast(ubyte)port_mask;
        f[14 .. frame.length] = frame[14 .. $];
        len = cast(uint)frame.length;
    }
    else
    {
        f[12] = tag_untagged;
        f[13] = cast(ubyte)port_mask;
        f[14] = 0;
        f[15] = 0;
        f[16 .. frame.length + 4] = frame[12 .. $];
        len = cast(uint)frame.length + 4;
    }
    for (; len < 64; ++len)
        f[len] = 0;
    return tx_submit(len, txd4_fport_gdm1);
}

bool fe_tx(const(ubyte)[] frame, uint fport)
{
    ubyte* f = tx_slot(frame.length);
    if (f is null)
        return false;
    f[0 .. frame.length] = frame[];
    uint len = cast(uint)frame.length;
    for (; len < 60; ++len)
        f[len] = 0;
    return tx_submit(len, fport);
}

bool mdio_read(uint phy, uint reg, out ushort value)
{
    uint v;
    if (!mdio(phy_iac_read, phy, reg, 0, v))
        return false;
    value = cast(ushort)v;
    return true;
}

bool mdio_write(uint phy, uint reg, ushort value)
{
    uint unused;
    return mdio(phy_iac_write, phy, reg, value, unused);
}


private:

enum uint fe_base = 0xBE10_0000;
enum uint fe_irq  = 3;
enum uint switch_irq = 23;

enum uint gdma1_fwd_cfg   = 0x500;
enum uint gdma2_fwd_cfg   = 0x1500;
enum uint cdmp_ig_ctrl    = 0x400;
enum uint cdmp_eg_ctrl    = 0x404;
enum uint cdmq_ig_ctrl    = 0x1400;
enum uint gmac0_mcr       = 0x1_0100;
enum uint gmac1_mcr       = 0x1_0200;
enum uint phy_iac         = 0x1_0004;

enum uint gdma_special_tag = 1 << 24;
enum uint gdma_strip_crc   = 1 << 16;
enum uint cdm_stag_en      = 1 << 0;
enum uint mcr_fixed_1g     = 0x0105_E33B;   // max RX 1536, forced 1G full duplex with pause, TX/RX on
enum uint mcr_force_dpx    = 1 << 1;
enum uint mcr_force_link   = 1 << 0;

enum uint sysc_syscfg1      = 0x14;
enum uint syscfg1_ge2_mode  = 3 << 14;      // 0 is RGMII
enum uint sysc_gpio_mode    = 0x60;
enum uint gpio_mode_rgmii2  = 1 << 15;

enum uint pdma_rx_ptr     = 0x900;
enum uint pdma_rx_cnt     = 0x904;
enum uint pdma_rx_crx     = 0x908;
enum uint pdma_glo_cfg    = 0xA04;
enum uint pdma_rst_idx    = 0xA08;
enum uint pdma_irq_status = 0xA20;
enum uint pdma_irq_mask   = 0xA28;
enum uint pdma_rst_drx_idx0 = 1 << 16;
enum uint pdma_rx_done_int0 = 1 << 16;

enum uint qdma_qtx_cfg     = 0x1800;
enum uint qdma_qtx_sch     = 0x1804;
enum uint qdma_glo_cfg     = 0x1A04;
enum uint qdma_fc_th       = 0x1A10;
enum uint qdma_tx_sch_rate = 0x1A14;
enum uint qdma_hred        = 0x1A44;
enum uint qdma_ctx_ptr     = 0x1B00;
enum uint qdma_dtx_ptr     = 0x1B04;
enum uint qdma_crx_ptr     = 0x1B10;
enum uint qdma_drx_ptr     = 0x1B14;
enum uint qdma_fq_head     = 0x1B20;
enum uint qdma_fq_tail     = 0x1B24;
enum uint qdma_fq_count    = 0x1B28;
enum uint qdma_fq_blen     = 0x1B2C;

enum uint dma_tx_en          = 1 << 0;
enum uint dma_rx_en          = 1 << 2;
enum uint dma_tx_bt_32dwords = 3 << 4;
enum uint dma_tx_wb_ddone    = 1 << 6;
enum uint dma_ndp_co_pro     = 1 << 10;
enum uint dma_multi_en       = 1 << 10;
enum uint dma_rx_bt_32dwords = 3 << 11;

enum uint qdma_res_thres            = 4;
enum uint qtx_sch_leaky_bucket_en   = 1 << 30;
enum uint qtx_sch_leaky_bucket_size = 3 << 28;
enum uint qtx_sch_min_rate_en       = 1 << 27;
enum uint qdma_tx_sch_max_wfq       = 1 << 15;
enum uint fc_thres_drop_mode        = 1 << 20;
enum uint fc_thres_drop_en          = 7 << 16;
enum uint fc_thres_min              = 0x4444;

enum uint txd3_owner_cpu  = 1u << 31;
enum uint txd3_ls0        = 1 << 30;
enum uint txd3_swc        = 1 << 14;
enum uint txd4_fport_gdm1 = 1 << 25;
enum uint txd4_fport_gdm2 = 2 << 25;
enum uint rxd2_ddone      = 1u << 31;

enum ubyte tag_untagged  = 0;
enum ubyte tag_tpid_8100 = 1;
enum ubyte tag_tpid_88a8 = 2;

enum uint fq_count    = 64;
enum uint fq_page     = 2048;
enum uint tx_count    = 16;
enum uint tx_buf_size = 1536;
enum uint rx_count    = 128;
enum uint rx_buf_size = 1536;

enum uint fq_ring_off = 0x0_0000;
enum uint tx_ring_off = 0x0_0400;
enum uint rx_ring_off = 0x0_0800;
enum uint fq_buf_off  = 0x0_1000;
static assert(tx_ring_off >= fq_count * 16 && rx_ring_off >= tx_ring_off + tx_count * 16);
static assert(fq_buf_off >= rx_ring_off + rx_count * 16);
static assert(tx_buf_size % dma_buffer_alignment == 0 && rx_buf_size % dma_buffer_alignment == 0);
enum uint dma_bytes = fq_buf_off + fq_count * fq_page;

enum uint cpu_port         = 6;
enum uint mt7530_mdio_addr = 0x1F;
enum uint mt7530_mfc       = 0x10;
enum uint mt7530_sys_int_en   = 0x7008;
enum uint mt7530_sys_int_sts  = 0x700C;
enum uint mt7530_top_sig_ctrl = 0x7808;
enum uint top_sig_ctrl_normal = (1 << 17) | (1 << 16);
enum uint switch_ports = (1 << num_front_ports) - 1;
enum uint mfc_flood_cpu    = (1 << cpu_port) << 24 | (1 << cpu_port) << 16 | (1 << cpu_port) << 8;
enum uint mfc_flood_front  = switch_ports << 24 | switch_ports << 16 | switch_ports << 8;
enum uint mfc_cpu_mask     = (1 << 7) | (7 << 4);
enum uint mfc_cpu_trap     = (1 << 7) | (cpu_port << 4);
// BPC: BPDU (:00) in the low half, PAE in the high. RGAC1: :01 low, :02 high. RGAC2: :03 low, :0E high.
enum uint mt7530_bpc       = 0x24;
enum uint mt7530_rgac1     = 0x28;
enum uint mt7530_rgac2     = 0x2C;
enum uint trap_cpu_only    = 6;
enum uint trap_bpdu_mask   = (7 << 6) | 7;
enum uint trap_low_mask    = (1 << 9) | trap_bpdu_mask;
enum uint trap_low         = (1 << 9) | trap_cpu_only;
enum uint trap_high_mask   = (1 << 25) | (7 << 22) | (7 << 16);
enum uint trap_high        = (1 << 25) | (trap_cpu_only << 16);
// The reserved addresses with no trap (:04 to :0D and :0F) are static entries for the CPU port alone.
enum uint reserved_untrapped = 0xBFF0;
enum uint mt7530_ata1      = 0x74;
enum uint mt7530_ata2      = 0x78;
enum uint mt7530_atwd      = 0x7C;
enum uint ata2_ivl         = 1 << 15;
enum uint atwd_static      = (0xFF << 24) | (3 << 2);
enum uint mt7530_atc       = 0x80;
enum uint atc_busy         = 1 << 15;
enum uint atc_write        = 1;
enum uint atc_flush        = 2;
enum uint atc_flush_learned = (4 << 8) | atc_flush;
enum uint mt7530_vtcr      = 0x90;
enum uint vtcr_busy        = 1u << 31;
enum uint vtcr_invalid     = 1 << 16;
enum uint vtcr_write_vid0  = 1 << 12;
enum uint mt7530_vawd1     = 0x94;
enum uint bridge_fid       = 1;
enum uint vawd1_ivl        = 1 << 30;
enum uint vawd1_eg_consistent = 1 << 29;
enum uint vawd1_all_ports  = 0xFF << 16;
enum uint vawd1_valid      = 1;
enum uint ssp_forwarding   = 3 << (bridge_fid * 2);
enum uint pcr_matrix_mask  = 0xFF << 16;
enum uint pcr_vlan_mask    = 3;
enum uint pcr_fallback     = 1;
enum uint psc_sa_dis       = 1 << 4;
// RouterBOOT enables the MAC of the port it boots through and leaves the others off.
enum uint pmcr_front       = (1 << 18) | (1 << 16) | (1 << 14) | (1 << 13) | (1 << 9) | (1 << 8) | (1 << 5) | (1 << 4);
enum uint pvc_tpid_8100    = 0x8100_0000;
enum uint pvc_spec_tag     = 1 << 5;
enum uint pvc_eg_tag_mask  = 7 << 8;
enum uint pvc_eg_consistent = 1 << 8;
enum uint pvc_attr_mask    = 3 << 6;
enum uint pvc_transparent  = 3 << 6;
enum uint pvc_accept_mask  = 3;
enum uint ppbv_vid_mask    = 0xFFF;
enum uint switch_polls     = 1000;
enum ubyte applied_unknown = 0xFF;
enum uint pmsr_link        = 1 << 0;
enum uint pmsr_duplex      = 1 << 1;
enum uint pmsr_speed_100   = 1 << 2;
enum uint pmsr_speed_1000  = 1 << 3;

enum uint tx_release_polls = 1_000_000;

enum uint phy_iac_access = 1u << 31;
enum uint phy_iac_start  = 1 << 16;
enum uint phy_iac_write  = 1 << 18;
enum uint phy_iac_read   = 2 << 18;

// The front ports of GE1 take slots 0..4, then the CPU's own port of the switch and GE2.
enum uint cpu_slot = num_front_ports;
enum uint ge2_slot = cpu_slot + 1;

struct Port
{
    EthRxCallback rx;
    EthLinkCallback link;
    void* context;
    uint drops;
}

// The AR8033's fibre side: 1000BASE-X to RGMII, its registers on the fibre page, RX clock delay in the PHY.
enum uint phy_bmcr       = 0;
enum uint phy_bmsr       = 1;
enum uint phy_anar       = 4;
enum uint phy_lpa        = 5;
enum uint phy_debug_addr = 0x1D;
enum uint phy_debug_data = 0x1E;
enum uint phy_chip_cfg   = 0x1F;

enum ushort bmcr_aneg         = 1 << 12;
enum ushort bmcr_power_down   = 1 << 11;
enum ushort bmcr_restart_aneg = 1 << 9;
enum ushort bmsr_aneg_done    = 1 << 5;
enum ushort bmsr_link         = 1 << 2;
enum ushort bx_full_duplex    = 1 << 5;
enum ushort bx_pause          = 1 << 7;
enum ushort ccr_copper_page   = 1 << 15;
enum ushort ccr_mode_mask     = 0xF;
enum ushort ccr_bx1000_rgmii_50 = 2;
enum ushort ccr_bx1000_rgmii_75 = 3;
enum ushort dbg0_rx_clk_delay = 1 << 15;
enum ushort dbg5_tx_clk_delay = 1 << 8;

__gshared bool _ready;
__gshared uint* _tx;
__gshared uint* _rx;
__gshared ubyte* _tx_buf;
__gshared ubyte* _rx_buf;
__gshared uint _tx_phys;
__gshared uint _tx_next;
__gshared uint _rx_calc;
__gshared uint _enabled;
__gshared uint _link_up;
__gshared uint _rx_drops;   // TODO: frames the tag attributes to no port land here and are reported nowhere.
__gshared ulong _ge2_polled;
__gshared uint _link_samples;
__gshared ubyte[num_front_ports] _groups;
__gshared ubyte[num_front_ports] _applied;
__gshared bool function() nothrow @nogc _regroup;
__gshared bool _switch_irq_pending;
__gshared Port[num_front_ports + 2] _ports;
__gshared ubyte _ge2_phy;
__gshared EthReadyCallback _ready_callback;

bool joined()
    => (_enabled & (1u << cpu_slot)) != 0;

uint phys(uint kseg0)
    => kseg0 & 0x1FFF_FFFF;

uint uncached(uint kseg0)
    => phys(kseg0) | 0xA000_0000;

uint tx_desc_phys(uint i)
    => _tx_phys + i * 16;

uint pcr_matrix(uint ports)
    => ports << 16;

uint mt7530_ssp(uint p)
    => 0x2000 + p * 0x100;

uint mt7530_pcr(uint p)
    => 0x2004 + p * 0x100;

uint mt7530_psc(uint p)
    => 0x200C + p * 0x100;

uint mt7530_pvc(uint p)
    => 0x2010 + p * 0x100;

uint mt7530_ppbv1(uint p)
    => 0x2014 + p * 0x100;

uint mt7530_pmcr(uint p)
    => 0x3000 + p * 0x100;

uint mt7530_pmsr(uint p)
    => 0x3008 + p * 0x100;

// rxd4 names the GDMA a frame came in through. A GE1 frame carries the switch's special tag where
// its TPID would be: an indicator byte, the source port, then the TCI when the frame was tagged.
ubyte[] rx_frame(ubyte* f, uint len, uint gdma, out uint slot)
{
    if (gdma == 2 || (gdma == 1 && joined))
    {
        slot = gdma == 2 ? ge2_slot : cpu_slot;
        return len < 14 ? null : f[0 .. len];
    }
    if (gdma != 1 || len < 18 || f[12] > tag_tpid_88a8 || (f[13] & 7) >= num_front_ports)
        return null;
    slot = f[13] & 7;
    if (f[12] == tag_untagged)
    {
        immutable ubyte[12] addresses = f[0 .. 12];
        f[4 .. 16] = addresses;
        return f[4 .. len];
    }
    f[12] = f[12] == tag_tpid_8100 ? 0x81 : 0x88;
    f[13] = f[12] == 0x81 ? 0x00 : 0xA8;
    return f[0 .. len];
}

// The frame engine owns the transmit ring; one frame is in flight at a time.
ubyte* tx_slot(size_t bytes)
{
    if (!_ready || bytes < 14 || bytes > tx_buf_size || !tx_released(tx_desc_phys((_tx_next + tx_count - 1) % tx_count)))
        return null;
    return _tx_buf + _tx_next * tx_buf_size;
}

bool tx_submit(uint len, uint fport)
{
    immutable i = _tx_next;
    uint* d = _tx + i * 4;
    auto buffer = _tx_buf + i * tx_buf_size;
    dma_prepare_tx(buffer, len);
    d[0] = phys(cast(uint)buffer);
    d[3] = fport;
    asm nothrow @nogc { "sync" ::: "memory"; }
    d[2] = txd3_swc | (len << 16) | txd3_ls0;
    asm nothrow @nogc { "sync" ::: "memory"; }
    _tx_next = (i + 1) % tx_count;
    mmio_write(fe_base + qdma_ctx_ptr, tx_desc_phys(_tx_next));
    return tx_released(tx_desc_phys(i));
}

pragma(inline, false)
bool port_enable(uint slot, bool enable)
{
    immutable bit = 1u << slot;
    immutable was = _enabled;
    _enabled = enable ? _enabled | bit : _enabled & ~bit;
    if (!(slot == ge2_slot ? (enable ? phy_open() : phy_close()) : slot == cpu_slot ? switch_join(enable) : _regroup()))
    {
        _enabled = was;
        if (slot < cpu_slot)
            _regroup();
        else if (slot == cpu_slot)
            switch_join(!enable);
        return false;
    }
    if (!enable && (_link_up & bit))
        set_link(slot, false, true);
    return true;
}

// Joined, the front ports reach each other and the CPU, which learns and looks up addresses like them. Apart, they
// neither forward nor learn.
@optStrategy("optsize")
bool switch_join(bool join)
{
    _applied[] = applied_unknown;
    foreach (p; 0 .. num_front_ports)
    {
        if (!sw_forward(p, join ? (switch_ports & ~(1u << p)) | (1 << cpu_port) : 0, join))
            return false;
    }
    if (!sw_modify(mt7530_psc(cpu_port), psc_sa_dis, join ? 0 : psc_sa_dis) ||
        !sw_write(mt7530_pvc(cpu_port), pvc_eg_consistent | (join ? pvc_tpid_8100 | pvc_transparent : pvc_spec_tag)))
        return false;
    mmio_write(fe_base + gdma1_fwd_cfg, (mmio_read(fe_base + gdma1_fwd_cfg) & ~gdma_special_tag) | (join ? 0 : gdma_special_tag));
    mmio_write(fe_base + cdmq_ig_ctrl, (mmio_read(fe_base + cdmq_ig_ctrl) & ~cdm_stag_en) | (join ? 0 : cdm_stag_en));
    return true;
}

@optStrategy("optsize")
bool switch_apply()
{
    ubyte[num_front_ports] next;
    foreach (p; 0 .. num_front_ports)
    {
        if (!(_enabled & (1u << p)))
            continue;
        next[p] = 1 << cpu_port;
        foreach (q; 0 .. num_front_ports)
        {
            if (_groups[p] && q != p && _groups[q] == _groups[p] && (_enabled & (1u << q)))
                next[p] |= 1u << q;
        }
    }
    // No port joins a new peer until every port has dropped the peers it is leaving.
    bool flush;
    foreach (p; 0 .. num_front_ports)
    {
        if (next[p] == _applied[p])
            continue;
        flush |= ((next[p] | _applied[p]) & switch_ports) != 0;
        immutable narrow = next[p] & (_applied[p] == applied_unknown ? 1 << cpu_port : _applied[p]);
        _applied[p] = applied_unknown;
        if (!sw_forward(p, narrow, false))
            return false;
    }
    if (flush && !sw_command(mt7530_atc, atc_busy | atc_flush_learned, atc_busy))
        return false;
    bool ok = true;
    foreach (p; 0 .. num_front_ports)
    {
        immutable state = next[p];
        if (state == _applied[p])
            continue;
        if (sw_forward(p, state, (state & switch_ports) != 0))
            _applied[p] = state;
        else
            ok = false;
    }
    return ok;
}

// GE2's MAC is forced to what its PHY negotiated; the switch ports' link lives in the MT7530.
pragma(inline, false)
void set_link(uint slot, bool up, bool full_duplex)
{
    immutable bit = 1u << slot;
    _link_up = up ? _link_up | bit : _link_up & ~bit;
    if (slot == ge2_slot)
        mmio_write(fe_base + gmac1_mcr, (mcr_fixed_1g & ~(mcr_force_link | mcr_force_dpx)) | (up ? mcr_force_link : 0) | (full_duplex ? mcr_force_dpx : 0));
    if (_ports[slot].link !is null)
        _ports[slot].link(_ports[slot].context, up ? EthLinkEvent.up : EthLinkEvent.down);
}

bool phy_open()
{
    ushort ccr;
    if (!mdio_read(_ge2_phy, phy_chip_cfg, ccr))
        return false;
    if ((ccr & ccr_mode_mask) != ccr_bx1000_rgmii_50 && (ccr & ccr_mode_mask) != ccr_bx1000_rgmii_75)
        ccr = (ccr & ~ccr_mode_mask) | ccr_bx1000_rgmii_50;
    return mdio_write(_ge2_phy, phy_chip_cfg, ccr & ~ccr_copper_page) &&
           phy_debug_modify(0, dbg0_rx_clk_delay, 0) && phy_debug_modify(5, 0, dbg5_tx_clk_delay) &&
           mdio_write(_ge2_phy, phy_anar, bx_full_duplex | bx_pause) &&
           mdio_write(_ge2_phy, phy_bmcr, bmcr_aneg | bmcr_restart_aneg);
}

bool phy_close()
    => mdio_write(_ge2_phy, phy_bmcr, bmcr_power_down);

bool phy_debug_modify(ushort reg, ushort set, ushort clear)
{
    ushort v;
    return mdio_write(_ge2_phy, phy_debug_addr, reg) && mdio_read(_ge2_phy, phy_debug_data, v) &&
           mdio_write(_ge2_phy, phy_debug_addr, reg) && mdio_write(_ge2_phy, phy_debug_data, (v & ~clear) | set);
}

// BMSR's link bit latches low, so the second read is the live state; a link is up once negotiation has resolved it.
bool phy_link(out bool full_duplex)
{
    ushort bmsr, lpa;
    if (!mdio_read(_ge2_phy, phy_bmsr, bmsr) || !mdio_read(_ge2_phy, phy_bmsr, bmsr))
        return false;
    if ((bmsr & (bmsr_link | bmsr_aneg_done)) != (bmsr_link | bmsr_aneg_done) || !mdio_read(_ge2_phy, phy_lpa, lpa))
        return false;
    full_duplex = (lpa & bx_full_duplex) != 0;
    return true;
}

@optStrategy("optsize")
bool switch_init()
{
    if (!switch_join(false) ||
        !sw_modify(mt7530_mfc, mfc_cpu_mask, mfc_flood_cpu | mfc_flood_front | mfc_cpu_trap) ||
        !sw_modify(mt7530_bpc, trap_high_mask | trap_bpdu_mask, trap_high | trap_cpu_only) ||
        !sw_modify(mt7530_rgac1, trap_high_mask | trap_low_mask, trap_high | trap_low) ||
        !sw_modify(mt7530_rgac2, trap_high_mask | trap_low_mask, trap_high | trap_low) ||
        !sw_write(mt7530_pcr(cpu_port), pcr_matrix(switch_ports) | pcr_fallback) ||
        !sw_modify(mt7530_ppbv1(cpu_port), ppbv_vid_mask, 0) ||
        !sw_modify(mt7530_ssp(cpu_port), 0, ssp_forwarding))
        return false;
    foreach (p; 0 .. num_front_ports)
    {
        if (!sw_modify(mt7530_ppbv1(p), ppbv_vid_mask, 0) || !sw_modify(mt7530_ssp(p), 0, ssp_forwarding) ||
            !sw_modify(mt7530_pvc(p), pvc_eg_tag_mask | pvc_attr_mask | pvc_accept_mask, pvc_eg_consistent | pvc_transparent) ||
            !sw_write(mt7530_pmcr(p), pmcr_front))
            return false;
    }
    if (!sw_write(mt7530_vawd1, vawd1_ivl | vawd1_eg_consistent | vawd1_all_ports | (bridge_fid << 1) | vawd1_valid) ||
        !sw_command(mt7530_vtcr, vtcr_busy | vtcr_write_vid0, vtcr_busy, vtcr_invalid) ||
        !sw_command(mt7530_atc, atc_busy | atc_flush, atc_busy))
        return false;
    foreach (last; 0 .. 16)
    {
        if (!(reserved_untrapped & (1u << last)))
            continue;
        if (!sw_write(mt7530_ata1, 0x0180_C200) || !sw_write(mt7530_ata2, (last << 16) | ata2_ivl | (bridge_fid << 12)) ||
            !sw_write(mt7530_atwd, atwd_static | (1 << (cpu_port + 4))) || !sw_command(mt7530_atc, atc_busy | atc_write, atc_busy))
            return false;
    }
    return sw_write(mt7530_sys_int_en, 0) &&
           sw_modify(mt7530_top_sig_ctrl, 0, top_sig_ctrl_normal) &&
           sw_write(mt7530_sys_int_sts, switch_ports) &&
           sw_write(mt7530_sys_int_en, switch_ports);
}

// The CPU's own link to the switch is fixed.
bool port_status(uint port, out uint pmsr)
{
    pmsr = pmsr_link | pmsr_duplex | pmsr_speed_1000;
    return port == cpu_slot || sw_read(mt7530_pmsr(port), pmsr);
}

void service_links()
{
    if (_switch_irq_pending)
    {
        uint pending;
        if (sw_read(mt7530_sys_int_sts, pending) && sw_write(mt7530_sys_int_sts, pending & switch_ports))
        {
            _link_samples |= pending & _enabled & switch_ports;
            _switch_irq_pending = false;
            irq_line_enable(switch_irq);
        }
    }
    foreach (p; 0 .. cpu_slot + 1)
    {
        immutable bit = 1u << p;
        if (!(_link_samples & bit))
            continue;
        uint pmsr;
        if (!port_status(p, pmsr))
            continue;
        _link_samples &= ~bit;
        immutable up = (pmsr & pmsr_link) != 0;
        if (up != ((_link_up & bit) != 0))
            set_link(p, up, true);
    }
    if (_enabled & (1u << ge2_slot))
    {
        import urt.driver.mt7621.timer : mtime_freq_hz, mtime_read;

        immutable now = mtime_read();
        if (now - _ge2_polled >= mtime_freq_hz)
        {
            _ge2_polled = now;
            bool full_duplex;
            immutable up = phy_link(full_duplex);
            if (up != ((_link_up & (1u << ge2_slot)) != 0))
                set_link(ge2_slot, up, full_duplex);
        }
    }
}

void switch_irq_handler(uint)
{
    // Mask the level IRQ while the service callback acknowledges the switch over MDIO.
    irq_line_disable(switch_irq);
    _switch_irq_pending = true;
    if (_ready_callback !is null)
        _ready_callback();
}

void fe_irq_handler(uint)
{
    mmio_write(fe_base + pdma_irq_mask, 0);
    mmio_write(fe_base + pdma_irq_status, pdma_rx_done_int0);
    if (_ready_callback !is null)
        _ready_callback();
}

bool mdio(uint cmd, uint phy, uint reg, uint data, out uint value)
{
    mmio_write(fe_base + phy_iac, phy_iac_access | phy_iac_start | cmd | (reg << 25) | (phy << 20) | data);
    foreach (k; 0 .. 100_000)
    {
        immutable v = mmio_read(fe_base + phy_iac);
        if (!(v & phy_iac_access))
        {
            value = v & 0xFFFF;
            return true;
        }
    }
    return false;
}

// Each register access is several polled MDIO transfers, so the calls stay out of line for size.
pragma(inline, false)
bool sw_read(uint reg, out uint value)
{
    uint lo, hi, unused;
    if (!mdio(phy_iac_write, mt7530_mdio_addr, 0x1F, (reg >> 6) & 0x3FF, unused) ||
        !mdio(phy_iac_read, mt7530_mdio_addr, (reg >> 2) & 0xF, 0, lo) ||
        !mdio(phy_iac_read, mt7530_mdio_addr, 0x10, 0, hi))
        return false;
    value = (hi << 16) | lo;
    return true;
}

pragma(inline, false)
bool sw_write(uint reg, uint value)
{
    uint unused;
    return mdio(phy_iac_write, mt7530_mdio_addr, 0x1F, (reg >> 6) & 0x3FF, unused) &&
           mdio(phy_iac_write, mt7530_mdio_addr, (reg >> 2) & 0xF, value & 0xFFFF, unused) &&
           mdio(phy_iac_write, mt7530_mdio_addr, 0x10, value >> 16, unused);
}

pragma(inline, false)
bool sw_modify(uint reg, uint clear, uint set)
{
    uint value;
    return sw_read(reg, value) && sw_write(reg, (value & ~clear) | set);
}

pragma(inline, false)
bool sw_forward(uint port, uint matrix, bool learn)
    => sw_modify(mt7530_psc(port), psc_sa_dis, learn ? 0 : psc_sa_dis) &&
       sw_modify(mt7530_pcr(port), pcr_matrix_mask | pcr_vlan_mask, pcr_matrix(matrix) | (matrix & switch_ports ? pcr_fallback : 0));

bool sw_command(uint reg, uint command, uint busy, uint refused = 0)
{
    if (!sw_write(reg, command))
        return false;
    foreach (k; 0 .. switch_polls)
    {
        uint value;
        if (!sw_read(reg, value))
            return false;
        if (!(value & busy))
            return !(value & refused);
    }
    return false;
}

// Waits for the frame engine to release up to `desc` and hands it back; one frame is in flight at a time.
// TODO: reclaim asynchronously from the release ring instead of waiting per frame.
bool tx_released(uint desc)
{
    foreach (k; 0 .. tx_release_polls)
    {
        if (mmio_read(fe_base + qdma_drx_ptr) == desc)
        {
            mmio_write(fe_base + qdma_crx_ptr, desc);
            return true;
        }
    }
    return false;
}
