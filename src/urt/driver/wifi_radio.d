/// The bare radio API: what a driver provides so that a Wi-Fi MAC above it can run stations and access points.
/// Chips whose firmware does that itself provide the API in urt.driver.wifi instead.
///
/// The MAC makes the calls in RadioCalls. The radio answers through RadioEvents. Rules:
///   - Events may come at any time, also inside an interrupt handler and before the call they answer has returned.
///     The MAC only queues them there, copying what it needs, and handles them in its own service call.
///   - The MAC makes its calls from one place, never from inside an event.
///   - The items of received() end with stop(), or when the radio fails. The MAC then forgets them without giving them back.
///   - Nothing passed by reference or slice stays valid afterwards, except RadioSettings.region.
///   - The MAC numbers the links from zero, below access_points + 2. Their kind comes with address() and create_link().
///
/// The driver owns its radios. It defines num_wifi, the type WifiRadio, and wifi_radio(index), which returns a reference to one.
/// It calls what wifi_set_ready_callback registered when an interrupt or another task has left work for advance().
module urt.driver.wifi_radio;

import urt.driver.wifi : WifiBandwidth, WifiScanConfig;
import urt.driver.wpa.ht : Ability;
import urt.driver.wpa.region : WifiRegion;

nothrow @nogc:


enum LinkKind : ubyte
{
    station,
    monitor,
    access_point,
}

enum Encapsulation : ubyte
{
    raw,            // a whole 802.11 frame, sent as it is
    native,         // an 802.11 data frame, which the radio encrypts
    ethernet,       // an Ethernet frame, which the radio converts and encrypts
    management,     // an 802.11 management frame
}

// Frames without a traffic class count as one more class when received.
enum ubyte no_tid = 8;

enum size_t management_header = 24;

struct RadioSettings
{
    ubyte index;                // of the radio, on a chip with several
    int power;                  // dBm, or zero for the radio's own default
    WifiBandwidth width_limit;
    bool region_known;          // otherwise the region holds what nearly every country allows
    const(WifiRegion)* region;  // never null
}

struct LinkSettings
{
    ubyte number, centre;       // channels
    ubyte limit;                // dBm
    ubyte dtim_period;
    ushort interval;            // between beacons
    WifiBandwidth width;
    bool modern, hidden;        // modern means 802.11n or later
    const(ubyte)[] name;
}

struct Received
{
    ushort peer, sequence;
    ubyte rssi;                 // dB above the radio's noise floor
    ubyte encryption, tid;
    bool raw, retry, group;
    bool stranger;              // from a sender that is not a peer
    align(4) ulong packet_number;
}

/// How the radio reports to the MAC.
struct RadioEvents
{
nothrow @nogc:

    void delegate(uint link, bool ok) link_started;                     // answers start_link
    void delegate(uint link) link_stopped;                              // answers stop_link
    // The radio may also add peers of its own, and the MAC ignores an address it did not ask for.
    void delegate(uint link, scope const(ubyte)[] mac, uint peer, bool ok) peer_added; // answers add_peer with the radio's own number for it
    void delegate(uint peer) peer_removed;                              // answers remove_peer, once for each number peer_added gave
    void delegate(uint slot, bool acknowledged) sent;                   // answers a transmit that returned a slot
    void delegate(bool ok) scan_done;                                   // answers start_scan, also after stop_scan
    void delegate(scope const(ubyte)[] frame, byte rssi, ubyte channel) management; // without the checksum, and rssi in dBm
    bool delegate(ref const Received info, uint item) received;         // true if the MAC keeps the item, until it calls unpack or recycle. Any number but uint.max will do for an item
    void delegate(uint peer, uint tid, uint size) session;              // a peer begins to bundle frames in a window of this size, or ends it with zero
    void delegate(scope const(ubyte)[] mac) peer_lost;                  // the peer stopped answering
    void delegate(uint link) beacons_lost;                              // the station no longer hears its access point
}

/// The sizes a radio declares.
struct RadioLimits
{
    uint access_points;
    uint peers;                 // above every number given in peer_added
    uint transmit_slots;        // above every slot that transmit returns
    uint receive_items;         // most items of received() at once
    ubyte streams;              // spatial streams
    ushort clients;             // of all access points together
    ushort default_clients;     // of one access point, until it is configured
    byte noise_floor;           // dBm
}

/// The calls a radio provides. Nothing creates one of these: check_radio compares a radio with it.
/// The calls that only return something may be fields instead.
struct RadioCalls
{
nothrow @nogc:

    // ---- starting and stopping ----

    /// Comes first, and only stores things. False if the radio can't work, such as without its factory data.
    bool open(ref const RadioSettings settings, RadioEvents events);

    /// The address each link uses. Valid once open.
    ubyte[6] address(uint link, LinkKind kind);

    /// Begins to start the radio. False if it can't, and the MAC tries again later.
    bool start();

    /// Begins to stop it, and the radio forgets its links, peers and keys. The MAC goes on calling advance() until it is settled.
    void stop();

    /// True once the radio has started and takes the calls below this section, until it stops or fails.
    bool running();

    /// True before start(), and again once nothing of a stopped or failed radio is active.
    bool settled();

    /// Why it stopped by itself.
    string error();

    /// Does the waiting work and reports it. Returns the most milliseconds to wait before the next call.
    uint advance();

    /// True if advance() stopped early and wants to be called again at once.
    bool unfinished();

    /// Comes once after each start, as soon as the radio is running.
    void prepare();

    /// What the radio can do, asked after prepare(). The MAC offers peers nothing beyond this.
    Ability ability();

    /// Changes the power given to open, in dBm.
    void set_power(int dbm);

    // ---- interrupts ----

    /// Clears what the interrupt reported. Comes just before advance() while the radio is running, so that nothing arriving later is missed.
    void acknowledge();

    /// Lets the next arrival raise an interrupt. Comes last, after all the work, while the radio is running.
    void arm();

    /// Keeps a radio that no longer runs from raising interrupts.
    void mute();

    // ---- links ----

    /// Comes once for each link after every start(), before its first start_link.
    void create_link(uint link, LinkKind kind, ref const ubyte[6] mac);

    /// Puts the link on its channel. Links that run together always share one.
    void start_link(uint link, ref const LinkSettings settings);
    void stop_link(uint link);

    /// An access point sends beacons from now on, or a station has joined, with the id it was given.
    void raise_link(uint link, uint id, ref const ubyte[6] bssid);
    void lower_link(uint link);

    /// Comes before raise_link, and again whenever the beacon changes. The six byte traffic map starts at tim.
    /// The radio fills in the map, the timestamp and the sequence number.
    void set_beacon(uint link, scope const(ubyte)[] frame, size_t tim);

    // ---- peers ----

    /// Makes room for a client, or for the access point that a station joins.
    void add_peer(uint link, ref const ubyte[6] mac);
    void remove_peer(uint link, ref const ubyte[6] mac);

    /// What the peer can do, limited to the radio's own ability. Rates are in units of 500 kb/s.
    void set_peer(uint link, ref const ubyte[6] mac, uint id, uint capability, scope const(ubyte)[] rates, ref const Ability ability, WifiBandwidth width, bool secured);

    /// Ordinary frames may flow, because the login is done or there is none.
    void authorise(uint link, ref const ubyte[6] mac);

    /// A CCMP key. A group key comes with the address of its access point, on both sides.
    bool install_key(uint link, ref const ubyte[6] mac, uint key_index, bool group, scope const(ubyte)[] key);

    // ---- sending ----

    /// Queues a copy of the frame and returns its slot, or a negative number if there is no room.
    /// Plain means unencrypted even if the peer has a key. Tid is 16 for a frame without a traffic class.
    int transmit(uint link, scope const(ubyte)[] frame, Encapsulation type, bool plain, uint tid);

    /// How many frames wait to be sent.
    uint transmit_pending();

    // ---- receiving ----

    /// Describes an item again that the MAC has kept since received().
    void describe(uint item, ref Received info);

    /// The start of the 802.11 header as it was sent, padded with zeros. Comes before unpack(), which gives the item back.
    void header(uint item, ref ubyte[32] dst);

    /// Passes on each packet of the item as an Ethernet frame, or a raw item as it came, and then recycles it.
    void unpack(uint item, scope void delegate(const(ubyte)[] packet) nothrow @nogc take);
    void recycle(uint item);

    /// How many items the MAC keeps.
    uint held();

    /// True if the radio is running out of room for frames, and the MAC should give back what it keeps.
    bool crowded();

    // ---- scanning ----

    /// False if the scan can't start, and then there is no scan_done.
    bool start_scan(ref const WifiScanConfig config);
    void stop_scan();
}

/// Names whatever a radio is missing.
template check_radio(Radio)
{
    static foreach (name; __traits(allMembers, RadioLimits))
        static assert(declares!(Radio, name), Radio.stringof ~ " has to declare: enum " ~ typeof(__traits(getMember, RadioLimits, name)).stringof ~ " " ~ name);

    static foreach (name; __traits(allMembers, RadioCalls))
        static assert(provides!(Radio, name), Radio.stringof ~ " has to provide: " ~ name ~ ", as " ~ typeof(__traits(getMember, RadioCalls, name)).stringof);

    enum bool check_radio = true;
}


private:

enum bool declares(Radio, string name) = __traits(compiles, { enum typeof(__traits(getMember, RadioLimits, name)) value = __traits(getMember, Radio, name); });

template provides(Radio, string name)
{
    static if (is(typeof(__traits(getMember, RadioCalls, name)) P == __parameters) && P.length == 0)
    {
        alias Result = typeof(__traits(getMember, RadioCalls.init, name)());
        static if (is(Result == void))
            enum bool provides = __traits(compiles, (ref Radio radio) nothrow @nogc { __traits(getMember, radio, name)(); });
        else
            enum bool provides = __traits(compiles, (ref Radio radio) nothrow @nogc { Result value = __traits(getMember, radio, name); });
    }
    else
        enum bool provides = __traits(compiles, (ref Radio radio) nothrow @nogc {
            typeof(&__traits(getMember, RadioCalls.init, name)) call = &__traits(getMember, radio, name);
        });
}


unittest
{
    // Everything from the list, as plainly as it can be provided.
    static struct Complete
    {
    nothrow @nogc:
        enum uint access_points = 2, peers = 8, transmit_slots = 8, receive_items = 8;
        enum ubyte streams = 1, clients = 4, default_clients = 4;
        enum byte noise_floor = -95;
        bool running, settled, unfinished, crowded;
        string error;
        uint held;

        bool open(ref const RadioSettings, RadioEvents) => true;
        ubyte[6] address(uint, LinkKind) const => typeof(return).init;
        bool start() => true;
        void stop() {}
        uint advance() => 1;
        void prepare() {}
        void set_power(int) {}
        Ability ability() const => Ability.init;
        void acknowledge() {}
        void arm() {}
        void mute() {}
        void create_link(uint, LinkKind, ref const ubyte[6]) {}
        void start_link(uint, ref const LinkSettings) {}
        void stop_link(uint) {}
        void raise_link(uint, uint, ref const ubyte[6]) {}
        void lower_link(uint) {}
        void set_beacon(uint, scope const(ubyte)[], size_t) {}
        void add_peer(uint, ref const ubyte[6]) {}
        void remove_peer(uint, ref const ubyte[6]) {}
        void set_peer(uint, ref const ubyte[6], uint, uint, scope const(ubyte)[], ref const Ability, WifiBandwidth, bool) {}
        void authorise(uint, ref const ubyte[6]) {}
        bool install_key(uint, ref const ubyte[6], uint, bool, scope const(ubyte)[]) => true;
        int transmit(uint, scope const(ubyte)[], Encapsulation, bool, uint) => -1;
        uint transmit_pending() const => 0;
        void describe(uint, ref Received) {}
        void header(uint, ref ubyte[32]) {}
        void unpack(uint, scope void delegate(const(ubyte)[]) nothrow @nogc) {}
        void recycle(uint) {}
        bool start_scan(ref const WifiScanConfig) => true;
        void stop_scan() {}
    }
    static assert(check_radio!Complete);

    static struct Lacking
    {
        Complete base;
        alias base this;
        @disable void stop_scan();
        int transmit(uint, scope const(ubyte)[]) nothrow @nogc => -1;
        enum string clients = "many";
    }
    static assert(!provides!(Lacking, "transmit") && !declares!(Lacking, "clients"));
    static assert(provides!(Lacking, "start_scan") && declares!(Lacking, "peers"));
    static assert(!provides!(Lacking, "stop_scan"));
}
