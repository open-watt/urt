// CH32 GPIO, the STM32F1 port layout: four config bits per pin, pull direction from the output
// latch. Pins are numbered port * 16 + pin, so PA9 = 9 and PE3 = 67.
module urt.driver.ch32.gpio;

import urt.driver.ch32 : clock_enable, rcc_apb2pcenr;
import urt.driver.gpio : DriveMode, Pull;

import core.volatile;

@nogc nothrow:

enum uint num_gpio = 5 * 16;        // PA..PE

enum bool has_pull_up = true;
enum bool has_pull_down = true;
enum bool has_open_drain = true;
enum bool has_pin_function_muxing = true;
enum bool has_gpio_sampler = false;

uint gpio_count()
    => num_gpio;

void gpio_output_init(uint pin, bool initial = false, DriveMode mode = DriveMode.push_pull)
{
    port_open(pin);
    gpio_output_set(pin, initial);
    set_config(pin, (mode == DriveMode.open_drain ? cnf_open_drain : 0) | mode_out_50mhz);
}

void gpio_input_init(uint pin, Pull pull = Pull.none)
{
    port_open(pin);
    gpio_set_pull(pin, pull);
}

void gpio_output_set(uint pin, bool value)
{
    volatileStore(reg(pin, bshr), 1u << ((pin & 15) + (value ? 0 : 16)));
}

void gpio_output_toggle(uint pin)
{
    gpio_output_set(pin, !(volatileLoad(reg(pin, outdr)) & (1u << (pin & 15))));
}

bool gpio_input_read(uint pin)
    => (volatileLoad(reg(pin, indr)) & (1u << (pin & 15))) != 0;

void gpio_set_pull(uint pin, Pull pull)
{
    if (pull == Pull.none)
    {
        set_config(pin, cnf_input_floating);
        return;
    }
    gpio_output_set(pin, pull == Pull.up);
    set_config(pin, cnf_input_pull);
}

void gpio_release(uint pin)
{
    set_config(pin, 0);
}

// Peripheral routing is by AFIO remap, which this driver does not drive yet: function_id must be 0,
// the pin's default function. A peripheral input reads the pin as a plain input.
void gpio_set_function(uint pin, uint function_id, Pull pull = Pull.none, DriveMode mode = DriveMode.push_pull)
{
    assert(function_id == 0, "ch32 gpio: AFIO remap is not supported");
    port_open(pin);
    set_config(pin, cnf_alternate | (mode == DriveMode.open_drain ? cnf_open_drain : 0) | mode_out_50mhz);
}


private:

enum size_t gpio_base = 0x4001_0800;

enum uint cfglr = 0x00;
enum uint cfghr = 0x04;
enum uint indr  = 0x08;
enum uint outdr = 0x0C;
enum uint bshr  = 0x10;

enum uint mode_out_50mhz     = 0b0011;
enum uint cnf_input_floating = 0b0100;
enum uint cnf_input_pull     = 0b1000;
enum uint cnf_open_drain     = 0b0100;
enum uint cnf_alternate      = 0b1000;

uint* reg(uint pin, uint offset)
{
    assert(pin < num_gpio, "ch32 gpio: pin out of range");
    return cast(uint*)(gpio_base + pin / 16 * 0x400 + offset);
}

void port_open(uint pin)
{
    clock_enable(rcc_apb2pcenr, 2 + pin / 16);
}

void set_config(uint pin, uint config)
{
    uint* r = reg(pin, (pin & 15) < 8 ? cfglr : cfghr);
    immutable shift = (pin & 7) * 4;
    volatileStore(r, (volatileLoad(r) & ~(0xFu << shift)) | (config << shift));
}
