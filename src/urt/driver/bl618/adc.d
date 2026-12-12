module urt.driver.bl618.adc;

version (BL618):

import core.bitop : popcnt;
import core.volatile : volatileLoad, volatileStore;

import urt.attribute : critical;
import urt.driver.adc;
import urt.driver.bl618.timer : mtime_freq_hz, mtime_read;
import urt.result : InternalResult, Result;

nothrow @nogc:


enum uint num_adc = 1;

Result adc_hw_open(ref Adc adc, ref const AdcConfig config)
{
    if (_open)
        return InternalResult.already_exists;

    enable_adc_clock();
    write(command, global_enable | soft_reset);
    wait_us(2);
    write(command, global_enable);
    clear_fifo();

    // The SDK runs an initial conversion after reset before setting the analog configuration.
    start_conversion(global_enable);
    wait_us(1_000);
    write(command, global_enable);

    configure_analog();
    clear_fifo();
    _gain = factory_gain();

    _open = true;
    adc.handle = &_open;
    adc.unit = config.unit;
    return Result.success;
}

Result adc_hw_input_open(ref Adc adc, ref AdcInput input, ref const AdcInputConfig config)
{
    if (config.channel >= channel_pins.length)
        return InternalResult.invalid_parameter;
    if (config.bit_width != 12 || !reference_mv(config.attenuation))
        return InternalResult.unsupported;

    uint bit = 1u << config.channel;
    if (_channels & bit)
        return InternalResult.already_exists;

    uint reg = pin_register(config.channel);
    _pin_before[config.channel] = read(reg) & ~gpio_interrupt_clear;
    // Analog function needs the digital input, output and pulls disabled.
    write(reg, gpio_analog | gpio_interrupt_mask | gpio_set_clear);
    _channels |= bit;

    input.channel = config.channel;
    input.attenuation = config.attenuation;
    input.bit_width = config.bit_width;
    input.calibration_source = _gain ? AdcCalibrationSource.factory_reference : AdcCalibrationSource.default_reference;
    return Result.success;
}

Result adc_hw_read_raw(ref Adc adc, ref const AdcInput input, out uint value)
{
    if (input.channel >= channel_pins.length || !(_channels & (1u << input.channel)))
        return InternalResult.invalid_parameter;

    uint cfg = read(config2) & ~reference_select;
    if (input.attenuation == AdcAttenuation.db0)
        cfg |= reference_select;
    write(config2, cfg);
    clear_fifo();

    uint cmd = global_enable | negative_ground | mic2_differential | (23u << 3) | (uint(input.channel) << 8);
    start_conversion(cmd);
    scope (exit) write(command, cmd);

    ulong started = mtime_read();
    while (!(read(fifo_config) & fifo_count_mask))
    {
        if (mtime_read() - started >= ticks_for_us(1_000))
            return InternalResult.timeout;
    }

    uint sample = read(fifo_sample);
    if (((sample >> 21) & 0x1F) != input.channel)
        return InternalResult.failed;
    value = (sample & 0xFFFF) >> 4;
    return Result.success;
}

Result adc_hw_raw_to_mv(ref const AdcInput input, uint raw, out uint millivolts)
{
    uint reference = reference_mv(input.attenuation);
    if (raw > 4095 || input.bit_width != 12 || !reference)
        return InternalResult.invalid_parameter;

    millivolts = millivolts_from_raw(raw, reference, _gain);
    return Result.success;
}

bool adc_hw_can_read_critical(ref const Adc adc)
    => false;

@critical Result adc_hw_read_critical(ref Adc adc, ref const AdcInput input, out uint value)
    => InternalResult.unsupported;

void adc_hw_input_close(ref AdcInput input)
{
    if (input.channel < channel_pins.length)
        release_pin(input.channel);
}

void adc_hw_close(ref Adc adc)
{
    foreach (channel; 0 .. channel_pins.length)
        release_pin(cast(ubyte)channel);

    write(command, 0);
    clear_fifo();
    restore_adc_clock();
    _open = false;
}


private:

enum uint command = 0x2000_F90C;
enum uint config1 = 0x2000_F910;
enum uint config2 = 0x2000_F914;
enum uint saturation = 0x2000_F92C;
enum uint calibration = 0x2000_F938;
enum uint global_enable = 1u << 0;
enum uint conversion_start = 1u << 1;
enum uint soft_reset = 1u << 2;
enum uint negative_ground = 1u << 13;
enum uint mic2_differential = 1u << 19;
enum uint reference_select = 1u << 3;
enum uint fifo_config = 0x2000_2000;
enum uint fifo_sample = 0x2000_2004;
enum uint fifo_clear = 1u << 1;
enum uint fifo_status_clear = 7u << 8;
enum uint fifo_interrupt_mask = 7u << 12;
enum uint fifo_count_mask = 0x3Fu << 16;

// BL618 integration: ADC clock, analog pad routing and factory trim.
enum uint adc_clock = 0x2000_0110;
enum uint clock_gates = 0x2000_0584;
enum uint adc_dac_gate = 1u << 2;
enum uint adc_clock_enable = 1u << 8;
enum uint adc_clock_xclk = 1u << 7;
enum uint adc_clock_fields = adc_clock_enable | adc_clock_xclk | 0x3F;
enum uint gpio_config = 0x2000_08C4;
enum uint gpio_analog = 10u << 8;
enum uint gpio_interrupt_clear = 1u << 20;
enum uint gpio_interrupt_mask = 1u << 22;
enum uint gpio_set_clear = 1u << 30;
enum uint efuse_control = 0x2005_6800;
enum uint efuse_adc_trim = 0x2005_60F0;
enum uint efuse_loaded = 1u << 1;
enum uint efuse_busy = 1u << 2;

immutable ubyte[12] channel_pins = [20, 19, 2, 3, 14, 13, 12, 10, 1, 0, 27, 28];

__gshared bool _open;
__gshared uint _channels;
__gshared uint _clock_before;
__gshared uint[channel_pins.length] _pin_before;
__gshared uint _gain;

uint read(uint reg)
    => volatileLoad(cast(uint*)reg);

void write(uint reg, uint value)
{
    volatileStore(cast(uint*)reg, value);
}

void wait_us(uint duration)
{
    const ticks = ticks_for_us(duration);
    ulong started = mtime_read();
    while (mtime_read() - started < ticks) {}
}

pragma(inline, true)
ulong ticks_for_us(uint duration)
{
    enum timer_units = 1_000_000;
    static if (mtime_freq_hz % timer_units == 0)
        return ulong(duration) * (mtime_freq_hz / timer_units);
    else
        return (ulong(duration) * mtime_freq_hz + timer_units - 1) / timer_units;
}

void clear_fifo()
{
    write(fifo_config, fifo_interrupt_mask | fifo_status_clear | fifo_clear);
    write(fifo_config, fifo_interrupt_mask);
}

void start_conversion(uint cmd)
{
    write(command, cmd);
    wait_us(100);
    write(command, cmd | conversion_start);
}

void enable_adc_clock()
{
    _clock_before = read(adc_clock);
    write(clock_gates, read(clock_gates) | adc_dac_gate);
    write(adc_clock, _clock_before & ~adc_clock_enable);
    const clock = (_clock_before & ~adc_clock_fields) | adc_clock_xclk | 1;
    write(adc_clock, clock);
    write(adc_clock, clock | adc_clock_enable);
}

void restore_adc_clock()
{
    write(adc_clock, (read(adc_clock) & ~adc_clock_fields) | (_clock_before & adc_clock_fields));
    // The bus gate is shared with DAC.
}

void configure_analog()
{
    write(config1, 2u << 29 | 1u << 27 | 5u << 18); // 1.82 V, 1.1 V, /20, 12-bit one-shot
    wait_us(2);
    write(config2, 2u << 28 | 1u << 25 | 1u << 22 | 2u << 15 | 1u << 13 | 8u << 9 | 1u << 7);
    write(command, global_enable | negative_ground | mic2_differential);
    write(calibration, read(calibration) & ~0xFFFFu);
    write(saturation, read(saturation) | (3u << 8));
}

uint pin_register(ubyte channel)
    => gpio_config + channel_pins[channel] * uint.sizeof;

void release_pin(ubyte channel)
{
    uint bit = 1u << channel;
    if (_channels & bit)
    {
        write(pin_register(channel), _pin_before[channel]);
        _channels &= ~bit;
    }
}

// BL618 selects the ADC reference directly: db0 requests 2 V and db12 3.2 V.
uint reference_mv(AdcAttenuation attenuation)
{
    if (attenuation == AdcAttenuation.db0)
        return 2_000;
    if (attenuation == AdcAttenuation.db12)
        return 3_200;
    return 0;
}

uint factory_gain()
{
    // A missing or busy ROM-loaded eFuse shadow falls back to nominal gain.
    if ((read(efuse_control) & (efuse_loaded | efuse_busy)) != efuse_loaded)
        return 0;
    return trim_gain(read(efuse_adc_trim));
}

uint trim_gain(uint word)
{
    uint trim = (word >> 14) & 0xFFF;
    if (!(word & (1u << 27)) || ((popcnt(trim) & 1) != ((word >> 26) & 1)))
        return 0;

    int signed_trim = cast(int)(trim << 20) >> 20;
    return cast(uint)(2048 - signed_trim);
}

uint millivolts_from_raw(uint raw, uint reference, uint gain)
{
    if (gain)
    {
        raw = (raw * 2048) / gain;
        if (raw > 4095)
            raw = 4095;
    }
    return raw * reference / 4096;
}


unittest
{
    enum uint valid = 1u << 27;
    enum uint odd = 1u << 26;
    assert(trim_gain(0) == 0);
    assert(trim_gain(valid | 1024u << 14) == 0);
    assert(trim_gain(valid | odd | 1024u << 14) == 1024);
    assert(trim_gain(valid | odd | 0x800u << 14) == 4096);
    assert(millivolts_from_raw(1024, 3200, 0) == 800);
    assert(millivolts_from_raw(1024, 3200, 1024) == 1600);
    assert(millivolts_from_raw(4095, 3200, 1024) == 3199);
}
