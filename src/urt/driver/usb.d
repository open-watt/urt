module urt.driver.usb;

import urt.mem.page : Page;
import urt.result : Result, InternalResult;
import urt.time : MonoTime;

debug
{
    version (Windows)
        version = UsbLoopback;
    else version (linux)
        version = UsbLoopback;
}

version (UsbLoopback)
    public import urt.driver.usb_loopback;
else version (Espressif)
    public import urt.driver.esp32.usb;
else version (MT7621)
    public import urt.driver.xhci;
else version (IPQ4018)
    public import urt.driver.xhci;
else
    enum uint num_usb = 0;

// A backend with ports also says what its consumers need to carry code for: usb_host_ports, and usb_gadget_ports for
// device ports that present an identity given to them.

nothrow @nogc:


enum UsbSpeed : ubyte
{
    low,
    full,
    high,
    super_,
}

enum UsbRole : ubyte
{
    none,
    host,
    device,
}

enum UsbMode : ubyte
{
    host,
    device,
    otg,    // the role follows the ID pin or Type-C CC
}

// A CDC ACM function's data interface and bulk endpoints.
struct UsbAcmFunction
{
    ubyte data;
    ubyte ep_in;
    ubyte ep_out;
}

struct UsbPortInfo
{
    const(char)[] name;
    const(UsbAcmFunction)* fixed;   // a fixed-function peripheral's serial function; such a port takes no identity
    UsbSpeed max_speed;
    bool host;
    bool device;
    bool otg;
    bool scatter_gather;    // a transfer may span a page chain; otherwise one page
    ubyte phy;              // ports sharing a phy are mutually exclusive
    ubyte dma_alignment;    // payload start and end on this boundary go to the controller without a bounce
}

struct UsbConfig
{
    UsbMode mode;
    UsbSpeed max_speed = UsbSpeed.high;
    byte vbus_enable_gpio = -1;
    byte vbus_sense_gpio = -1;
}

struct UsbPort
{
    ubyte port = ubyte.max;
}

bool is_open(ref const UsbPort p) pure
    => p.port != ubyte.max;

// A handle to the far end. The generation goes stale when the peer detaches, so a handle held past detach refers to
// nothing rather than to whatever reuses the slot.
struct UsbPeer
{
    ubyte port = ubyte.max;
    ubyte slot;
    ubyte generation;
}

bool is_valid(ref const UsbPeer p) pure
    => p.port != ubyte.max;

enum UsbPeerString : ubyte
{
    manufacturer,
    product,
    serial,
}


enum ubyte usb_dir_in = 0x80;

enum UsbRequestType : ubyte
{
    standard    = 0x00,
    class_      = 0x20,
    vendor      = 0x40,
    type_mask   = 0x60,

    device      = 0x00,
    interface_  = 0x01,
    endpoint    = 0x02,
    other       = 0x03,
    recipient_mask = 0x1F,
}

enum UsbRequest : ubyte
{
    get_status          = 0,
    clear_feature       = 1,
    set_feature         = 3,
    set_address         = 5,
    get_descriptor      = 6,
    set_descriptor      = 7,
    get_configuration   = 8,
    set_configuration   = 9,
    get_interface       = 10,
    set_interface       = 11,
}

enum UsbDescriptorType : ubyte
{
    device          = 1,
    configuration   = 2,
    string_         = 3,
    interface_      = 4,
    endpoint        = 5,
    qualifier       = 6,
    other_speed     = 7,
    association     = 11,
    bos             = 15,
    cs_interface    = 0x24,
    cs_endpoint     = 0x25,
    hub             = 0x29,
}

enum UsbClass : ubyte
{
    per_interface   = 0x00,
    audio           = 0x01,
    cdc             = 0x02,
    hid             = 0x03,
    mass_storage    = 0x08,
    hub             = 0x09,
    cdc_data        = 0x0A,
    wireless        = 0xE0,
    misc            = 0xEF,
    vendor          = 0xFF,
}

enum UsbTransferType : ubyte
{
    control,
    isochronous,
    bulk,
    interrupt,
}

struct UsbSetup
{
nothrow @nogc:
    ubyte request_type;
    ubyte request;
    ushort value;
    ushort index;
    ushort length;

    bool is_in() const pure
        => (request_type & usb_dir_in) != 0;

    ubyte[8] to_bytes() const pure
        => [ request_type, request, cast(ubyte)value, cast(ubyte)(value >> 8), cast(ubyte)index, cast(ubyte)(index >> 8),
             cast(ubyte)length, cast(ubyte)(length >> 8) ];

    static UsbSetup from_bytes(ref const ubyte[8] b) pure
        => UsbSetup(b[0], b[1], cast(ushort)(b[2] | b[3] << 8), cast(ushort)(b[4] | b[5] << 8), cast(ushort)(b[6] | b[7] << 8));
}

struct UsbDeviceDescriptor
{
    ushort usb_version;
    ubyte device_class;
    ubyte device_subclass;
    ubyte device_protocol;
    ubyte max_packet_0;
    ushort vendor_id;
    ushort product_id;
    ushort device_version;
    ubyte manufacturer;
    ubyte product;
    ubyte serial;
    ubyte num_configurations;
}

bool usb_parse_device_descriptor(const(ubyte)[] b, out UsbDeviceDescriptor desc) pure
{
    if (b.length < 18 || b[0] < 18 || b[1] != UsbDescriptorType.device)
        return false;
    desc = UsbDeviceDescriptor(cast(ushort)(b[2] | b[3] << 8), b[4], b[5], b[6], b[7], cast(ushort)(b[8] | b[9] << 8),
                               cast(ushort)(b[10] | b[11] << 8), cast(ushort)(b[12] | b[13] << 8), b[14], b[15], b[16], b[17]);
    return true;
}

// Walks the descriptors of a configuration tree, each slice starting at its bLength byte. A truncated or zero-length
// descriptor ends the walk.
struct UsbDescriptors
{
nothrow @nogc:
    const(ubyte)[] remain;

    bool empty() const pure
        => remain.length < 2 || remain[0] < 2 || remain[0] > remain.length;

    const(ubyte)[] front() const pure
        => remain[0 .. remain[0]];

    ubyte type() const pure
        => remain[1];

    void popFront() pure
    {
        remain = remain[remain[0] .. $];
    }
}


enum UsbEvent : ubyte
{
    role_changed,       // info.role
    vbus_fault,         // overcurrent on a host port's VBUS

    attached,           // host: a peer is addressed and described; its descriptors and strings are readable
    attach_failed,      // host: something on the bus would not enumerate
    detached,           // host: the peer is gone; its transfers completed as gone before this

    connected,          // device: started with a host present; a stop and start is a new session and a new peer
    reset,              // device: bus reset; back to the default address, unconfigured
    suspended,
    resumed,
    disconnected,       // device: the session ended, by the host going or a stop; transfers completed as gone before this

    configured,         // info.configuration; 0 when deconfigured
    interface_changed,  // info.interface_ now runs alternate setting info.alt
    setup,              // device: a request the port does not answer; reply with usb_setup_reply or usb_setup_stall
}

struct UsbEventInfo
{
    UsbPeer peer;
    UsbRole role;
    UsbSpeed speed;
    ubyte configuration;
    ubyte interface_;
    ubyte alt;
    UsbSetup setup;
    Page* data;             // setup: the OUT data stage, lent for the call
}

// Delivered from usb_service(). May submit, reply and close; must not call usb_service().
alias UsbEventCallback = void function(void* context, UsbEvent event, ref const UsbEventInfo info) nothrow @nogc;

// May fire from interrupt context or a driver thread: signal or schedule usb_service(), nothing more.
alias UsbReadyCallback = void function() nothrow @nogc;

// Caller-owned, and stays put until its callback. The page travels with the transfer and comes back in it: OUT sends
// its data, IN fills up to its length and sets the length received. Control transfers address endpoint 0 with a setup;
// their data stage is the page, if any.
struct UsbTransfer
{
nothrow @nogc:
    enum Status : ubyte
    {
        idle,
        pending,
        complete,
        stalled,
        timeout,
        error,
        cancelled,
        gone,       // the peer detached
    }

    alias Callback = void function(ref UsbTransfer xfer) nothrow @nogc;

    Page* page;
    void* user_data;
    Callback callback;
    UsbSetup setup;
    ubyte endpoint;     // address with usb_dir_in for IN
    Status status;
    bool zero_packet;   // OUT: end with a zero-length packet when the length is a multiple of the packet size

    bool is_pending() const pure
        => status == Status.pending;

package:
    UsbTransfer* next;
}


UsbPortInfo usb_port_info(ubyte port)
{
    static if (num_usb == 0)
        assert(false, "no USB on this platform");
    else
    {
        assert(port < num_usb);
        return usb_hw_port_info(port);
    }
}

int usb_find_port(const(char)[] name)
{
    static if (num_usb > 0)
    {
        foreach (ubyte i; 0 .. num_usb)
            if (usb_hw_port_info(i).name[] == name[])
                return i;
    }
    return -1;
}

void usb_set_ready_callback(UsbReadyCallback cb)
{
    static if (num_usb > 0)
        usb_hw_set_ready_callback(cb);
}

Result usb_open(ref UsbPort p, ubyte port, ref const UsbConfig cfg, UsbEventCallback cb, void* context)
{
    static if (num_usb == 0)
        assert(false, "no USB on this platform");
    else
    {
        if (p.is_open)
            return InternalResult.already_exists;
        if (port >= num_usb)
            return InternalResult.invalid_parameter;
        UsbPortInfo info = usb_hw_port_info(port);
        if ((cfg.mode == UsbMode.host && !info.host) || (cfg.mode == UsbMode.device && !info.device) || (cfg.mode == UsbMode.otg && !info.otg))
            return InternalResult.unsupported;
        foreach (ubyte i; 0 .. num_usb)
            if (_open[i] && usb_hw_port_info(i).phy == info.phy)
                return InternalResult.already_exists;
        if (!usb_hw_open(port, cfg, cb, context))
            return InternalResult.failed;
        _open[port] = true;
        p.port = port;
        return Result.success;
    }
}

// Detaches every peer first: their transfers complete as gone and the events are delivered before return.
void usb_close(ref UsbPort p)
{
    static if (num_usb > 0)
    {
        if (!p.is_open)
            return;
        usb_hw_close(p.port);
        _open[p.port] = false;
    }
    p = UsbPort.init;
}

UsbRole usb_role(ref const UsbPort p)
{
    static if (num_usb == 0)
        return UsbRole.none;
    else
        return p.is_open ? usb_hw_role(p.port) : UsbRole.none;
}

// Delivers events and transfer completions in caller context; true when work remains after the budget.
bool usb_service(ref UsbPort p, size_t budget = 32)
{
    static if (num_usb == 0)
        return false;
    else
        return p.is_open && usb_hw_service(p.port, budget);
}

// When usb_service() next has timed work (debounce, reset recovery), if it has any.
bool usb_next_wakeup(ref UsbPort p, out MonoTime when)
{
    static if (num_usb == 0)
        return false;
    else
        return p.is_open && usb_hw_next_wakeup(p.port, when);
}


// What a device port presents. Configurations are whole trees, selected by their bConfigurationValue. Strings are
// UTF-8 and indexed from 1. Everything is borrowed until usb_device_stop().
struct UsbIdentity
{
    const(ubyte)[] device;
    const(const(ubyte)[])[] configurations;
    const(const(char)[])[] strings;
    ushort language = 0x0409;
}

// Connects to the host. A fixed-function port takes null and presents its own identity; every other port requires one.
Result usb_device_start(ref UsbPort p, const(UsbIdentity)* identity)
{
    static if (num_usb == 0)
        assert(false, "no USB on this platform");
    else
    {
        if (usb_hw_role(p.port) != UsbRole.device)
            return InternalResult.invalid_parameter;
        if ((identity is null) != (usb_hw_port_info(p.port).fixed !is null))
            return InternalResult.invalid_parameter;
        static if (usb_gadget_ports)
        {
            if (identity !is null)
            {
                UsbDeviceDescriptor dd;
                if (!usb_parse_device_descriptor(identity.device, dd) || dd.num_configurations != identity.configurations.length)
                    return InternalResult.invalid_parameter;
            }
        }
        return usb_hw_device_start(p.port, identity) ? Result.success : InternalResult.failed;
    }
}

// Disconnects from the host; the host sees an unplug.
void usb_device_stop(ref UsbPort p)
{
    static if (num_usb > 0)
        usb_hw_device_stop(p.port);
}

// Completes the pending setup request, taking data as the IN data stage; null acknowledges.
Result usb_setup_reply(UsbPeer peer, Page* data)
{
    static if (num_usb == 0)
        assert(false, "no USB on this platform");
    else
        return usb_hw_setup_reply(peer, data, false) ? Result.success : InternalResult.invalid_parameter;
}

Result usb_setup_stall(UsbPeer peer)
{
    static if (num_usb == 0)
        assert(false, "no USB on this platform");
    else
        return usb_hw_setup_reply(peer, null, true) ? Result.success : InternalResult.invalid_parameter;
}


// Valid from the attached event until detached; empty for a stale peer.
const(ubyte)[] usb_device_descriptor(UsbPeer peer)
{
    static if (num_usb == 0)
        return null;
    else
        return usb_hw_device_descriptor(peer);
}

// The first configuration's whole tree.
const(ubyte)[] usb_config_descriptor(UsbPeer peer)
{
    static if (num_usb == 0)
        return null;
    else
        return usb_hw_config_descriptor(peer);
}

const(char)[] usb_peer_string(UsbPeer peer, UsbPeerString which)
{
    static if (num_usb == 0)
        return null;
    else
        return usb_hw_peer_string(peer, which);
}

// The root port number then each hub port down to the peer; stable while the cabling is.
const(ubyte)[] usb_peer_path(UsbPeer peer)
{
    static if (num_usb == 0)
        return null;
    else
        return usb_hw_peer_path(peer);
}

UsbSpeed usb_peer_speed(UsbPeer peer)
{
    static if (num_usb == 0)
        return UsbSpeed.full;
    else
        return usb_hw_peer_speed(peer);
}

// Completes with a configured event.
Result usb_set_configuration(UsbPeer peer, ubyte value)
{
    static if (num_usb == 0)
        assert(false, "no USB on this platform");
    else
        return usb_hw_set_configuration(peer, value) ? Result.success : InternalResult.invalid_parameter;
}

// Host: opens the endpoints of one interface of the active configuration, as controllers and OS stacks that manage
// endpoints per interface require. The endpoints are open on return. Leaving alternate setting 0 or returning to it
// sends SET_INTERFACE, which completes with an interface_changed event reporting alt 0 if the peer refused.
Result usb_claim_interface(UsbPeer peer, ubyte interface_, ubyte alt)
{
    static if (num_usb == 0)
        assert(false, "no USB on this platform");
    else
        return usb_hw_claim_interface(peer, interface_, alt) ? Result.success : InternalResult.invalid_parameter;
}

// Queued transfers on the interface's endpoints complete as cancelled before return. A device's endpoints stay open, as
// its configuration owns them.
void usb_release_interface(UsbPeer peer, ubyte interface_)
{
    static if (num_usb > 0)
        usb_hw_release_interface(peer, interface_);
}


// Host: endpoint 0, or an endpoint of a claimed interface. Device: an endpoint of the active configuration's current
// alternate settings, never 0 (setup is replied to). Transfers on one endpoint complete in order; an IN ends at a short
// packet or when its page is full. No isochronous yet.
Result usb_submit(UsbPeer peer, ref UsbTransfer xfer)
{
    static if (num_usb == 0)
        assert(false, "no USB on this platform");
    else
    {
        if (xfer.is_pending)
            return InternalResult.already_exists;
        if (xfer.page && xfer.page.next && !usb_hw_port_info(peer.port).scatter_gather)
            return InternalResult.unsupported;
        xfer.status = UsbTransfer.Status.pending;
        if (!usb_hw_submit(peer, xfer))
        {
            xfer.status = UsbTransfer.Status.idle;
            return InternalResult.invalid_parameter;
        }
        return Result.success;
    }
}

// The transfer completes as cancelled through usb_service(), unless it completed first.
void usb_cancel(UsbPeer peer, ref UsbTransfer xfer)
{
    static if (num_usb > 0)
    {
        if (xfer.is_pending)
            usb_hw_cancel(peer, xfer);
    }
}


private:

static if (num_usb > 0)
    __gshared bool[num_usb] _open;
