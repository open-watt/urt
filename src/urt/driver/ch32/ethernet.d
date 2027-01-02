// CH32V307 Ethernet: the Synopsys 10/100 MAC on its internal 10BASE-T PHY. The PHY resolves neither
// MDI/MDI-X nor pair polarity, so the link state machine mirrors WCH's eth_driver_10M.c step for step.
module urt.driver.ch32.ethernet;

import urt.driver.ch32 : clock_enable, rcc_ahbpcenr, rcc_apb1pcenr, rcc_base, uid_base;
import urt.driver.ethernet : EthernetConfig, EthLinkCallback, EthLinkEvent, EthLinkInfo, EthPhyInterface, EthReadyCallback, EthRxCallback, EthRxInfo, EthSpeed;
import urt.driver.irq : irq_critical, irq_handler_set, irq_line_disable, irq_line_enable;
import urt.driver.timer : mtime_freq_hz, mtime_read;
import urt.mem.pagepool : Page, page_alloc, page_free;

import core.volatile;

nothrow @nogc:

version (UseEthernet)
    enum uint num_ethernet = 1;
else
    enum uint num_ethernet = 0;
enum bool has_eth_timestamp = false;
enum bool has_eth_gigabit = false;
enum bool has_eth_pin_select = false;
enum bool has_eth_tx_checksum = false;
enum bool has_eth_trunk = false;

uint eth_hw_ports(uint mac)
    => 1;

bool eth_hw_open(uint mac, uint port, ref const EthernetConfig cfg, EthRxCallback rx, EthLinkCallback link, void* context)
{
    if (cfg.phy_interface != EthPhyInterface.platform_default || !pll3_start())
        return false;

    _rx = rx;
    _link = link;
    _context = context;
    _promiscuous = cfg.promiscuous;
    _rx_headroom = cfg.rx_headroom;
    foreach (ref page; _rx_page)
    {
        if (!page)
            page = rx_page();
        if (!page)
        {
            free_pages(_rx_page);
            return false;
        }
    }
    _drops = 0;
    _reset_failed = false;
    _chip_rev = volatileLoad(cast(uint*)chip_id) & 0xF0;

    rcc_set(rcc_ahbpcenr, ahb_eth_mac | ahb_eth_mac_tx | ahb_eth_mac_rx, true);
    exten_set(exten_eth_10m_en, true);
    rcc_set(rcc_ahbrstr, ahb_eth_mac, true);
    rcc_set(rcc_ahbrstr, ahb_eth_mac, false);

    ubyte[6] addr = void;
    eth_hw_get_hardware_address(mac, port, addr);
    _rand = (addr[3] ^ addr[4] ^ addr[5]) * 214_017 + 2_531_017;
    if (!mac_init())
    {
        free_pages(_rx_page);
        return false;
    }
    eth_hw_set_address(mac, port, addr);

    write(mac_miiar, miiar_cr_div42);
    phy_write(phy_bcr, bcr_reset);
    phy_write(phy_mdix, pn_auto);

    negotiation_reset();
    _link_time = mtime_read();

    irq_handler_set(eth_irq, &eth_isr);
    irq_line_enable(eth_irq);
    irq_handler_set(tim6_irq, &tick_isr);
    tick(true);
    return true;
}

bool eth_hw_close(uint mac, uint port)
{
    tick(false);
    irq_line_disable(eth_irq);
    write(dma_omr, read(dma_omr) & ~(omr_st | omr_sr));
    write(mac_cr, read(mac_cr) & ~(maccr_te | maccr_re));
    write(dma_ier, 0);
    exten_set(exten_eth_10m_en, false);
    rcc_set(rcc_ahbpcenr, ahb_eth_mac | ahb_eth_mac_tx | ahb_eth_mac_rx, false);
    free_pages(_tx_page);
    free_pages(_rx_page);
    _up = false;
    _rx = null;
    _link = null;
    return true;
}

bool eth_hw_tx(uint mac, uint port, Page* frame, bool insert_checksum)
{
    if (!_up)
        return false;
    tx_reclaim();
    if (_tx_page[_tx_next])
        return false;
    _tx_page[_tx_next] = frame;
    Desc* d = &_tx_desc[_tx_next];
    d.buffer1 = cast(uint)frame.data.ptr;
    d.control = cast(uint)frame.data.length;
    fence();
    volatileStore(&d.status, txd_tch | txd_ic | txd_fs | txd_ls | desc_own);
    fence();
    write(dma_sr, dmasr_tbus);
    write(dma_tpdr, 0);
    _tx_next = (_tx_next + 1) % tx_count;
    return true;
}

bool eth_hw_checksum_insertable(uint mac, uint port, const(ubyte)[] frame)
    => false;

// WCH programs the address into the signature block, last byte first.
bool eth_hw_get_hardware_address(uint mac, uint port, ref ubyte[6] address)
{
    foreach (i; 0 .. 6)
        address[i] = volatileLoad(cast(ubyte*)(uid_base + 5 - i));
    return true;
}

bool eth_hw_set_address(uint mac, uint port, ref const ubyte[6] address)
{
    _address = address;
    if (_reset_failed)
        return true;
    write(mac_a0hr, address[5] << 8 | address[4]);
    write(mac_a0lr, address[0] | address[1] << 8 | address[2] << 16 | address[3] << 24);
    return true;
}

bool eth_hw_set_promiscuous(uint mac, uint port, bool enable)
{
    _promiscuous = enable;
    if (!_reset_failed && !_polarity_detect)
        apply_filter(false);
    return true;
}

bool eth_hw_get_link(uint mac, uint port, ref EthLinkInfo info)
{
    if (!_up)
        return false;
    info.speed = EthSpeed.s10m;
    info.full_duplex = (read(mac_cr) & maccr_dm) != 0;
    return true;
}

bool eth_hw_set_link_mode(uint mac, uint port, bool autonegotiate, EthSpeed speed, bool full_duplex)
    => false;

void eth_hw_set_ready_callback(EthReadyCallback cb)
{
    _ready = cb;
}

bool eth_hw_service(uint mac, size_t budget)
{
    immutable now = mtime_read();
    bool phylink;
    {
        auto guard = irq_critical();
        phylink = _phylink_pending;
        _phylink_pending = false;
    }
    // A timed-out reset still owns both rings. Only a completed reset may rebuild them.
    if (_reset_failed)
    {
        if (now - _link_time < link_task_period)
            return false;
        _link_time = now;
        if (!mac_init())
            return false;
        _reset_failed = false;
        eth_hw_set_address(mac, 0, _address);
        write(mac_miiar, miiar_cr_div42);
        link_reset();
        return false;
    }
    if (phylink)
        phy_link(now);
    negotiate(now);
    immutable missed = read(dma_mfbocr);
    _drops += (missed & mfbocr_mfc) + ((missed & mfbocr_mfa) >> 17);
    if (_chip_rev == 0x20 && (missed & mfbocr_overflow_mfa) != 0)
    {
        mac_reinit(now);
        return false;
    }
    tx_reclaim();

    size_t n;
    while (n < budget)
    {
        Desc* d = &_rx_desc[_rx_next];
        immutable status = volatileLoad(&d.status);
        if (status & desc_own)
            break;
        fence();
        if (!(status & rxd_es) && (status & (rxd_fs | rxd_ls)) == (rxd_fs | rxd_ls) && _rx !is null)
        {
            immutable len = (status & rxd_fl) >> 16;
            if (len > 4)
            {
                if (Page* fresh = rx_page())
                {
                    Page* page = _rx_page[_rx_next];
                    _rx_page[_rx_next] = fresh;
                    d.buffer1 = cast(uint)fresh.data.ptr;
                    page.length = cast(ushort)(len - 4);
                    EthRxInfo info;
                    _rx(_context, page, info);
                }
                else
                    ++_drops;
            }
        }
        else
            ++_drops;
        fence();
        volatileStore(&d.status, desc_own);
        _rx_next = (_rx_next + 1) % rx_count;
        ++n;
    }
    fence();
    write(dma_rpdr, 0);

    tick(needs_tick());
    return n == budget;
}

uint eth_hw_take_rx_drops(uint mac, uint port)
{
    immutable dropped = _drops;
    _drops = 0;
    return dropped;
}


private:

enum size_t eth_base = 0x4002_8000;
enum uint eth_irq    = 77;

enum uint mac_cr     = 0x0000;
enum uint mac_ffr    = 0x0004;
enum uint mac_miiar  = 0x0010;
enum uint mac_miidr  = 0x0014;
enum uint mac_a0hr   = 0x0040;
enum uint mac_a0lr   = 0x0044;
enum uint mmc_cr     = 0x0100;
enum uint mmc_rimr   = 0x010C;
enum uint mmc_timr   = 0x0110;
enum uint mmc_rfcecr = 0x0194;
enum uint mmc_rgufcr = 0x01C4;
enum uint dma_bmr    = 0x1000;
enum uint dma_tpdr   = 0x1004;
enum uint dma_rpdr   = 0x1008;
enum uint dma_rdlar  = 0x100C;
enum uint dma_tdlar  = 0x1010;
enum uint dma_sr     = 0x1014;
enum uint dma_omr    = 0x1018;
enum uint dma_ier    = 0x101C;
enum uint dma_mfbocr = 0x1020;
enum uint dma_chrdr  = 0x104C;

enum uint maccr_re      = 1 << 2;
enum uint maccr_te      = 1 << 3;
enum uint maccr_rd      = 1 << 9;
enum uint maccr_dm      = 1 << 11;
enum uint maccr_fes     = 1 << 14;
enum uint maccr_ps      = 1 << 15;
enum uint maccr_pull_up = 1 << 20;     // WCH: the internal PHY's pull-up resistors

enum uint ffr_pm = 1 << 0;
enum uint ffr_ra = 1u << 31;

enum uint miiar_mb       = 1 << 0;
enum uint miiar_mw       = 1 << 1;
enum uint miiar_cr_div42 = 0;
enum uint miiar_cr_mask  = 0x1C;

enum uint mmccr_cr     = 1 << 0;
enum uint mmcrimr_rfcem = 1 << 5;
enum uint mmcrimr_rgufm = 1 << 17;
enum uint mmctimr_tgfm  = 1 << 21;

enum uint bmr_sr = 1 << 0;

enum uint dmasr_t       = 1 << 0;
enum uint dmasr_tbus    = 1 << 2;
enum uint dmasr_r       = 1 << 6;
enum uint dmasr_rbu     = 1 << 7;
enum uint dmasr_ais     = 1 << 15;
enum uint dmasr_nis     = 1 << 16;
enum uint dmasr_ts_mask = 7 << 20;
enum uint dmasr_ts_susp = 6 << 20;
enum uint dmasr_phylink = 1u << 31;    // WCH: the internal PHY's link changed

enum uint omr_sr  = 1 << 1;
enum uint omr_st  = 1 << 13;
enum uint omr_fugf = 1 << 6;
enum uint omr_fef = 1 << 7;
enum uint omr_ftf = 1 << 20;
enum uint omr_tsf = 1 << 21;

enum uint mfbocr_mfc          = 0x0000_FFFF;
enum uint mfbocr_mfa          = 0x0FFE_0000;
enum uint mfbocr_overflow_mfa = 0x1FFE_0000;

enum uint desc_own = 1u << 31;
enum uint txd_ic   = 1 << 30;
enum uint txd_ls   = 1 << 29;
enum uint txd_fs   = 1 << 28;
enum uint txd_tch  = 1 << 20;
enum uint rxd_fl   = 0x3FFF_0000;
enum uint rxd_es   = 1 << 15;
enum uint rxd_fs   = 1 << 9;
enum uint rxd_ls   = 1 << 8;
enum uint rxd_rch  = 1 << 14;

enum uint phy_address = 1;
enum uint phy_bcr    = 0x00;
enum uint phy_bsr    = 0x01;
enum uint phy_anlpar = 0x05;
enum uint phy_status = 0x10;
enum uint phy_mdix   = 0x1E;

enum ushort bcr_reset        = 0x8000;
enum ushort bcr_autoneg      = 0x1000;
enum ushort bcr_restart_aneg = 0x0200;
enum ushort bsr_aneg_done    = 0x0020;
enum ushort bsr_linked       = 0x0004;
enum ushort anlpar_selector  = 0x1F;

enum ubyte pn_p    = 0 << 2;
enum ubyte pn_n    = 1 << 2;
enum ubyte pn_auto = 2 << 2;

enum ubyte link_init     = 0x00;
enum ubyte link_wait_suc = 1 << 7;

enum ubyte nego_parallel = 1 << 0;
enum ubyte nego_turn_pn  = 1 << 1;

enum uint phy_read_spins  = 0x4F_FFFF;
enum uint phy_write_spins = 0x4_FFFF;

enum size_t exten_ctr        = 0x4002_3800;
enum uint   exten_eth_10m_en = 1 << 2;

enum uint rcc_ctlr     = 0x00;
enum uint rcc_ahbrstr  = 0x28;
enum uint rcc_cfgr2    = 0x2C;
enum uint ctlr_hseon   = 1 << 16;
enum uint ctlr_hserdy  = 1 << 17;
enum uint ctlr_pll3on  = 1 << 28;
enum uint ctlr_pll3rdy = 1 << 29;
enum uint cfgr2_prediv2_mask = 0xF << 4;
enum uint cfgr2_prediv2_div2 = 1 << 4;
enum uint cfgr2_pll3mul_mask = 0xF << 12;
enum uint cfgr2_pll3mul_x15  = 0xD << 12;
enum uint hse_spins          = 0x10_0000;

enum uint ahb_eth_mac    = 1 << 14;
enum uint ahb_eth_mac_tx = 1 << 15;
enum uint ahb_eth_mac_rx = 1 << 16;

enum size_t chip_id = 0x1FFF_F704;

// TIM6 runs at twice PCLK1; 9600 x 100 counts is 10 ms at 96 MHz.
enum size_t tim6_base     = 0x4000_1000;
enum uint   tim6_irq      = 70;
enum uint   apb1_tim6     = 4;
enum uint   tim_ctlr1     = 0x00;
enum uint   tim_dmaintenr = 0x0C;
enum uint   tim_intfr     = 0x10;
enum uint   tim_psc       = 0x28;
enum uint   tim_atrlr     = 0x2C;

enum size_t rx_count = 4;
enum size_t tx_count = 8;
enum size_t buf_size = 1524;

enum ulong ms = mtime_freq_hz / 1000;
enum ulong link_task_period = 50 * ms;

struct Desc
{
    uint status;
    uint control;
    uint buffer1;
    uint next;
}

align(16) __gshared Desc[rx_count] _rx_desc;
align(16) __gshared Desc[tx_count] _tx_desc;
__gshared Page*[rx_count] _rx_page;
__gshared Page*[tx_count] _tx_page;
__gshared ushort _rx_headroom;

__gshared EthRxCallback _rx;
__gshared EthLinkCallback _link;
__gshared EthReadyCallback _ready;
__gshared void* _context;

__gshared ulong _link_time;
__gshared ulong _link_succ_time;
__gshared ulong _nego_link_time;
__gshared ulong _task_period = link_task_period;
__gshared uint _rand;
__gshared uint _drops;
__gshared uint _chip_rev;
__gshared ubyte _rx_next;
__gshared ubyte _tx_next;
__gshared ubyte _tx_done;
__gshared ubyte _link_status;
__gshared ubyte _link_cnt;
__gshared ubyte _suc_cnt;
__gshared ubyte _pn = pn_auto;
__gshared ubyte _tr_step;
__gshared ubyte _tr_cnt;
__gshared ubyte _nego_stat;
__gshared bool _up;
__gshared bool _reset_failed;
__gshared ubyte[6] _address;
__gshared bool _link_reset;
__gshared bool _reinit_pending;
__gshared bool _polarity_detect;
__gshared bool _promiscuous;
__gshared bool _phylink_pending;
__gshared bool _ticking;

// The DMA engine is another bus master: descriptor ownership hands over across a fence.
void fence()
{
    asm @nogc nothrow { "fence iorw, iorw" ::: "memory"; }
}

uint read(uint offset)
    => volatileLoad(cast(uint*)(eth_base + offset));

void write(uint offset, uint value)
{
    volatileStore(cast(uint*)(eth_base + offset), value);
}

void rcc_set(uint reg, uint bits, bool on)
{
    uint* r = cast(uint*)(rcc_base + reg);
    volatileStore(r, on ? volatileLoad(r) | bits : volatileLoad(r) & ~bits);
}

void exten_set(uint bits, bool on)
{
    uint* r = cast(uint*)exten_ctr;
    volatileStore(r, on ? volatileLoad(r) | bits : volatileLoad(r) & ~bits);
}

// The internal PHY's 60 MHz comes from PLL3: an 8 MHz HSE, halved, times 15.
bool pll3_start()
{
    uint* ctlr = cast(uint*)(rcc_base + rcc_ctlr);
    if (volatileLoad(ctlr) & ctlr_pll3rdy)
        return true;
    volatileStore(ctlr, volatileLoad(ctlr) | ctlr_hseon);
    uint spins = hse_spins;
    while (!(volatileLoad(ctlr) & ctlr_hserdy))
    {
        if (--spins == 0)
            return false;
    }
    uint* cfgr2 = cast(uint*)(rcc_base + rcc_cfgr2);
    volatileStore(cfgr2, (volatileLoad(cfgr2) & ~(cfgr2_prediv2_mask | cfgr2_pll3mul_mask)) | cfgr2_prediv2_div2 | cfgr2_pll3mul_x15);
    volatileStore(ctlr, volatileLoad(ctlr) | ctlr_pll3on);
    while (!(volatileLoad(ctlr) & ctlr_pll3rdy))
    {}
    return true;
}

bool software_reset()
{
    write(dma_bmr, read(dma_bmr) | bmr_sr);
    foreach (_; 0 .. 1_000_000)
    {
        if (!(read(dma_bmr) & bmr_sr))
            return true;
    }
    return false;
}

// Frames start 2 bytes past a word, which puts the IP header on one.
Page* rx_page()
{
    Page* page = page_alloc(buf_size, 4, _rx_headroom, 2);
    if (page)
        page.offset += 2;
    return page;
}

void tx_reclaim()
{
    while (Page* page = _tx_page[_tx_done])
    {
        if (volatileLoad(&_tx_desc[_tx_done].status) & desc_own)
            break;
        _tx_page[_tx_done] = null;
        _tx_done = (_tx_done + 1) % tx_count;
        page_free(page);
    }
}

void free_pages(Page*[] pages)
{
    foreach (ref page; pages)
    {
        if (page)
            page_free(page);
        page = null;
    }
}

void desc_init()
{
    free_pages(_tx_page);
    foreach (i, ref d; _tx_desc)
    {
        volatileStore(&d.status, txd_tch);
        d.next = cast(uint)&_tx_desc[(i + 1) % tx_count];
    }
    foreach (i, ref d; _rx_desc)
    {
        d.control = rxd_rch | buf_size;
        d.buffer1 = cast(uint)_rx_page[i].data.ptr;
        d.next = cast(uint)&_rx_desc[(i + 1) % rx_count];
        volatileStore(&d.status, desc_own);
    }
    _rx_next = _tx_next = _tx_done = 0;
    write(dma_tdlar, cast(uint)_tx_desc.ptr);
    write(dma_rdlar, cast(uint)_rx_desc.ptr);
}

// Leaves the MAC stopped and its address unset; it starts once the PHY reports a link.
bool mac_init()
{
    if (!software_reset())
        return false;
    write(mac_cr, maccr_pull_up | maccr_rd);
    apply_filter(false);
    write(dma_omr, omr_tsf | omr_fef | omr_fugf);
    write(mmc_timr, mmctimr_tgfm);
    write(mmc_rimr, mmcrimr_rgufm | mmcrimr_rfcem);
    write(dma_ier, dmasr_nis | dmasr_t | dmasr_r | dmasr_ais | dmasr_rbu | dmasr_phylink);
    desc_init();
    return true;
}

void mac_start()
{
    write(mac_cr, read(mac_cr) | maccr_te);
    write(dma_omr, read(dma_omr) | omr_ftf);
    write(mac_cr, read(mac_cr) | maccr_re);
    write(dma_omr, read(dma_omr) | omr_st | omr_sr);
}

// While the polarity is being detected every frame is let through, so the counters see the line.
void apply_filter(bool open)
{
    write(mac_ffr, open ? ffr_ra | ffr_pm : _promiscuous ? ffr_pm : 0);
}

void mmc_reset()
{
    write(mmc_cr, read(mmc_cr) | mmccr_cr);
    foreach (_; 0 .. 1_000_000)
    {
        if (!(read(mmc_cr) & mmccr_cr))
            break;
    }
}

ushort phy_read(uint reg)
{
    write(mac_miiar, (read(mac_miiar) & miiar_cr_mask) | phy_address << 11 | reg << 6 | miiar_mb);
    foreach (_; 0 .. phy_read_spins)
    {
        if (!(read(mac_miiar) & miiar_mb))
            return cast(ushort)read(mac_miidr);
    }
    return 0;
}

void phy_write(uint reg, ushort value)
{
    write(mac_miidr, value);
    write(mac_miiar, (read(mac_miiar) & miiar_cr_mask) | phy_address << 11 | reg << 6 | miiar_mw | miiar_mb);
    foreach (_; 0 .. phy_write_spins)
    {
        if (!(read(mac_miiar) & miiar_mb))
            return;
    }
}

void restart_autoneg()
{
    ushort bcr = phy_read(phy_bcr);
    phy_write(phy_bcr, (bcr & ~1) | bcr_restart_aneg);
    bcr = phy_read(phy_bcr);
    phy_write(phy_bcr, bcr | 0x03 | bcr_restart_aneg);
}

void tr_switch()
{
    ushort mdix = phy_read(phy_mdix);
    mdix = (mdix & ~0x03) | (mdix & 0x01 ? 1 << 1 : 1 << 0);
    phy_write(phy_mdix, mdix);
    restart_autoneg();
}

void tr_reverse()
{
    if (!_up)
        return;
    ushort mdix = phy_read(phy_mdix);
    phy_write(phy_mdix, (mdix & ~0x03) | (mdix & 0x01 ? 1 << 1 : 1 << 0));
}

void pn_switch(ubyte mode)
{
    ushort value = mode == pn_auto ? mode : (phy_read(phy_mdix) & ~(0x03 << 2)) | mode;
    phy_write(phy_mdix, value);
    _pn = mode;
    restart_autoneg();
}

void negotiation_reset()
{
    set_up(false);
    _suc_cnt = 0;
    _link_cnt = 0;
    _tr_step = 0;
    _polarity_detect = false;
    _link_status = link_init;
    _pn = pn_auto;
    phy_write(phy_mdix, _pn);
}

void link_reset()
{
    phy_write(phy_bcr, bcr_reset);
    negotiation_reset();
}

void set_up(bool up)
{
    if (up == _up)
        return;
    _up = up;
    if (_link !is null)
        _link(_context, up ? EthLinkEvent.up : EthLinkEvent.down);
}

void link_up(ulong now)
{
    write(mac_cr, read(mac_cr) & ~(maccr_fes | maccr_ps));
    apply_filter(true);
    mmc_reset();
    _polarity_detect = true;
    _link_succ_time = now;
    mac_start();
    set_up(true);
}

void link_down(ulong now)
{
    exten_set(exten_eth_10m_en, false);
    _link_reset = true;
    _link_time = now;
    set_up(false);
}

void phy_link(ulong now)
{
    immutable bsr = phy_read(phy_bsr);
    immutable bcr = phy_read(phy_bcr);
    immutable anlpar = phy_read(phy_anlpar);

    if (!(bsr & bsr_linked))
    {
        link_down(now);
        if (_chip_rev == 0x20 && (_nego_stat & nego_parallel) && now - _nego_link_time < 100 * ms)
        {
            _nego_link_time = 0;
            read(dma_mfbocr);
            _nego_stat ^= nego_turn_pn;
        }
        return;
    }
    if (!(bcr & bcr_autoneg))
    {
        write(mac_cr, read(mac_cr) & ~maccr_dm);
        link_up(now);
        return;
    }
    if (anlpar == 0)
    {
        if (!(bsr & bsr_aneg_done))
        {
            link_reset();
            return;
        }
        write(mac_cr, read(mac_cr) & ~maccr_dm);
        link_up(now);
        if (_chip_rev == 0x20)
        {
            if (_nego_stat & nego_turn_pn)
                phy_write(phy_mdix, pn_n);
            else
            {
                phy_write(phy_mdix, pn_p);
                _nego_stat |= nego_parallel;
            }
            _nego_link_time = now;
        }
        return;
    }
    _nego_stat = 0;
    if (!(bsr & bsr_aneg_done))
    {
        link_down(now);
        return;
    }
    immutable full = (phy_read(phy_status) & (1 << 2)) != 0 || (anlpar & anlpar_selector) != 1;
    write(mac_cr, full ? read(mac_cr) | maccr_dm : read(mac_cr) & ~maccr_dm);
    link_up(now);
}

void link_process()
{
    immutable anlpar = phy_read(phy_anlpar);
    immutable bsr = phy_read(phy_bsr);

    if (anlpar & anlpar_selector)
    {
        if (_tr_step == 0)
        {
            _tr_step = 1;
            _tr_cnt = 1;
            tr_switch();
            _task_period = (_rand % 100 + 50) * ms;
            return;
        }
        if (_tr_step == 1)
        {
            _tr_step = 2;
            _tr_cnt = 0;
        }
        if (!(_link_status & link_wait_suc))
        {
            if (_pn == pn_auto)
                pn_switch(pn_p);
            else
                _link_status = link_wait_suc;
        }
        else if (_suc_cnt++ == 5 && !(bsr & bsr_aneg_done))
        {
            _suc_cnt = 0;
            pn_switch(_pn == pn_n ? pn_p : pn_n);
        }
        _link_cnt = 0;
        return;
    }

    if (_tr_step == 1)
    {
        if (++_tr_cnt == 8)
        {
            _tr_cnt = 0;
            _tr_step = 0;
            phy_write(phy_mdix, pn_auto);
            return;
        }
        tr_switch();
        return;
    }
    if (_link_status == link_wait_suc || _pn == pn_n)
    {
        if (_link_cnt++ == 15)
        {
            _link_cnt = 0;
            _suc_cnt = 0;
            _tr_step = 0;
            _link_status = link_init;
            pn_switch(pn_auto);
        }
    }
    else if (_pn == pn_p)
    {
        if (_link_cnt++ == 4)
        {
            _link_cnt = 0;
            pn_switch(pn_n);
        }
    }
    else if (_link_cnt++ == 5000 / 50)
        link_reset();
}

void negotiate(ulong now)
{
    if (_link_reset)
    {
        if (now - _link_time >= 500 * ms)
        {
            _link_reset = false;
            exten_set(exten_eth_10m_en, true);
            link_reset();
        }
        return;
    }
    if (!_up)
    {
        if (_tr_step < 2 && (phy_read(phy_anlpar) & anlpar_selector))
            _task_period = 0;
        if (now - _link_time >= _task_period)
        {
            if (_tr_step == 1)
            {
                _rand = _rand * 214_017 + 2_531_017;
                _task_period = (_rand % 100 + 50) * ms;
            }
            else
                _task_period = link_task_period;
            _link_time = now;
            link_process();
        }
        _reinit_pending = false;
        return;
    }
    if (_reinit_pending && now - _link_time >= 5 * link_task_period)
    {
        _reinit_pending = false;
        if (!(phy_read(phy_bsr) & bsr_linked))
            link_reset();
    }
    if (_polarity_detect && now - _link_succ_time >= 2 * link_task_period)
        polarity_check(now);
}

// No good unicast frame but CRC errors means the pair polarity is reversed.
void polarity_check(ulong now)
{
    _link_succ_time = now;
    if (read(mmc_rgufcr) == 0 && read(mmc_rfcecr) >= 3)
    {
        ushort mdix = phy_read(phy_mdix);
        phy_write(phy_mdix, mdix & (1 << 2) ? mdix & ~(3 << 2) : mdix | 1 << 2);
        mmc_reset();
    }
    if (read(mmc_rgufcr) != 0)
    {
        _polarity_detect = false;
        apply_filter(false);
    }
}

// Silicon revision 0x20 can wedge its receive path; WCH rebuilds the MAC around the live settings.
void mac_reinit(ulong now)
{
    foreach (_; 0 .. 1_000_000)
    {
        if ((read(dma_sr) & dmasr_ts_mask) == dmasr_ts_susp)
            break;
    }
    tr_reverse();

    immutable miiar = read(mac_miiar), cr = read(mac_cr), ffr = read(mac_ffr), omr = read(dma_omr);
    write(dma_omr, omr & ~(omr_st | omr_sr));
    write(mac_cr, cr & ~(maccr_te | maccr_re));
    if (!mac_init())
    {
        _reset_failed = true;
        _link_time = now;
        tick(true);
        set_up(false);
        return;
    }
    eth_hw_set_address(0, 0, _address);
    write(mac_miiar, miiar);
    write(mac_cr, cr);
    write(mac_ffr, ffr);
    write(dma_omr, omr);
    mac_start();

    tr_reverse();
    if (!_up)
        link_reset();
    _reinit_pending = true;
    _link_time = now;
    tick(true);
}

bool needs_tick()
    => !_up || _link_reset || _reinit_pending || _polarity_detect;

void tick(bool on)
{
    if (on == _ticking)
        return;
    _ticking = on;
    if (on)
    {
        clock_enable(rcc_apb1pcenr, apb1_tim6);
        volatileStore(t(tim_psc), cast(ushort)9599);
        volatileStore(t(tim_atrlr), cast(ushort)99);
        volatileStore(t(tim_intfr), cast(ushort)0);
        volatileStore(t(tim_dmaintenr), cast(ushort)1);
        volatileStore(t(tim_ctlr1), cast(ushort)1);
        irq_line_enable(tim6_irq);
    }
    else
    {
        irq_line_disable(tim6_irq);
        volatileStore(t(tim_ctlr1), cast(ushort)0);
    }
}

ushort* t(uint offset)
    => cast(ushort*)(tim6_base + offset);

void tick_isr(uint)
{
    volatileStore(t(tim_intfr), cast(ushort)0);
    if (_ready !is null)
        _ready();
}

void eth_isr(uint)
{
    immutable status = read(dma_sr);
    uint clear = status & (dmasr_nis | dmasr_ais | dmasr_r | dmasr_t | dmasr_rbu | dmasr_phylink);
    if ((status & dmasr_rbu) && _chip_rev == 0x10)
    {
        // Revision 0x10 stalls on an exhausted ring until the descriptor after the current one is handed back.
        Desc* cur = cast(Desc*)read(dma_chrdr);
        volatileStore(&(cast(Desc*)cur.next).status, desc_own);
        write(dma_rpdr, 0);
    }
    if (status & dmasr_phylink)
        _phylink_pending = true;
    write(dma_sr, clear);
    if (_ready !is null)
        _ready();
}
