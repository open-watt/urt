module urt.driver.ipq4018.firmware;

import urt.endian : littleEndianToNative, nativeToLittleEndian;

nothrow @nogc:

enum size_t board_data_length = 12_064;
enum size_t max_message = 256;

struct RadioFirmware
{
    const(char)[] version_;
    const(ubyte)[] otp, image, swap;
    uint features, wmi_interface, htt_interface;
}

// Slices refer to file.
bool parse_firmware(const(ubyte)[] file, out RadioFirmware firmware)
{
    static immutable char[11] magic = "QCA-ATH10K\0";
    if (file.length < 12 || file[0 .. 11] != cast(const(ubyte)[])magic[])
        return false;
    file = file[12 .. $];
    while (file.length >= 8)
    {
        const id = word(file, 0), length = word(file, 4);
        file = file[8 .. $];
        if (length > file.length)
            return false;
        const value = file[0 .. length];
        switch (id)
        {
        case 0:
            firmware.version_ = cast(const(char)[])value;
            break;
        case 2:
            foreach (i, b; value)
            {
                if (i < 4)
                    firmware.features |= b << i * 8;
            }
            break;
        case 3:
            firmware.image = value;
            break;
        case 4:
            firmware.otp = value;
            break;
        case 5:
        case 6:
            if (length != 4)
                return false;
            (id == 5 ? firmware.wmi_interface : firmware.htt_interface) = word(value, 0);
            break;
        case 7:
            firmware.swap = value;
            break;
        default:
            break;
        }
        const padded = (size_t(length) + 3) & ~size_t(3);
        file = file[padded < file.length ? padded : file.length .. $];
    }
    return firmware.image.length && firmware.otp.length;
}

// Code the radio fetches from host memory while it runs.
struct SwapSegment
{
    uint descriptor, address, capacity, length;
}

// Copies the code into memory, which must be at least as long as the record.
bool unpack_swap(const(ubyte)[] record, ubyte[] memory, uint address, out SwapSegment segment)
{
    if (memory.length < record.length)
        return false;
    size_t used;
    for (size_t at = 0; record.length - at >= 16;)
    {
        const length = word(record, at + 4);
        if (!length)
        {
            if (record.length - at != 16 || word(record, at) || word(record, at + 8) || !used)
                return false;
            segment = SwapSegment(word(record, at + 12), address, cast(uint)((record.length + 1) & ~size_t(1)), cast(uint)used);
            return true;
        }
        if (length > record.length - at - 8)
            return false;
        memory[used .. used + length] = record[at + 8 .. at + 8 + length];
        used += length;
        at += 8 + length;
    }
    return false;
}

// Produces the ROM loader messages that calibrate a radio and start its firmware.
struct RadioLoader
{
    nothrow @nogc:

    uint board_id, chip_id, otp_result;

    bool start(const ref RadioFirmware firmware, const(ubyte)[] calibration, const(ubyte)[] board, const ref SwapSegment swap)
    {
        if (calibration.length != board_data_length || board.length != board_data_length || !firmware.image.length || !firmware.otp.length)
            return false;
        this = RadioLoader.init;
        _firmware = firmware;
        _calibration = calibration;
        _board = board;
        _swap = swap;
        return true;
    }

    bool finished() const
        => _stage == Stage.finished;

    // Returns the message length, or zero when the firmware has been started. reply is the expected response length.
    size_t next(ref ubyte[max_message] message, out size_t reply)
    {
        _message = message[];
        final switch (_stage)
        {
        case Stage.extended_address:
            return read(hi_board_ext_data, reply);

        case Stage.extended_config:
            return set(hi_board_ext_data_config, 1, Stage.board_address);

        case Stage.board_address:
            return read(hi_board_data, reply);

        case Stage.board_data:
            return copy(_address, _pass == 2 ? _board : _calibration, Stage.board_ready);

        case Stage.board_ready:
            return set(hi_board_data_initialized, 1, _pass == 1 ? Stage.extended_address : Stage.otp_open, _pass == 1);

        case Stage.otp_open:
            return stream(load_address, Stage.otp_data);

        case Stage.otp_data:
            return stream_data(_firmware.otp, Stage.otp_close);

        case Stage.otp_close:
            return stream(0, Stage.otp_run);

        case Stage.otp_run:
            reply = 4;
            return command(bmi_execute, load_address, _pass == 0 ? 0x8000 : 0x1_0000);

        case Stage.protocol:
            return set(hi_app_host_interest, 2, Stage.option_read);

        case Stage.option_read:
            return read(hi_option_flag, reply);

        case Stage.option_write:
            return set(hi_option_flag, _value | 1 << 9 | 2 << 12 | 1 << 3, Stage.byte_order);

        case Stage.byte_order:
            return set(hi_be, 0, Stage.swap_flags);

        case Stage.swap_flags:
            return set(hi_fw_swap, 0, Stage.device_id);

        case Stage.device_id:
            return set(hi_hci_uart_pwr_mgmt_params_ext, 0, Stage.extended_address);

        case Stage.code_swap:
            if (!_swap.descriptor)
            {
                _stage = Stage.image_open;
                return next(message, reply);
            }
            uint log2;
            while (_swap.capacity >> log2 > 1)
                ++log2;
            message[12 .. 12 + swap_info_length] = 0;
            put(12, _swap.length);
            put(16, 1);
            put(20, _swap.capacity);
            put(24, log2);
            put(28, _swap.address);
            _stage = Stage.image_open;
            command(bmi_write_memory, _swap.descriptor, swap_info_length);
            return 12 + swap_info_length;

        case Stage.image_open:
            return stream(load_address, Stage.image_data);

        case Stage.image_data:
            return stream_data(_firmware.image, Stage.image_close);

        case Stage.image_close:
            return stream(0, Stage.serial);

        case Stage.serial:
            return set(hi_serial_enable, 0, Stage.done);

        case Stage.done:
            put(0, bmi_done);
            _stage = Stage.finished;
            return 4;

        case Stage.finished:
            return 0;
        }
    }

    // Returns null when the reply is acceptable.
    string accept(const(ubyte)[] reply)
    {
        if (reply.length < 4)
            return "short ROM loader reply";
        _value = word(reply, 0);
        switch (_stage)
        {
        case Stage.extended_address:
            _stage = _value ? Stage.extended_config : Stage.board_address;
            return null;

        case Stage.board_address:
            if (!_value)
                return "no board data address";
            _address = _value;
            _stage = Stage.board_data;
            return null;

        case Stage.option_read:
            _stage = Stage.option_write;
            return null;

        case Stage.otp_run:
            if (_pass == 0)
            {
                board_id = _value >> 10 & 0x1f;
                chip_id = _value >> 15 & 3;
                if (_value & 0xff || !board_id)
                    return "calibration has no board id";
                _pass = 1;
                _stage = Stage.protocol;
                return null;
            }
            otp_result = _value;
            if (_value && !(_firmware.features & ignore_otp_result))
                return "calibration was rejected";
            _stage = Stage.code_swap;
            return null;

        default:
            return "unexpected ROM loader reply";
        }
    }

private:

    enum Stage : ubyte
    {
        extended_address, extended_config, board_address, board_data, board_ready,
        otp_open, otp_data, otp_close, otp_run,
        protocol, option_read, option_write, byte_order, swap_flags, device_id,
        code_swap, image_open, image_data, image_close, serial, done, finished,
    }

    enum uint bmi_done = 1, bmi_read_memory = 2, bmi_write_memory = 3, bmi_execute = 4, bmi_stream_start = 13, bmi_stream_data = 14;
    enum uint host_interest = 0x0040_0800, load_address = 0x1234;
    enum uint hi_app_host_interest = 0x00, hi_option_flag = 0x10, hi_serial_enable = 0x14, hi_be = 0x44, hi_board_data = 0x54,
        hi_board_data_initialized = 0x58, hi_board_ext_data = 0xac, hi_board_ext_data_config = 0xb0,
        hi_hci_uart_pwr_mgmt_params_ext = 0xbc, hi_fw_swap = 0x104;
    enum uint ignore_otp_result = 1 << 7;
    enum uint swap_info_length = 208;

    RadioFirmware _firmware;
    const(ubyte)[] _calibration, _board;
    SwapSegment _swap;
    ubyte[] _message;
    size_t _offset, _sent;
    uint _address, _value;
    Stage _stage;
    ubyte _pass;

    void put(size_t offset, uint value)
    {
        _message[offset .. offset + 4] = nativeToLittleEndian(value);
    }

    size_t command(uint id, uint first, uint second)
    {
        put(0, id);
        put(4, first);
        put(8, second);
        return 12;
    }

    size_t read(uint item, out size_t reply)
    {
        reply = 4;
        return command(bmi_read_memory, host_interest + item, 4);
    }

    size_t set(uint item, uint value, Stage following, bool next_pass = false)
    {
        put(12, value);
        _stage = following;
        _pass += next_pass;
        return command(bmi_write_memory, host_interest + item, 4) + 4;
    }

    size_t copy(uint address, const(ubyte)[] data, Stage following)
    {
        const length = chunk(data, 12, following);
        return command(bmi_write_memory, address + cast(uint)_sent, length) + length;
    }

    size_t stream(uint address, Stage following)
    {
        put(0, bmi_stream_start);
        put(4, address);
        _stage = following;
        return 8;
    }

    size_t stream_data(const(ubyte)[] data, Stage following)
    {
        const length = chunk(data, 8, following);
        put(0, bmi_stream_data);
        put(4, length);
        return 8 + length;
    }

    // Copies the next part of data after the header, padded with zeros to a whole word.
    uint chunk(const(ubyte)[] data, size_t header, Stage following)
    {
        const left = data.length - _offset;
        const length = left < max_message - header ? left : max_message - header;
        const padded = (length + 3) & ~size_t(3);
        _message[header .. header + length] = data[_offset .. _offset + length];
        _message[header + length .. header + padded] = 0;
        _sent = _offset;
        _offset += length;
        if (_offset == data.length)
        {
            _offset = 0;
            _stage = following;
        }
        return cast(uint)padded;
    }
}

private uint word(const(ubyte)[] data, size_t offset)
{
    ubyte[4] bytes = data[offset .. offset + 4];
    return littleEndianToNative!uint(bytes);
}

version (unittest)
{
    // Follows the loader's messages the way the radio ROM would.
    struct FakeRadio
    {
        nothrow @nogc:

        ubyte[4 * board_data_length] board;
        ubyte[1024] stream;
        uint[80] interest;
        uint[2] runs;
        ubyte[208] swap;
        size_t streamed, run_count, streams;
        uint seen_calibration, seen_board;
        bool started;

        size_t handle(const(ubyte)[] message, ref ubyte[4] reply)
        {
            assert(!started && message.length >= 4 && message.length % 4 == 0 && message.length <= max_message);
            switch (word(message, 0))
            {
            case 1:
                started = true;
                return 0;
            case 2:
                reply = nativeToLittleEndian(interest[(word(message, 4) - 0x0040_0800) / 4]);
                return 4;
            case 3:
                const address = word(message, 4), length = word(message, 8);
                assert(message.length == 12 + length);
                if (address == 0x0041_7ef0)
                    swap[] = message[12 .. $];
                else if (address >= 0x0040_0800 && address < 0x0040_0800 + interest.sizeof)
                {
                    assert(length == 4);
                    interest[(address - 0x0040_0800) / 4] = word(message, 12);
                }
                else
                    board[address - 0x0050_0000 .. address - 0x0050_0000 + length] = message[12 .. $];
                return 0;
            case 4:
                assert(word(message, 4) == 0x1234);
                runs[run_count] = word(message, 8);
                // The board data moves after the first run, so a stale address is caught.
                if (run_count++ == 0)
                {
                    seen_calibration = board[0];
                    interest[0x54 / 4] = 0x0050_0000 + 2 * board_data_length;
                    reply = nativeToLittleEndian(16u << 10);
                }
                else
                {
                    seen_board = board[2 * board_data_length];
                    reply = nativeToLittleEndian(0u);
                }
                return 4;
            case 13:
                if (word(message, 4))
                {
                    assert(word(message, 4) == 0x1234);
                    streamed = 0;
                    ++streams;
                }
                return 0;
            case 14:
                assert(message.length == 8 + word(message, 4));
                stream[streamed .. streamed + message.length - 8] = message[8 .. $];
                streamed += message.length - 8;
                return 0;
            default:
                assert(false);
            }
        }
    }
}

unittest
{
    static immutable ubyte[] file = [
        'Q', 'C', 'A', '-', 'A', 'T', 'H', '1', '0', 'K', 0, 'w',
        0, 0, 0, 0, 3, 0, 0, 0, '1', '.', '0', 0,
        2, 0, 0, 0, 3, 0, 0, 0, 0x08, 0x70, 0x03, 0,
        3, 0, 0, 0, 5, 0, 0, 0, 1, 2, 3, 4, 5, 0, 0, 0,
        4, 0, 0, 0, 4, 0, 0, 0, 9, 8, 7, 6,
        5, 0, 0, 0, 4, 0, 0, 0, 6, 0, 0, 0,
        6, 0, 0, 0, 4, 0, 0, 0, 4, 0, 0, 0,
        7, 0, 0, 0, 27, 0, 0, 0,
        0, 0, 0, 0x0a, 3, 0, 0, 0, 0xa, 0xb, 0xc,
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xf0, 0x7e, 0x41, 0,
    ];

    RadioFirmware firmware;
    assert(parse_firmware(file, firmware));
    assert(firmware.version_ == "1.0" && firmware.features == 0x3_7008);
    assert(firmware.wmi_interface == 6 && firmware.htt_interface == 4);
    assert(firmware.image.length == 5 && firmware.otp.length == 4 && firmware.swap.length == 27);
    RadioFirmware rejected;
    assert(!parse_firmware(file[0 .. 40], rejected) && !parse_firmware(file[1 .. $], rejected));

    ubyte[32] memory;
    SwapSegment segment;
    assert(unpack_swap(firmware.swap, memory[], 0x8000_0000, segment));
    assert(segment == SwapSegment(0x0041_7ef0, 0x8000_0000, 28, 3) && memory[0 .. 3] == firmware.swap[8 .. 11]);
    foreach (n; 0 .. firmware.swap.length)
        assert(!unpack_swap(firmware.swap[0 .. n], memory[], 0, segment));
    ubyte[27] oversized = firmware.swap;
    oversized[4] = 20;
    assert(!unpack_swap(oversized[], memory[], 0, segment));

    static __gshared ubyte[board_data_length] calibration = 0xca, board = 0xbd;
    static __gshared ubyte[601] image;
    foreach (i, ref b; image)
        b = cast(ubyte)(i * 7);
    firmware.image = image[];
    assert(unpack_swap(firmware.swap, memory[], 0x8000_0000, segment));

    static __gshared FakeRadio radio;
    radio.interest[0x54 / 4] = 0x0050_0000;
    radio.interest[0x10 / 4] = 0x4000_0000;
    RadioLoader loader;
    assert(!loader.start(firmware, calibration[0 .. $ - 1], board[], segment));
    assert(loader.start(firmware, calibration[], board[], segment));
    ubyte[max_message] message = 0xff;
    ubyte[4] reply;
    while (!loader.finished)
    {
        size_t expected;
        const length = loader.next(message, expected);
        assert(radio.handle(message[0 .. length], reply) == expected);
        assert(!expected || loader.accept(reply[]) is null);
    }
    assert(radio.started && loader.board_id == 16 && loader.chip_id == 0 && loader.otp_result == 0);
    assert(radio.runs == [0x8000, 0x1_0000] && radio.streams == 3);
    assert(radio.seen_calibration == 0xca && radio.seen_board == 0xbd);
    assert(radio.board[2 * board_data_length .. 3 * board_data_length] == board[]);
    assert(radio.streamed == 604 && radio.stream[0 .. 601] == image[] && radio.stream[601 .. 604] == [0, 0, 0]);
    assert(radio.interest[0] == 2 && radio.interest[0x10 / 4] == 0x4000_2208 && radio.interest[0x58 / 4] == 1);
    assert(word(radio.swap[], 0) == 3 && word(radio.swap[], 4) == 1 && word(radio.swap[], 8) == 28);
    assert(word(radio.swap[], 12) == 4 && word(radio.swap[], 16) == 0x8000_0000 && word(radio.swap[], 20) == 0);

    assert(loader.start(firmware, calibration[], board[], segment));
    radio = FakeRadio.init;
    size_t expected;
    loader.next(message, expected);
    assert(loader.accept(reply[0 .. 3]) !is null);
}
