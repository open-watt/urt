// A port is block * 4 + channel. The channels of a block share its counter,
// so they must agree on period and clock.
module urt.driver.bl_common.pwm;

import core.volatile : volatileLoad, volatileStore;

import urt.driver.bl_common.gpio : gpio_release, gpio_set_function, num_gpio;
import urt.driver.gpio : GpioLine;
import urt.driver.pwm : PwmConfig;
import urt.result : InternalResult, Result;

nothrow @nogc:

enum uint num_hw_pwm = block_count * 4;

bool pwm_hw_reaches(uint port, GpioLine line) pure
{
    version (BL618) immutable channel = line.line % 4;
    else immutable channel = line.line % 8 / 2;
    return port < num_hw_pwm && line.chip == 0 && line.line < num_gpio && channel == port % 4;
}

bool pwm_hw_shares(uint a, uint b)
    => a / 4 == b / 4;

Result pwm_hw_open(uint port, ref const PwmConfig config)
{
    ushort div;
    if (!pwm_hw_reaches(port, config.output) || config.period > 0xFFFF || !clock_divider(pwm_clock_hz(), config.frequency, config.period, div))
        return InternalResult.invalid_parameter;

    version (BL618)
    {
        // GPIO16 and GPIO17 can belong to the always-on 32 kHz crystal pads.
        immutable pin = config.output.line;
        if ((pin == 16 || pin == 17) && (read(hbn_pad_ctrl0) & (1u << (20 + pin - 16))))
            return InternalResult.unsupported;
    }

    Block* b = &_blocks[port / 4];
    immutable uint base = block_base(port);
    if (b.users && (b.period != config.period || b.div != div))
        return InternalResult.failed;

    if (!b.users)
    {
        write(cgen_cfg1, read(cgen_cfg1) | cgen_pwm);
        if (!stop(base))
            return InternalResult.failed;
        version (BL618)
            write(pwm_cfg0, read(pwm_cfg0) & ~pwm_differential_mux);
        write(base + config0, (read(base + config0) & ~(clk_sel_mask | 0xFFFF)) | clk_sel_xclk | div);
        write(base + period_reg, config.period);
        b.period = cast(ushort)config.period;
        b.div = div;
    }
    ++b.users;

    immutable uint ch = port % 4;
    version (BL618) enum bool negative = false;
    else immutable bool negative = config.output.line & 1;
    _pins[port] = cast(ubyte)config.output.line;
    set_threshold(base, ch, config.initial_duty);
    uint c1 = read(base + config1) & ~(0xFu << ch * 4 | 3u << (16 + ch * 2));
    if (negative)
        c1 |= enable_n << ch * 4 | (config.inverted ? polarity_n : 0) << ch * 2;
    else
        c1 |= enable_p << ch * 4 | (config.inverted ? 0 : polarity_p) << ch * 2;
    write(base + config1, c1);
    if (b.users == 1 && !start(base))
    {
        write(base + config1, read(base + config1) & ~enables(ch));
        --b.users;
        return InternalResult.failed;
    }
    gpio_set_function(config.output.line, function_pwm0 + port / 4);
    return Result.success;
}

Result pwm_hw_set_duty(uint port, uint duty)
{
    set_threshold(block_base(port), port % 4, duty);
    return Result.success;
}

void pwm_hw_close(uint port)
{
    immutable uint base = block_base(port);
    immutable uint ch = port % 4;
    set_threshold(base, ch, 0);
    write(base + config1, read(base + config1) & ~enables(ch));
    gpio_release(_pins[port]);
    if (--_blocks[port / 4].users == 0)
        stop(base);
}

private:

version (BL618) enum uint block_count = 1;
else enum uint block_count = 2;

enum uint cgen_cfg1 = 0x2000_0584;
enum uint cgen_pwm = 1 << 20;

// The BL618 mux sends GPIO n to positive channel n % 4 in single-ended mode.
enum uint pwm_cfg0 = 0x2000_01C0;
enum uint pwm_differential_mux = 1 << 0;
enum uint hbn_pad_ctrl0 = 0x2000_F038;

enum uint pwm_base = 0x2000_A440;
enum uint block_stride = 0x40;
enum uint config0    = 0x00;
enum uint config1    = 0x04;
enum uint period_reg = 0x08;
enum uint thresholds = 0x10;

enum uint stop_en = 1 << 27;
enum uint stop_status = 1 << 29;
enum uint clk_sel_mask = 3u << 30;
enum uint clk_sel_xclk = 0;
enum uint enable_p = 1 << 0;
enum uint enable_n = 1 << 2;
enum uint polarity_p = 1 << 16;
enum uint polarity_n = 1 << 17;
enum uint function_pwm0 = 16;

struct Block
{
    ushort period;
    ushort div;
    ubyte users;
}

__gshared Block[block_count] _blocks;
__gshared ubyte[num_hw_pwm] _pins;

uint block_base(uint port)
    => pwm_base + port / 4 * block_stride;

uint enables(uint ch) pure
    => (enable_p | enable_n) << ch * 4;

uint read(uint reg)
    => volatileLoad(cast(uint*)reg);

void write(uint reg, uint value)
{
    volatileStore(cast(uint*)reg, value);
}

// the block acknowledges within a few of its clocks; one that never does is left for software PWM
enum uint ack_polls = 100_000;

bool stop(uint base)
{
    write(base + config0, read(base + config0) | stop_en);
    foreach (i; 0 .. ack_polls)
        if (read(base + config0) & stop_status)
            return true;
    return false;
}

bool start(uint base)
{
    write(base + config0, read(base + config0) & ~stop_en);
    foreach (i; 0 .. ack_polls)
        if (!(read(base + config0) & stop_status))
            return true;
    return false;
}

// active while the counter lies between the low and high thresholds
void set_threshold(uint base, uint ch, uint duty)
{
    write(base + thresholds + ch * 4, duty << 16);
}

// XCLK over frequency * period, as a whole divider of 1 to 65535
bool clock_divider(uint source_hz, uint frequency, uint period, out ushort div) pure
{
    immutable ulong divisor = ulong(frequency) * period;
    if (!divisor)
        return false;
    immutable ulong divider = source_hz / divisor;
    if (divider < 1 || divider > 0xFFFF)
        return false;
    div = cast(ushort)divider;
    return true;
}

uint pwm_clock_hz()
{
    version (BL618)
        return bl618_xclk_hz(read(0x2000_F030), read(0x2000_F10C));
    else
    {
        import urt.driver.bl808.clock : xclk_hz;
        return xclk_hz;
    }
}

version (BL618)
uint bl618_xclk_hz(uint hbn_glb, uint hbn_rsv3) pure
{
    if (!(hbn_glb & 1))
        return 32_000_000;
    // Match the SDK's 40 MHz fallback when ROM has not marked the crystal type valid.
    if ((hbn_rsv3 & 0xF0) != 0x80)
        return 40_000_000;
    static immutable uint[7] crystals = [0, 24_000_000, 32_000_000, 38_400_000, 40_000_000, 26_000_000, 32_000_000];
    immutable type = hbn_rsv3 & 0xF;
    return type < crystals.length ? crystals[type] : 0;
}

unittest
{
    version (BL618)
    {
        assert(num_hw_pwm == 4);
        assert(pwm_hw_reaches(1, GpioLine(0, 21)) && !pwm_hw_reaches(2, GpioLine(0, 21)));
        assert(pwm_hw_reaches(2, GpioLine(0, 34)) && !pwm_hw_reaches(3, GpioLine(0, 35)));
        assert(!pwm_hw_reaches(4, GpioLine(0, 8)));
        assert(bl618_xclk_hz(0, 0x84) == 32_000_000);
        assert(bl618_xclk_hz(1, 0x84) == 40_000_000);
        assert(bl618_xclk_hz(1, 0x83) == 38_400_000);
        assert(bl618_xclk_hz(1, 0) == 40_000_000);
    }
    else
    {
        assert(pwm_hw_reaches(0, GpioLine(0, 8)) && pwm_hw_reaches(4, GpioLine(0, 8)), "GPIO8 is channel 0 of either block");
        assert(pwm_hw_reaches(3, GpioLine(0, 31)) && !pwm_hw_reaches(2, GpioLine(0, 31)), "GPIO31 is channel 3");
    }
    assert(pwm_hw_shares(0, 3) && !pwm_hw_shares(3, 4));
    assert((~enables(2) & (enables(0) | enables(1) | enables(3))) == (enables(0) | enables(1) | enables(3)), "closing a channel keeps the others enabled");

    ushort div;
    assert(clock_divider(40_000_000, 4_000, 256, div) && div == 39);
    assert(clock_divider(32_000_000, 4_000, 256, div) && div == 31);
    assert(!clock_divider(40_000_000, 1, 256, div));
    assert(!clock_divider(40_000_000, 1_000_000, 256, div));
}
