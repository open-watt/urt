// The exchange that prepares the radio firmware after its processor has started, per Linux's ath11k qmi.c.
module urt.driver.ipq6010.wlfw;

import urt.endian : littleEndianToNative, nativeToLittleEndian;

nothrow @nogc:

enum uint wlfw_service = 0x45, wlfw_instance = 0x0201;

// Where the board data goes. The firmware has the address built in.
enum uint board_data_address = 0x4abc_0000, calibration_address = board_data_address + 0x2_0000;
enum uint board_data_max = 0x2_0000, calibration_max = 0x2_0000;

enum WlfwStep : ubyte { off, register, host, memory_request, memory, memory_ready, identify, identified, board_data, calibration, microcode, initialise, configure, mode, operating, failed }

struct Wlfw
{
nothrow @nogc:

    WlfwStep step;
    ushort error, failed_request;
    uint chip, family, board, soc, version_;

    // Each returns the length of the request to send next, or 0 for none.
    size_t start(ubyte[] request)
    {
        this = Wlfw();
        step = WlfwStep.register;
        auto m = Writer(request, register, ++_transaction);
        m.put!ubyte(0x10, 1);           // firmware ready
        m.put!uint(0x15, 0x4b4e_454c);  // who we are
        m.put!ubyte(0x16, 1);           // memory request
        m.put!ubyte(0x17, 1);           // memory ready
        m.put!ubyte(0x18, 1);           // initialised
        m.put!ubyte(0x1b, 1);           // calibration done
        return m.finish();
    }

    // Call it once identified, with the board data and the calibration in place at their addresses.
    size_t load(uint board_size, uint calibration_size, ubyte[] request)
    {
        if (step != WlfwStep.identified)
            return 0;
        _calibration_size = calibration_size;
        step = WlfwStep.board_data;
        return announce(board_size, file_board, request);
    }

    size_t receive(const(ubyte)[] message, ubyte[] request)
    {
        if (message.length < header_length || step == WlfwStep.off || step == WlfwStep.failed)
            return 0;
        const kind = message[0];
        const transaction = read!ushort(message, 1), id = read!ushort(message, 3), length = read!ushort(message, 5);
        if (length > message.length - header_length)
            return 0;
        const body_ = message[header_length .. header_length + length];

        if (kind == indication)
        {
            if (id == memory_request)
            {
                if (!read_segments(find(body_, 0x01)))
                    return fail(id, 0);
            }
            else if (id == memory_ready)
                _ready = true;
            else if (id == initialised)
                _initialised = true;
        }
        else if (kind == response && transaction == _transaction)
        {
            const result = find(body_, 0x02);
            if (result.length < 4 || read!ushort(result, 0))
                return fail(id, result.length < 4 ? 0 : read!ushort(result, 2));
            switch (step)
            {
            case WlfwStep.register:
                step = WlfwStep.host;
                auto m = Writer(request, host, ++_transaction);
                m.put!uint(0x10, 1);
                m.put!ubyte(0x14, 1);   // we supply the board data
                m.put!ubyte(0x1a, 0);   // no earlier calibration
                m.put!ubyte(0x1c, 0);   // the full memory layout
                return m.finish();
            case WlfwStep.host:
                step = WlfwStep.memory_request;
                break;
            case WlfwStep.memory:
                step = WlfwStep.memory_ready;
                break;
            case WlfwStep.identify:
                identify(body_);
                step = WlfwStep.identified;
                return 0;
            case WlfwStep.board_data:
                step = WlfwStep.calibration;
                return announce(_calibration_size, file_calibration, request);
            case WlfwStep.calibration:
                step = WlfwStep.microcode;
                auto m = Writer(request, microcode, ++_transaction);
                m.put!ulong(0x01, 0);   // already loaded with the firmware
                m.put!uint(0x02, 0);
                return m.finish();
            case WlfwStep.microcode:
                step = WlfwStep.initialise;
                break;
            case WlfwStep.configure:
                step = WlfwStep.mode;
                auto m = Writer(request, mode, ++_transaction);
                m.put!uint(0x01, 0);    // normal operation
                m.put!ubyte(0x10, 0);   // no hardware debugging
                return m.finish();
            case WlfwStep.mode:
                step = WlfwStep.operating;
                return 0;
            default:
                return 0;
            }
        }

        if (step == WlfwStep.memory_request && _segments)
        {
            step = WlfwStep.memory;
            return answer_memory(request);
        }
        if (step == WlfwStep.memory_ready && _ready)
        {
            step = WlfwStep.identify;
            auto m = Writer(request, capabilities, ++_transaction);
            return m.finish();
        }
        if (step == WlfwStep.initialise && _initialised)
        {
            step = WlfwStep.configure;
            return configure(request);
        }
        return 0;
    }

    // What the firmware asked for: sizes and kinds.
    const(Segment)[] segments() const return
        => _asked[0 .. _segments];

    struct Segment
    {
        uint size, kind;
    }


private:

    Segment[52] _asked;
    uint _segments;
    uint _calibration_size;
    ushort _transaction;
    bool _ready, _initialised;

    size_t fail(ushort request, ushort why)
    {
        step = WlfwStep.failed;
        failed_request = request;
        error = why;
        return 0;
    }

    bool read_segments(const(ubyte)[] data)
    {
        if (!data.length || !data[0] || data[0] > _asked.length)
            return false;
        const count = data[0];
        data = data[1 .. $];
        foreach (i; 0 .. count)
        {
            if (data.length < 9)
                return false;
            _asked[i] = Segment(read!uint(data, 0), read!uint(data, 4));
            const skip = 9 + data[8] * 13;
            if (skip > data.length)
                return false;
            data = data[skip .. $];
        }
        _segments = count;
        return true;
    }

    size_t answer_memory(ubyte[] request)
    {
        enum uint kind_board_data = 2, kind_calibration = 4;

        auto m = Writer(request, respond_memory, ++_transaction);
        const start = m.open(0x01);
        ubyte count;
        m.add!ubyte(0);
        foreach (ref s; segments)
        {
            // Without an address for it, the firmware does not keep its calibration.
            if (s.kind != kind_board_data && s.kind != kind_calibration)
                continue;
            m.add!ulong(s.kind == kind_board_data ? board_data_address : 0);
            m.add(s.size);
            m.add(s.kind);
            m.add!ubyte(0);
            ++count;
        }
        m.close(start);
        request[start + 3] = count;
        return m.finish();
    }

    size_t announce(uint size, ubyte file, ubyte[] request)
    {
        auto m = Writer(request, load_file, ++_transaction);
        m.put!ubyte(0x01, 1);
        m.put!uint(0x10, board);
        m.put!uint(0x11, size);
        m.put!uint(0x12, 0);            // the first part
        m.put!ubyte(0x14, 1);           // and the last
        m.put!ubyte(0x15, file);
        return m.finish();
    }

    size_t configure(ubyte[] request)
    {
        auto m = Writer(request, configuration, ++_transaction);
        auto start = m.open(0x10);
        foreach (c; "WIN")
            m.add!ubyte(c);
        m.close(start);
        start = m.open(0x11);
        m.add!ubyte(pipes.length);
        foreach (uint i, ref p; pipes)
        {
            m.add(i);
            m.add!uint(p.direction);
            m.add!uint(p.entries);
            m.add!uint(p.size);
            m.add!uint(p.flags);
        }
        m.close(start);
        start = m.open(0x12);
        m.add!ubyte(services.length);
        foreach (ref s; services)
        {
            m.add!uint(s.service);
            m.add!uint(s.direction);
            m.add!uint(s.pipe);
        }
        m.close(start);
        return m.finish();
    }

    void identify(const(ubyte)[] body_)
    {
        static uint first(const(ubyte)[] data, size_t at = 0)
            => data.length >= at + 4 ? read!uint(data, at) : 0;

        chip = first(find(body_, 0x10));
        family = first(find(body_, 0x10), 4);
        const b = find(body_, 0x11);
        board = b.length ? first(b) : 0xff;
        soc = first(find(body_, 0x12));
        version_ = first(find(body_, 0x13));
    }
}

// The longest request here answers for every memory segment.
enum size_t wlfw_request_max = header_length + 4 + 52 * 17;


private:

enum size_t header_length = 7;
enum ubyte response = 2, indication = 4;
enum ubyte file_board = 0, file_calibration = 2;
enum ushort register = 0x20, capabilities = 0x24, load_file = 0x25, host = 0x34, memory_request = 0x35, respond_memory = 0x36,
    memory_ready = 0x37, initialised = 0x38, microcode = 0x3c, mode = 0x22, configuration = 0x23;

enum Direction : ubyte { to_host = 1, to_radio = 2, both = 3, host_only = 4 }

struct Pipe
{
    Direction direction;
    ubyte flags;
    ushort entries, size;
}

// The copy engine's pipes, as the firmware must set them up.
static immutable Pipe[11] pipes = [
    Pipe(Direction.to_radio, 0, 32, 2048),
    Pipe(Direction.to_host, 0, 32, 2048),
    Pipe(Direction.to_host, 0, 32, 2048),
    Pipe(Direction.to_radio, 0, 32, 2048),
    Pipe(Direction.to_radio, 8, 256, 256),
    Pipe(Direction.to_host, 0, 32, 2048),
    Pipe(Direction.both, 0, 32, 65535),
    Pipe(Direction.to_radio, 0, 32, 2048),
    Pipe(Direction.both, 0, 32, 65535),
    Pipe(Direction.to_radio, 0, 32, 2048),
    Pipe(Direction.host_only, 0, 0, 0),
];

struct Service
{
    ushort service;
    Direction direction;
    ubyte pipe;
}

// Which pipes carry which service.
static immutable Service[19] services = [
    Service(0x104, Direction.to_radio, 3), Service(0x104, Direction.to_host, 2),
    Service(0x102, Direction.to_radio, 3), Service(0x102, Direction.to_host, 2),
    Service(0x101, Direction.to_radio, 3), Service(0x101, Direction.to_host, 2),
    Service(0x103, Direction.to_radio, 3), Service(0x103, Direction.to_host, 2),
    Service(0x100, Direction.to_radio, 3), Service(0x100, Direction.to_host, 2),
    Service(0x105, Direction.to_radio, 7), Service(0x105, Direction.to_host, 2),
    Service(0x001, Direction.to_radio, 0), Service(0x001, Direction.to_host, 1),
    Service(0xfe00, Direction.to_radio, 0), Service(0xfe00, Direction.to_host, 1),
    Service(0x300, Direction.to_radio, 4), Service(0x300, Direction.to_host, 1),
    Service(0x600, Direction.to_host, 5),
];

T read(T)(const(ubyte)[] data, size_t at)
    => littleEndianToNative!T(data[at .. at + T.sizeof][0 .. T.sizeof]);

const(ubyte)[] find(const(ubyte)[] body_, ubyte kind)
{
    while (body_.length >= 3)
    {
        const length = read!ushort(body_, 1);
        if (length > body_.length - 3)
            break;
        if (body_[0] == kind)
            return body_[3 .. 3 + length];
        body_ = body_[3 + length .. $];
    }
    return null;
}

struct Writer
{
nothrow @nogc:

    this(ubyte[] bytes, ushort id, ushort transaction)
    {
        _bytes = bytes;
        add!ubyte(0);
        add(transaction);
        add(id);
        add!ushort(0);
    }

    void put(T)(ubyte kind, T value)
    {
        const at = open(kind);
        add(value);
        close(at);
    }

    size_t open(ubyte kind)
    {
        const at = _at;
        add(kind);
        add!ushort(0);
        return at;
    }

    void close(size_t at)
    {
        _bytes[at + 1 .. at + 3] = nativeToLittleEndian(cast(ushort)(_at - at - 3));
    }

    void add(T)(const T value)
    {
        _bytes[_at .. _at + T.sizeof] = nativeToLittleEndian(value);
        _at += T.sizeof;
    }

    size_t finish()
    {
        _bytes[5 .. 7] = nativeToLittleEndian(cast(ushort)(_at - header_length));
        return _at;
    }


private:

    ubyte[] _bytes;
    size_t _at;
}


unittest
{
    Wlfw w;
    ubyte[wlfw_request_max] request;
    size_t length = w.start(request[]);
    static immutable ubyte[34] first = [0, 1, 0, 0x20, 0, 27, 0, 0x10, 1, 0, 1, 0x15, 4, 0, 0x4c, 0x45, 0x4e, 0x4b,
        0x16, 1, 0, 1, 0x17, 1, 0, 1, 0x18, 1, 0, 1, 0x1b, 1, 0, 1];
    assert(request[0 .. length] == first[]);

    static immutable ubyte[14] done = [2, 1, 0, 0x20, 0, 7, 0, 0x02, 4, 0, 0, 0, 0, 0];
    ubyte[14] reply = done;
    length = w.receive(reply[], request[]);
    assert(length == 7 + 7 + 4 * 3 && w.step == WlfwStep.host && request[3] == 0x34 && request[1] == 2);

    // The memory request may overtake the reply.
    static immutable ubyte[7 + 3 + 1 + 9 + 9 + 13] asks = [4, 0, 0, 0x35, 0, 35, 0, 0x01, 32, 0, 2,
        0, 0, 4, 0, 2, 0, 0, 0, 0,
        0, 0, 0x48, 0, 4, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0];
    assert(!w.receive(asks[], request[]) && w.segments.length == 2);
    assert(w.segments[0] == Wlfw.Segment(0x4_0000, 2) && w.segments[1] == Wlfw.Segment(0x48_0000, 4));
    assert(!w.receive(reply[], request[]), "an old reply must be ignored");
    reply[1] = 2;
    length = w.receive(reply[], request[]);
    assert(length == 7 + 3 + 1 + 2 * 17 && w.step == WlfwStep.memory);
    static immutable ubyte[21] answer = [0x01, 35, 0, 2, 0, 0, 0xbc, 0x4a, 0, 0, 0, 0, 0, 0, 4, 0, 2, 0, 0, 0, 0];
    assert(request[7 .. 28] == answer);

    reply[1] = 3;
    assert(!w.receive(reply[], request[]) && w.step == WlfwStep.memory_ready);
    static immutable ubyte[7] ready = [4, 0, 0, 0x37, 0, 0, 0];
    assert(w.receive(ready[], request[]) == 7 && request[3] == 0x24 && w.step == WlfwStep.identify);

    static immutable ubyte[7 + 7 + 11 + 7] identity = [2, 4, 0, 0x24, 0, 25, 0, 0x02, 4, 0, 0, 0, 0, 0,
        0x10, 8, 0, 1, 0, 0, 0, 2, 0, 0, 0, 0x11, 4, 0, 0x10, 0, 0, 0];
    assert(!w.receive(identity[], request[]) && w.step == WlfwStep.identified);
    assert(w.chip == 1 && w.family == 2 && w.board == 0x10 && !w.soc);

    static immutable ubyte[33] file = [0x01, 1, 0, 1, 0x10, 4, 0, 0x10, 0, 0, 0, 0x11, 4, 0, 0, 0, 1, 0,
        0x12, 4, 0, 0, 0, 0, 0, 0x14, 1, 0, 1, 0x15, 1, 0, 0];
    assert(w.load(0x1_0000, 0x8000, request[]) == 7 + 33 && request[3] == 0x25 && request[7 .. 40] == file);
    reply[1] = 5;
    assert(w.receive(reply[], request[]) == 7 + 33 && request[3] == 0x25 && request[22] == 0x80 && request[39] == 2);
    reply[1] = 6;
    assert(w.receive(reply[], request[]) == 7 + 11 + 7 && request[3] == 0x3c && w.step == WlfwStep.microcode);
    static immutable ubyte[7] started = [4, 0, 0, 0x38, 0, 0, 0];
    assert(!w.receive(started[], request[]) && w.step == WlfwStep.microcode, "the reply comes first");
    reply[1] = 7;
    assert(w.receive(reply[], request[]) == 7 + 6 + 4 + 11 * 20 + 4 + 19 * 12 && request[3] == 0x23 && w.step == WlfwStep.configure);
    static immutable ubyte[30] configuration = [0x10, 3, 0, 'W', 'I', 'N', 0x11, 221, 0, 11,
        0, 0, 0, 0, 2, 0, 0, 0, 32, 0, 0, 0, 0, 8, 0, 0, 0, 0, 0, 0];
    assert(request[7 .. 37] == configuration);
    reply[1] = 8;
    assert(w.receive(reply[], request[]) == 7 + 7 + 4 && request[3] == 0x22 && w.step == WlfwStep.mode);
    reply[1] = 9;
    assert(!w.receive(reply[], request[]) && w.step == WlfwStep.operating);

    w.start(request[]);
    reply[1] = 1;
    reply[10] = 1;
    reply[12] = 3;
    assert(!w.receive(reply[], request[]) && w.step == WlfwStep.failed && w.error == 3 && w.failed_request == 0x20);
}
