// OpenWatt ESP-IDF shim -- the single C bridge between D and ESP-IDF.
// Wraps FreeRTOS macros, UART HAL inlines, and anything else that
// needs C headers or static-inline access.

#include "freertos/FreeRTOS.h"
#include "freertos/queue.h"
#include "freertos/semphr.h"
#include "freertos/task.h"
#if configTASK_NOTIFICATION_ARRAY_ENTRIES < 2
#error "uRT fibres need CONFIG_FREERTOS_TASK_NOTIFICATION_ARRAY_ENTRIES >= 2. Regenerate sdkconfig."
#endif
#include "driver/uart.h"
#include "driver/ledc.h"
#include "esp_random.h"
#include "esp_timer.h"
#include "esp_rom_serial_output.h"
#include "soc/soc_caps.h"
#include <stdbool.h>
#include <stdatomic.h>
#include <string.h>
#include <sys/types.h>
#include <reent.h>
#ifdef OW_USE_LWIP
#include "lwip/netdb.h"
#endif

// ESP32-C3 ROM exports uart_tx_one_char but not esp_rom_uart_putc.
// Provide the missing symbol so the D object links.
#if defined(CONFIG_IDF_TARGET_ESP32C3) && !defined(esp_rom_uart_putc)
void esp_rom_uart_putc(char c) { esp_rom_output_tx_one_char(c); }
#endif

// IDF's xTaskCreate is a static inline, and the affinity constant it passes is
// 0x7FFFFFFF on IDF's kernel but -1 on the SMP one, so D cannot spell it.

BaseType_t urt_task_create(TaskFunction_t code, const char *name, uint32_t stack_depth, void *params, UBaseType_t priority, TaskHandle_t *task)
{
    return xTaskCreate(code, name, stack_depth, params, priority, task);
}

extern void urt_oneshot_timer_fired(void);
static esp_timer_handle_t oneshot_timer;

static void oneshot_timer_dispatch(void *unused)
{
    (void)unused;
    urt_oneshot_timer_fired();
}

bool urt_oneshot_timer_create(void)
{
    const esp_timer_create_args_t args = {
        .callback = oneshot_timer_dispatch,
        .dispatch_method = ESP_TIMER_TASK,
        .name = "urt-oneshots",
    };
    return esp_timer_create(&args, &oneshot_timer) == ESP_OK;
}

void urt_oneshot_timer_arm(uint64_t deadline)
{
    esp_err_t result = esp_timer_stop(oneshot_timer);
    if (result != ESP_ERR_INVALID_STATE)
        ESP_ERROR_CHECK(result);
    if (deadline == UINT64_MAX)
        return;

    const uint64_t now = esp_timer_get_time();
    const uint64_t target = deadline > INT64_MAX ? INT64_MAX : deadline;
    ESP_ERROR_CHECK(esp_timer_start_once(oneshot_timer, target > now ? target - now : 1));
}

// -- errno accessor (picolibc uses _Thread_local errno, incompatible with emulated-TLS) --

#include <errno.h>

int *urt_errno_location(void)
{
    return &errno;
}

// IDF's no-VFS syscall adapter also dispatches high file descriptors to lwIP.
// Internal-IP builds wrap those entry points so ordinary C stdio stays on the
// console without retaining the socket adapter and, through it, the full stack.
extern ssize_t _write_r_console(struct _reent *r, int fd, const void *data, size_t size);
extern ssize_t _read_r_console(struct _reent *r, int fd, void *data, size_t size);

extern ssize_t __real__write_r(struct _reent *r, int fd, const void *data, size_t size);
extern ssize_t __real__read_r(struct _reent *r, int fd, void *data, size_t size);
extern int __real__close_r(struct _reent *r, int fd);
extern int __real__fcntl_r(struct _reent *r, int fd, int cmd, int arg);

// Only the three standard streams belong to the console; every other descriptor
// is a VFS file and must reach it, or the filesystem has no read or write.
#define OW_IS_CONSOLE_FD(fd) ((fd) >= 0 && (fd) <= 2)

static bool urt_usj_stdio_put(const void *data, size_t size);

ssize_t __wrap__write_r(struct _reent *r, int fd, const void *data, size_t size)
{
    if (OW_IS_CONSOLE_FD(fd))
        return urt_usj_stdio_put(data, size) ? (ssize_t)size : _write_r_console(r, fd, data, size);
    return __real__write_r(r, fd, data, size);
}

ssize_t __wrap__read_r(struct _reent *r, int fd, void *data, size_t size)
{
    if (OW_IS_CONSOLE_FD(fd))
        return _read_r_console(r, fd, data, size);
    return __real__read_r(r, fd, data, size);
}

int __wrap__close_r(struct _reent *r, int fd)
{
    if (OW_IS_CONSOLE_FD(fd))
    {
        __errno_r(r) = ENOSYS;
        return -1;
    }
    return __real__close_r(r, fd);
}

int __wrap__fcntl_r(struct _reent *r, int fd, int cmd, int arg)
{
    if (OW_IS_CONSOLE_FD(fd))
    {
        __errno_r(r) = ENOSYS;
        return -1;
    }
    return __real__fcntl_r(r, fd, cmd, arg);
}

// -- WFI shim --
// Single-instruction inline asm; bound from D as urt_irq_wait. The
// surrounding portENTER_CRITICAL pair is handled D-side via direct
// vPortEnterCritical/vPortExitCritical bindings -- no C wrapper needed.

void urt_irq_wait(void)
{
#if CONFIG_IDF_TARGET_ARCH_XTENSA
    __asm__ volatile("waiti 0");
#elif CONFIG_IDF_TARGET_ARCH_RISCV
    __asm__ volatile("wfi");
#endif
}

// -- GPIO wrappers (software GPIO; peripheral function routing goes
//    through ESP-IDF's signal matrix on a per-peripheral basis, not
//    through this module).

#include "driver/gpio.h"
#include "hal/gpio_caps.h"
#include "hal/gpio_ll.h"
#include "esp_attr.h"
#include "esp_intr_alloc.h"
#include "soc/gpio_num.h"
#include "soc/gpio_struct.h"
#include "soc/interrupts.h"
#include <stdint.h>

// pull: 0=none, 1=up, 2=down (matches D Pull enum encoding)
static gpio_pull_mode_t urt_pull_to_idf(int pull)
{
    return (pull == 1) ? GPIO_PULLUP_ONLY :
           (pull == 2) ? GPIO_PULLDOWN_ONLY : GPIO_FLOATING;
}

void urt_gpio_output_init(int pin, int initial)
{
    gpio_reset_pin((gpio_num_t)pin);
    gpio_set_direction((gpio_num_t)pin, GPIO_MODE_OUTPUT);
    gpio_set_level((gpio_num_t)pin, initial);
}

void urt_gpio_input_init(int pin, int pull)
{
    gpio_reset_pin((gpio_num_t)pin);
    gpio_set_direction((gpio_num_t)pin, GPIO_MODE_INPUT);
    gpio_set_pull_mode((gpio_num_t)pin, urt_pull_to_idf(pull));
}

void IRAM_ATTR urt_gpio_output_set(int pin, int value)
{
    // gpio_set_level can log through flash on invalid pins while the cache is off.
    if (GPIO_IS_VALID_OUTPUT_GPIO(pin))
        gpio_ll_set_level(&GPIO, pin, value);
}

int urt_gpio_input_read(int pin)
{
    return gpio_get_level((gpio_num_t)pin);
}

void urt_gpio_set_pull(int pin, int pull)
{
    gpio_set_pull_mode((gpio_num_t)pin, urt_pull_to_idf(pull));
}

void urt_gpio_release(int pin)
{
    gpio_reset_pin((gpio_num_t)pin);
}

uint32_t urt_gpio_count(void)
{
    return SOC_GPIO_PIN_COUNT;
}

int urt_pwm_open(unsigned port, unsigned pin, unsigned frequency, unsigned resolution, unsigned initial_duty, bool inverted)
{
    if (port >= LEDC_TIMER_MAX || port >= LEDC_CHANNEL_MAX)
        return -1;

    ledc_timer_config_t timer = {
        .speed_mode = LEDC_LOW_SPEED_MODE,
        .duty_resolution = (ledc_timer_bit_t)resolution,
        .timer_num = (ledc_timer_t)port,
        .freq_hz = frequency,
        .clk_cfg = LEDC_AUTO_CLK,
    };
    ledc_channel_config_t channel = {
        .gpio_num = pin,
        .speed_mode = LEDC_LOW_SPEED_MODE,
        .channel = (ledc_channel_t)port,
        .intr_type = LEDC_INTR_DISABLE,
        .timer_sel = (ledc_timer_t)port,
        .duty = initial_duty,
        .hpoint = 0,
        .flags = { .output_invert = inverted },
    };
    if (ledc_timer_config(&timer) != ESP_OK)
        return -1;
    return ledc_channel_config(&channel) == ESP_OK ? 0 : -1;
}

int urt_pwm_set_duty(unsigned port, unsigned duty)
{
    if (port >= LEDC_CHANNEL_MAX || ledc_set_duty(LEDC_LOW_SPEED_MODE, (ledc_channel_t)port, duty) != ESP_OK)
        return -1;
    return ledc_update_duty(LEDC_LOW_SPEED_MODE, (ledc_channel_t)port) == ESP_OK ? 0 : -1;
}

void urt_pwm_close(unsigned port)
{
    if (port < LEDC_CHANNEL_MAX)
        ledc_stop(LEDC_LOW_SPEED_MODE, (ledc_channel_t)port, 0);
}

// -- Counter wrappers --

#include "driver/gptimer.h"

#if SOC_GPTIMER_SUPPORTED

#if !CONFIG_GPTIMER_CTRL_FUNC_IN_IRAM || !CONFIG_GPTIMER_ISR_CACHE_SAFE
#error "counter alarms rearm from interrupt context; enable CONFIG_GPTIMER_CTRL_FUNC_IN_IRAM and CONFIG_GPTIMER_ISR_CACHE_SAFE"
#endif

#define OW_COUNTERS 4

typedef struct {
    bool (*callback)(unsigned port);
    gptimer_handle_t timer;
    gptimer_alarm_config_t alarm;
    portMUX_TYPE lock;
    unsigned port;
    bool started;
    bool enabled;
    bool open;
} urt_counter_t;

static urt_counter_t counters[OW_COUNTERS] = {
    { .lock = portMUX_INITIALIZER_UNLOCKED },
    { .lock = portMUX_INITIALIZER_UNLOCKED },
    { .lock = portMUX_INITIALIZER_UNLOCKED },
    { .lock = portMUX_INITIALIZER_UNLOCKED },
};

static bool IRAM_ATTR counter_alarm(gptimer_handle_t timer, const gptimer_alarm_event_data_t *event, void *context)
{
    (void)timer;
    (void)event;
    urt_counter_t *counter = context;
    bool (*callback)(unsigned);
    portENTER_CRITICAL_ISR(&counter->lock);
    callback = counter->callback;
    portEXIT_CRITICAL_ISR(&counter->lock);
    return callback ? callback(counter->port) : false;
}

void urt_counter_close(unsigned port);

static uint32_t counter_result(esp_err_t result)
{
    switch (result) {
    case ESP_OK: return 0;
    case ESP_ERR_INVALID_ARG: return EINVAL;
    case ESP_ERR_NO_MEM: return ENOMEM;
    case ESP_ERR_NOT_SUPPORTED: return ENOTSUP;
    case ESP_ERR_NOT_FOUND: return EEXIST;
    default: return EIO;
    }
}

uint32_t urt_counter_open(unsigned port, unsigned resolution_hz)
{
    if (port >= OW_COUNTERS || !resolution_hz)
        return EINVAL;
    urt_counter_t *counter = &counters[port];
    if (counter->open)
        return EEXIST;

    gptimer_config_t config = {
        .clk_src = GPTIMER_CLK_SRC_DEFAULT,
        .direction = GPTIMER_COUNT_UP,
        .resolution_hz = resolution_hz,
    };
    gptimer_event_callbacks_t callbacks = {
        .on_alarm = counter_alarm,
    };
    counter->port = port;
    counter->open = true;
    esp_err_t result = gptimer_new_timer(&config, &counter->timer);
    if (result != ESP_OK)
        goto failed;
    result = gptimer_register_event_callbacks(counter->timer, &callbacks, counter);
    if (result != ESP_OK)
        goto failed;
    result = gptimer_enable(counter->timer);
    if (result != ESP_OK)
        goto failed;
    counter->enabled = true;
    return 0;

failed:
    urt_counter_close(port);
    return counter_result(result);
}

uint32_t urt_counter_arm(unsigned port, uint64_t ticks, bool periodic)
{
    if (port >= OW_COUNTERS || !ticks)
        return EINVAL;
    urt_counter_t *counter = &counters[port];
    if (!counter->open)
        return EINVAL;

    portENTER_CRITICAL(&counter->lock);
    counter->alarm = (gptimer_alarm_config_t) {
        .alarm_count = ticks,
        .reload_count = 0,
        .flags.auto_reload_on_alarm = periodic,
    };
    gptimer_set_raw_count(counter->timer, 0);
    esp_err_t result = gptimer_set_alarm_action(counter->timer, &counter->alarm);
    portEXIT_CRITICAL(&counter->lock);
    if (result != ESP_OK)
        return counter_result(result);
    if (!counter->started) {
        result = gptimer_start(counter->timer);
        if (result != ESP_OK)
            return counter_result(result);
        counter->started = true;
    }
    return 0;
}

void IRAM_ATTR urt_counter_reload(unsigned port)
{
    if (port >= OW_COUNTERS)
        return;
    urt_counter_t *counter = &counters[port];
    portENTER_CRITICAL_SAFE(&counter->lock);
    if (counter->started) {
        gptimer_set_raw_count(counter->timer, 0);
        gptimer_set_alarm_action(counter->timer, &counter->alarm);
    }
    portEXIT_CRITICAL_SAFE(&counter->lock);
}

void IRAM_ATTR urt_counter_rearm(unsigned port, uint64_t ticks)
{
    if (port >= OW_COUNTERS || !ticks)
        return;
    urt_counter_t *counter = &counters[port];
    portENTER_CRITICAL_SAFE(&counter->lock);
    if (counter->started) {
        counter->alarm.alarm_count = ticks;
        gptimer_set_raw_count(counter->timer, 0);
        gptimer_set_alarm_action(counter->timer, &counter->alarm);
    }
    portEXIT_CRITICAL_SAFE(&counter->lock);
}

uint64_t IRAM_ATTR urt_counter_read(unsigned port)
{
    uint64_t value = 0;
    if (port < OW_COUNTERS && counters[port].open)
        gptimer_get_raw_count(counters[port].timer, &value);
    return value;
}

void urt_counter_set_callback(unsigned port, bool (*callback)(unsigned port))
{
    if (port >= OW_COUNTERS)
        return;
    urt_counter_t *counter = &counters[port];
    portENTER_CRITICAL(&counter->lock);
    counter->callback = callback;
    portEXIT_CRITICAL(&counter->lock);
}

void urt_counter_close(unsigned port)
{
    if (port >= OW_COUNTERS)
        return;
    urt_counter_t *counter = &counters[port];
    if (counter->timer) {
        if (counter->started)
            gptimer_stop(counter->timer);
        if (counter->enabled)
            gptimer_disable(counter->timer);
        gptimer_del_timer(counter->timer);
    }
    portENTER_CRITICAL(&counter->lock);
    counter->callback = NULL;
    counter->timer = NULL;
    counter->alarm = (gptimer_alarm_config_t) { 0 };
    counter->started = false;
    counter->enabled = false;
    counter->open = false;
    portEXIT_CRITICAL(&counter->lock);
}

#else

uint32_t urt_counter_open(unsigned port, unsigned resolution_hz)
{
    (void)resolution_hz;
    return ENOTSUP;
}

uint32_t urt_counter_arm(unsigned port, uint64_t ticks, bool periodic)
{
    (void)port;
    (void)ticks;
    (void)periodic;
    return ENOTSUP;
}

void urt_counter_reload(unsigned port)
{
    (void)port;
}

void urt_counter_rearm(unsigned port, uint64_t ticks)
{
    (void)port;
    (void)ticks;
}

uint64_t urt_counter_read(unsigned port)
{
    (void)port;
    return 0;
}

void urt_counter_set_callback(unsigned port, bool (*callback)(unsigned port))
{
    (void)port;
    (void)callback;
}

void urt_counter_close(unsigned port)
{
    (void)port;
}

#endif

#include "esp_adc/adc_cali.h"
#include "esp_adc/adc_cali_scheme.h"
#include "esp_adc/adc_oneshot.h"

// -- GPIO interrupt service, shared by interrupt ports and link slots --

#define OW_GPIO_INTERRUPTS 2

typedef struct {
    unsigned input_gpio;
    bool open;
} urt_gpio_interrupt_t;

static urt_gpio_interrupt_t gpio_interrupts[OW_GPIO_INTERRUPTS];
static volatile uintptr_t gpio_interrupt_callbacks[OW_GPIO_INTERRUPTS];
static unsigned gpio_isr_users;

// IDF keeps one handler per pin, so interrupt ports, links and reflexes each claim their pin here first.
static uint64_t gpio_claimed_pins;
static portMUX_TYPE gpio_claim_lock = portMUX_INITIALIZER_UNLOCKED;

static bool gpio_pin_claim(unsigned gpio)
{
    taskENTER_CRITICAL(&gpio_claim_lock);
    bool free = !(gpio_claimed_pins & (1ull << gpio));
    if (free)
        gpio_claimed_pins |= 1ull << gpio;
    taskEXIT_CRITICAL(&gpio_claim_lock);
    return free;
}

static void gpio_pin_release(unsigned gpio)
{
    taskENTER_CRITICAL(&gpio_claim_lock);
    gpio_claimed_pins &= ~(1ull << gpio);
    taskEXIT_CRITICAL(&gpio_claim_lock);
}
static bool gpio_isr_service_owned;

static int gpio_isr_acquire(void)
{
    if (gpio_isr_users) {
        ++gpio_isr_users;
        return 0;
    }
    if (gpio_install_isr_service(ESP_INTR_FLAG_IRAM) != ESP_OK)
        return -1;
    gpio_isr_service_owned = true;
    gpio_isr_users = 1;
    return 0;
}

static void gpio_isr_release(void)
{
    if (!gpio_isr_users || --gpio_isr_users)
        return;
    if (gpio_isr_service_owned) {
        gpio_uninstall_isr_service();
        gpio_isr_service_owned = false;
    }
}

static void IRAM_ATTR gpio_interrupt_handler(void *context)
{
    unsigned port = (unsigned)(uintptr_t)context;
    bool (*callback)(unsigned) = (bool (*)(unsigned))gpio_interrupt_callbacks[port];
    if (callback && callback(port))
        portYIELD_FROM_ISR();
}

void urt_gpio_interrupt_close(unsigned port);

int urt_gpio_interrupt_open(unsigned port, unsigned input_gpio, unsigned trigger)
{
    if (port >= OW_GPIO_INTERRUPTS || input_gpio >= SOC_GPIO_PIN_COUNT || trigger > 4)
        return -1;

    urt_gpio_interrupt_t *interrupt = &gpio_interrupts[port];
    if (interrupt->open || !gpio_pin_claim(input_gpio))
        return -1;
    if (gpio_isr_acquire() != 0) {
        gpio_pin_release(input_gpio);
        return -1;
    }
    static const gpio_int_type_t types[] = {
        GPIO_INTR_POSEDGE,
        GPIO_INTR_NEGEDGE,
        GPIO_INTR_ANYEDGE,
        GPIO_INTR_HIGH_LEVEL,
        GPIO_INTR_LOW_LEVEL,
    };
    interrupt->input_gpio = input_gpio;
    // Input buffer explicitly: the pin may be muxed to a peripheral output (only the output path is
    // routed), and edge detection needs GPIO_IN regardless of who drives the pad.
    if (gpio_input_enable((gpio_num_t)input_gpio) != ESP_OK ||
        gpio_set_intr_type((gpio_num_t)input_gpio, types[trigger]) != ESP_OK ||
        gpio_isr_handler_add((gpio_num_t)input_gpio, gpio_interrupt_handler, (void *)(uintptr_t)port) != ESP_OK) {
        gpio_isr_release();
        gpio_pin_release(input_gpio);
        return -1;
    }
    interrupt->open = true;
    return 0;
}

void urt_gpio_interrupt_set_callback(unsigned port, bool (*callback)(unsigned port))
{
    if (port >= OW_GPIO_INTERRUPTS)
        return;
    gpio_interrupt_callbacks[port] = (uintptr_t)callback;
}

void urt_gpio_interrupt_close(unsigned port)
{
    if (port >= OW_GPIO_INTERRUPTS)
        return;
    urt_gpio_interrupt_t *interrupt = &gpio_interrupts[port];
    if (!interrupt->open)
        return;
    gpio_isr_handler_remove((gpio_num_t)interrupt->input_gpio);
    urt_gpio_interrupt_set_callback(port, NULL);
    interrupt->open = false;
    gpio_isr_release();
    gpio_pin_release(interrupt->input_gpio);
}

// -- Link fabric gpio events (dispatcher lives in D: urt_link_fire) --

extern bool urt_link_fire(unsigned slot);

static void IRAM_ATTR link_gpio_handler(void *context)
{
    if (urt_link_fire((unsigned)(uintptr_t)context))
        portYIELD_FROM_ISR();
}

int urt_link_gpio_open(unsigned slot, unsigned gpio, unsigned trigger)
{
    static const gpio_int_type_t types[] = {
        GPIO_INTR_POSEDGE,
        GPIO_INTR_NEGEDGE,
        GPIO_INTR_ANYEDGE,
    };
    if (gpio >= SOC_GPIO_PIN_COUNT || trigger > 2 || !gpio_pin_claim(gpio))
        return -1;
    if (gpio_isr_acquire() != 0) {
        gpio_pin_release(gpio);
        return -1;
    }
    // Input buffer explicitly: the pin may be muxed to a peripheral output (only the output path is
    // routed), and edge detection needs GPIO_IN regardless of who drives the pad.
    if (gpio_input_enable((gpio_num_t)gpio) != ESP_OK ||
        gpio_set_intr_type((gpio_num_t)gpio, types[trigger]) != ESP_OK ||
        gpio_isr_handler_add((gpio_num_t)gpio, link_gpio_handler, (void *)(uintptr_t)slot) != ESP_OK) {
        gpio_isr_release();
        gpio_pin_release(gpio);
        return -1;
    }
    return 0;
}

void urt_link_gpio_close(unsigned slot, unsigned gpio)
{
    (void)slot;
    if (gpio >= SOC_GPIO_PIN_COUNT)
        return;
    gpio_isr_handler_remove((gpio_num_t)gpio);
    gpio_isr_release();
    gpio_pin_release(gpio);
}

#if defined(CONFIG_IDF_TARGET_ESP32)

// -- Reflex NMI routing (the handler itself is synthesized in D: xt_nmi) --

static intr_handle_t reflex_nmi_handle;
static unsigned reflex_users;

int urt_reflex_open(unsigned gpio, unsigned trigger)
{
    static const gpio_int_type_t types[] = {
        GPIO_INTR_POSEDGE,
        GPIO_INTR_NEGEDGE,
        GPIO_INTR_ANYEDGE,
    };
    if (gpio >= 32 || trigger > 2 || !gpio_pin_claim(gpio))
        return -1;
    if (!reflex_users) {
        // Route the GPIO NMI matrix source to CPU interrupt 14 (level 7). High-level
        // allocation requires a NULL handler; the vector dispatches to xt_nmi directly.
        if (esp_intr_alloc(ETS_GPIO_NMI_SOURCE, ESP_INTR_FLAG_NMI, NULL, NULL, &reflex_nmi_handle) != ESP_OK) {
            gpio_pin_release(gpio);
            return -1;
        }
    }
    if (gpio_input_enable((gpio_num_t)gpio) != ESP_OK ||
        gpio_set_intr_type((gpio_num_t)gpio, types[trigger]) != ESP_OK) {
        if (!reflex_users) {
            esp_intr_free(reflex_nmi_handle);
            reflex_nmi_handle = NULL;
        }
        gpio_pin_release(gpio);
        return -1;
    }
    ++reflex_users;
    // Per-pin register and the pin is claimed exclusively, so the RMW races nothing.
    GPIO.pin[gpio].int_ena |= BIT(3);   /* PRO CPU NMI */
    return 0;
}

void urt_reflex_close(unsigned gpio)
{
    if (gpio >= 32 || !reflex_users)
        return;
    GPIO.pin[gpio].int_ena &= ~BIT(3);
    gpio_set_intr_type((gpio_num_t)gpio, GPIO_INTR_DISABLE);
    gpio_pin_release(gpio);
    if (--reflex_users == 0 && reflex_nmi_handle) {
        esp_intr_free(reflex_nmi_handle);
        reflex_nmi_handle = NULL;
    }
}

#else

int urt_reflex_open(unsigned gpio, unsigned trigger)
{
    (void)gpio;
    (void)trigger;
    return -1;
}

void urt_reflex_close(unsigned gpio)
{
    (void)gpio;
}

#endif

// -- ADC --

#if defined(CONFIG_IDF_TARGET_ESP32)
#include "soc/rtc_io_struct.h"
#include "soc/sens_reg.h"
#include "soc/sens_struct.h"

static portMUX_TYPE adc_locks[2] = {
    portMUX_INITIALIZER_UNLOCKED,
    portMUX_INITIALIZER_UNLOCKED,
};
#endif

static adc_atten_t adc_attenuation(unsigned attenuation)
{
    switch (attenuation) {
    case 0: return ADC_ATTEN_DB_0;
    case 1: return ADC_ATTEN_DB_2_5;
    case 2: return ADC_ATTEN_DB_6;
    default: return ADC_ATTEN_DB_12;
    }
}

int urt_adc_open(unsigned unit, void **handle)
{
    if (!handle || unit >= SOC_ADC_PERIPH_NUM)
        return -1;

    adc_oneshot_unit_init_cfg_t config = {
        .unit_id = (adc_unit_t)unit,
    };
    if (adc_oneshot_new_unit(&config, (adc_oneshot_unit_handle_t *)handle) != ESP_OK)
        return -1;
    return 0;
}

int urt_adc_input_open(void *handle, unsigned unit, unsigned channel, unsigned attenuation, unsigned bit_width, unsigned default_reference_mv, void **calibration, int *calibration_source)
{
    if (!handle || !calibration || !calibration_source || unit >= SOC_ADC_PERIPH_NUM || bit_width == 0)
        return -1;

    adc_atten_t atten = adc_attenuation(attenuation);
    adc_oneshot_chan_cfg_t input_config = {
        .atten = atten,
        .bitwidth = (adc_bitwidth_t)bit_width,
    };
    if (adc_oneshot_config_channel((adc_oneshot_unit_handle_t)handle, (adc_channel_t)channel, &input_config) != ESP_OK)
        return -1;
    *calibration = NULL;
    *calibration_source = -1;
#if ADC_CALI_SCHEME_LINE_FITTING_SUPPORTED
    adc_cali_line_fitting_config_t calibration_config = {
        .unit_id = (adc_unit_t)unit,
        .atten = atten,
        .bitwidth = (adc_bitwidth_t)bit_width,
#if CONFIG_IDF_TARGET_ESP32
        .default_vref = default_reference_mv,
#endif
    };
    if (adc_cali_create_scheme_line_fitting(&calibration_config, (adc_cali_handle_t *)calibration) != ESP_OK)
        return -1;
#if CONFIG_IDF_TARGET_ESP32
    adc_cali_line_fitting_efuse_val_t source;
    *calibration_source = adc_cali_scheme_line_fitting_check_efuse(&source) == ESP_OK ? (int)source : -1;
#else
    (void)default_reference_mv;
    *calibration_source = 0;
#endif
#elif ADC_CALI_SCHEME_CURVE_FITTING_SUPPORTED
    // curve fitting only exists with factory efuse data; without it the input still reads raw
    (void)default_reference_mv;
    adc_cali_curve_fitting_config_t calibration_config = {
        .unit_id = (adc_unit_t)unit,
        .chan = (adc_channel_t)channel,
        .atten = atten,
        .bitwidth = (adc_bitwidth_t)bit_width,
    };
    if (adc_cali_create_scheme_curve_fitting(&calibration_config, (adc_cali_handle_t *)calibration) == ESP_OK)
        *calibration_source = 0;
#else
    (void)default_reference_mv;
#endif
    return 0;
}

#if defined(CONFIG_IDF_TARGET_ESP32)
static uint16_t adc1_read_isr(unsigned channel);
#endif

int urt_adc_read(void *handle, unsigned unit, unsigned channel, unsigned *raw)
{
    int value;
    if (!handle || !raw || unit >= SOC_ADC_PERIPH_NUM)
        return -1;
#if defined(CONFIG_IDF_TARGET_ESP32)
    if (unit == ADC_UNIT_1) {
        portENTER_CRITICAL(&adc_locks[unit]);
        value = adc1_read_isr(channel);
        portEXIT_CRITICAL(&adc_locks[unit]);
    } else
#endif
    if (adc_oneshot_read((adc_oneshot_unit_handle_t)handle, (adc_channel_t)channel, &value) != ESP_OK)
        return -1;
    *raw = (unsigned)value;
    return 0;
}

int IRAM_ATTR urt_adc_read_critical(unsigned channel, unsigned *raw)
{
#if defined(CONFIG_IDF_TARGET_ESP32)
    portENTER_CRITICAL_SAFE(&adc_locks[0]);
    uint16_t value = adc1_read_isr(channel);
    portEXIT_CRITICAL_SAFE(&adc_locks[0]);
    *raw = value;
    return 0;
#else
    (void)channel;
    (void)raw;
    return -1;
#endif
}

int urt_adc_raw_to_mv(void *calibration, unsigned raw, unsigned *millivolts)
{
    int value;
    if (!calibration || !millivolts || adc_cali_raw_to_voltage((adc_cali_handle_t)calibration, raw, &value) != ESP_OK)
        return -1;
    *millivolts = (unsigned)value;
    return 0;
}

void urt_adc_input_close(void *calibration)
{
    if (!calibration)
        return;
#if ADC_CALI_SCHEME_LINE_FITTING_SUPPORTED
    adc_cali_delete_scheme_line_fitting((adc_cali_handle_t)calibration);
#elif ADC_CALI_SCHEME_CURVE_FITTING_SUPPORTED
    adc_cali_delete_scheme_curve_fitting((adc_cali_handle_t)calibration);
#endif
}

void urt_adc_close(void *handle)
{
    if (handle)
        adc_oneshot_del_unit((adc_oneshot_unit_handle_t)handle);
}

#if defined(CONFIG_IDF_TARGET_ESP32)
static uint16_t IRAM_ATTR adc1_read_isr(unsigned channel)
{
    SENS.sar_read_ctrl.sar1_dig_force = 0;
    SENS.sar_meas_wait2.force_xpd_sar = SENS_FORCE_XPD_SAR_PU;
    RTCIO.hall_sens.xpd_hall = false;
    SENS.sar_meas_wait2.force_xpd_amp = SENS_FORCE_XPD_AMP_PD;
    SENS.sar_meas_ctrl.amp_rst_fb_fsm = 0;
    SENS.sar_meas_ctrl.amp_short_ref_fsm = 0;
    SENS.sar_meas_ctrl.amp_short_ref_gnd_fsm = 0;
    SENS.sar_meas_wait1.sar_amp_wait1 = 1;
    SENS.sar_meas_wait1.sar_amp_wait2 = 1;
    SENS.sar_meas_wait2.sar_amp_wait3 = 1;
    SENS.sar_meas_start1.meas1_start_force = 1;
    SENS.sar_meas_start1.sar1_en_pad_force = 1;
    SENS.sar_touch_ctrl1.xpd_hall_force = 1;
    SENS.sar_touch_ctrl1.hall_phase_force = 1;
    SENS.sar_meas_start1.sar1_en_pad = 1U << channel;
    while (SENS.sar_slave_addr1.meas_status != 0) {}
    SENS.sar_meas_start1.meas1_start_sar = 0;
    SENS.sar_meas_start1.meas1_start_sar = 1;
    while (SENS.sar_meas_start1.meas1_done_sar == 0) {}
    return SENS.sar_meas_start1.meas1_data_sar;
}

#endif

// -- Worker tasks: each runs a blocking IDF call per request from its queue, and a zeroed request stops it --

typedef struct {
    TaskHandle_t task;
    SemaphoreHandle_t done;
    StaticSemaphore_t done_storage;
} urt_worker_t;

static bool urt_worker_start(urt_worker_t *worker, TaskFunction_t run, const char *name, uint32_t stack, void *context)
{
    if (!worker->done)
        worker->done = xSemaphoreCreateBinaryStatic(&worker->done_storage);
    if (!worker->done)
        return false;
    xSemaphoreTake(worker->done, 0);
    return xTaskCreate(run, name, stack, context, tskIDLE_PRIORITY + 2, &worker->task) == pdPASS;
}

static void urt_worker_stop(urt_worker_t *worker, QueueHandle_t queue, const void *stop_request)
{
    configASSERT(xTaskGetCurrentTaskHandle() != worker->task);
    xQueueSend(queue, stop_request, portMAX_DELAY);
    xSemaphoreTake(worker->done, portMAX_DELAY);
    worker->task = NULL;
}

static void urt_worker_exit(urt_worker_t *worker)
{
    xSemaphoreGive(worker->done);
    vTaskDelete(NULL);
}


// -- I2C master wrappers --

#include "driver/i2c_master.h"

#ifdef SOC_HP_I2C_NUM
#define OW_I2C_COUNT SOC_HP_I2C_NUM
#else
#define OW_I2C_COUNT SOC_I2C_NUM
#endif
#define I2C_REQUEST_QUEUE_SIZE 1
#define I2C_WORKER_STACK 3072

typedef bool (*urt_i2c_callback_t)(void *context, int result);

typedef struct {
    uint16_t address;
    uint32_t frequency;
    uint8_t address_mode;
    const void *write_data;
    size_t write_length;
    void *read_data;
    size_t read_length;
    int timeout_ms;
    urt_i2c_callback_t callback;
    void *callback_context;
} urt_i2c_request_t;

typedef struct {
    i2c_master_bus_handle_t bus;
    i2c_master_dev_handle_t device;
    uint16_t address;
    uint32_t frequency;
    uint8_t address_mode;
    QueueHandle_t queue;
    urt_worker_t worker;
    atomic_bool initialized;
} urt_i2c_context_t;

static urt_i2c_context_t i2c_contexts[OW_I2C_COUNT];

static bool urt_i2c_configure_device(urt_i2c_context_t *context, uint16_t address, uint8_t address_mode, uint32_t frequency)
{
    if (context->device && context->address == address && context->address_mode == address_mode && context->frequency == frequency)
        return true;

    if (context->device) {
        if (i2c_master_bus_rm_device(context->device) != ESP_OK)
            return false;
        context->device = NULL;
    }

    i2c_device_config_t device_config = {
        .dev_addr_length = address_mode ? I2C_ADDR_BIT_LEN_10 : I2C_ADDR_BIT_LEN_7,
        .device_address = address,
        .scl_speed_hz = frequency,
    };
    if (i2c_master_bus_add_device(context->bus, &device_config, &context->device) != ESP_OK)
        return false;

    context->address = address;
    context->address_mode = address_mode;
    context->frequency = frequency;
    return true;
}

static int urt_i2c_result(esp_err_t result)
{
    if (result == ESP_OK)
        return 0;
    // ESP-IDF 6.0 i2c_master_transmit(), i2c_master_receive(), and i2c_master_transmit_receive() return this result when a transaction receives NACK.
    if (result == ESP_ERR_INVALID_RESPONSE)
        return 1;
    if (result == ESP_ERR_TIMEOUT)
        return 2;
    return 4;
}

static void urt_i2c_worker(void *argument)
{
    urt_i2c_context_t *context = argument;
    urt_i2c_request_t request;

    while (xQueueReceive(context->queue, &request, portMAX_DELAY) == pdTRUE) {
        if (!request.callback)
            break;

        esp_err_t result = ESP_FAIL;
        if (urt_i2c_configure_device(context, request.address, request.address_mode, request.frequency)) {
            if (request.write_length && request.read_length)
                result = i2c_master_transmit_receive(context->device, request.write_data, request.write_length, request.read_data, request.read_length, request.timeout_ms);
            else if (request.write_length)
                result = i2c_master_transmit(context->device, request.write_data, request.write_length, request.timeout_ms);
            else
                result = i2c_master_receive(context->device, request.read_data, request.read_length, request.timeout_ms);
        }
        request.callback(request.callback_context, urt_i2c_result(result));
    }

    urt_worker_exit(&context->worker);
}

uint32_t urt_i2c_count(void)
{
    return OW_I2C_COUNT;
}

void *urt_i2c_open(unsigned port, int sda_gpio, int scl_gpio, bool internal_pullups)
{
    if (port >= OW_I2C_COUNT)
        return NULL;

    urt_i2c_context_t *context = &i2c_contexts[port];
    if (atomic_exchange_explicit(&context->initialized, true, memory_order_acq_rel))
        return NULL;

    i2c_master_bus_config_t bus_config = {
        .i2c_port = port,
        .sda_io_num = sda_gpio,
        .scl_io_num = scl_gpio,
        .clk_source = I2C_CLK_SRC_DEFAULT,
        .glitch_ignore_cnt = 7,
        .flags.enable_internal_pullup = internal_pullups,
    };
    if (i2c_new_master_bus(&bus_config, &context->bus) != ESP_OK || i2c_master_bus_reset(context->bus) != ESP_OK)
        goto fail;

    context->queue = xQueueCreate(I2C_REQUEST_QUEUE_SIZE, sizeof(urt_i2c_request_t));
    if (!context->queue)
        goto fail;

    if (!urt_worker_start(&context->worker, urt_i2c_worker, "urt-i2c", I2C_WORKER_STACK, context))
        goto fail;
    return context;

fail:
    if (context->queue) {
        vQueueDelete(context->queue);
        context->queue = NULL;
    }
    if (context->bus) {
        i2c_del_master_bus(context->bus);
        context->bus = NULL;
    }
    atomic_store_explicit(&context->initialized, false, memory_order_release);
    return NULL;
}

void urt_i2c_close(void *context_ptr)
{
    urt_i2c_context_t *context = context_ptr;
    if (!context || !atomic_exchange_explicit(&context->initialized, false, memory_order_acq_rel))
        return;

    urt_i2c_request_t request = {0};
    urt_worker_stop(&context->worker, context->queue, &request);

    if (context->device) {
        i2c_master_bus_rm_device(context->device);
        context->device = NULL;
    }
    if (context->bus) {
        i2c_del_master_bus(context->bus);
        context->bus = NULL;
    }
    vQueueDelete(context->queue);
    context->queue = NULL;
}

int urt_i2c_submit(void *context_ptr, uint16_t address, uint8_t address_mode, uint32_t frequency, const void *write_data, size_t write_length, void *read_data, size_t read_length, int timeout_ms, urt_i2c_callback_t callback, void *callback_context)
{
    urt_i2c_context_t *context = context_ptr;
    if (!context || !atomic_load_explicit(&context->initialized, memory_order_acquire) || !callback || (write_length == 0 && read_length == 0))
        return -1;

    urt_i2c_request_t request = {
        .address = address,
        .frequency = frequency,
        .address_mode = address_mode,
        .write_data = write_data,
        .write_length = write_length,
        .read_data = read_data,
        .read_length = read_length,
        .timeout_ms = timeout_ms,
        .callback = callback,
        .callback_context = callback_context,
    };
    return xQueueSend(context->queue, &request, 0) == pdTRUE ? 0 : -1;
}


// -- SPI master wrappers --

#include "driver/spi_master.h"
#include "esp_idf_version.h"
#include "esp_memory_utils.h"
#include "esp_private/spi_common_internal.h"
#include "esp_rom_gpio.h"
#include "soc/gpio_sig_map.h"
#include "soc/spi_periph.h"

// SPI1 is the flash controller; only the general-purpose hosts are exposed.
#define OW_SPI_COUNT (SOC_SPI_PERIPH_NUM - 1)

typedef bool (*urt_spi_callback_t)(void *context, int result);

typedef struct {
    spi_device_handle_t device;
    spi_host_device_t host;
    int mosi_gpio;
    spi_transaction_t transactions[2];
    urt_spi_callback_t callback;
    void *callback_context;
    void *read_data;
    size_t read_length;
    atomic_bool initialized;
} urt_spi_context_t;

static urt_spi_context_t spi_contexts[OW_SPI_COUNT];

// Runs in the SPI completion interrupt: SPI_DEVICE_NO_RETURN_RESULT means the descriptor is never posted back to a task.
static void IRAM_ATTR urt_spi_post(spi_transaction_t *transaction)
{
    urt_spi_context_t *context = transaction->user;
    if (!context)
        return;                 // priming transfer, or the write phase ahead of a read: no caller to notify

    // Only the descriptor-resident small-transfer path needs a copy out; DMA wrote straight into the caller's buffer.
    uint8_t *destination = context->read_data;
    for (size_t i = 0; i < context->read_length; ++i)
        destination[i] = transaction->rx_data[i];

    if (context->callback(context->callback_context, 0))
        portYIELD_FROM_ISR();
}

uint32_t urt_spi_count(void)
{
    return OW_SPI_COUNT;
}

void *urt_spi_open(unsigned port, int sck_gpio, int mosi_gpio, int miso_gpio, int cs_gpio, uint32_t frequency, uint8_t mode, size_t max_transfer)
{
    if (port >= OW_SPI_COUNT)
        return NULL;

    urt_spi_context_t *context = &spi_contexts[port];
    if (atomic_exchange_explicit(&context->initialized, true, memory_order_acq_rel))
        return NULL;

    context->host = SPI2_HOST + port;
    context->mosi_gpio = mosi_gpio;
    spi_bus_config_t bus_config = {
        .sclk_io_num = sck_gpio,
        .mosi_io_num = mosi_gpio,
        .miso_io_num = miso_gpio,
        .quadwp_io_num = -1,
        .quadhd_io_num = -1,
        .max_transfer_sz = (int)max_transfer,
    };
    bool bus_initialized = false;
    if (spi_bus_initialize(context->host, &bus_config, SPI_DMA_CH_AUTO) != ESP_OK)
        goto fail;
    bus_initialized = true;

    spi_device_interface_config_t device_config = {
        .clock_speed_hz = (int)frequency,
        .mode = mode,
        .spics_io_num = cs_gpio,
        .queue_size = 2,
        .flags = SPI_DEVICE_NO_RETURN_RESULT,
        .post_cb = urt_spi_post,
    };
    if (spi_bus_add_device(context->host, &device_config, &context->device) != ESP_OK)
        goto fail;
    // The device owns the bus, and SPI_TRANS_CS_KEEP_ACTIVE requires it acquired.
    if (spi_device_acquire_bus(context->device, portMAX_DELAY) != ESP_OK)
    {
        spi_bus_remove_device(context->device);
        goto fail;
    }

    // SCLK only settles at the mode's idle level once a transaction has run. A device with no
    // chip-select has no frame delimiter, so it counts the first edge after open as data and
    // every subsequent byte lands shifted. Prime the line before any caller can transmit.
    spi_transaction_t priming = {
        .length = 8,
        .flags = SPI_TRANS_USE_TXDATA,
    };
    spi_device_polling_transmit(context->device, &priming);
    return context;

fail:
    if (bus_initialized)
        spi_bus_free(context->host);
    atomic_store_explicit(&context->initialized, false, memory_order_release);
    return NULL;
}

void urt_spi_close(void *context_ptr)
{
    urt_spi_context_t *context = context_ptr;
    if (!context || !atomic_exchange_explicit(&context->initialized, false, memory_order_acq_rel))
        return;

    spi_device_release_bus(context->device);
    spi_bus_remove_device(context->device);
    context->device = NULL;
    spi_bus_free(context->host);
}

// IDF 6.2 adds an alignment check for encrypted or ECC PSRAM. Our transfers never opt into PSRAM DMA.
#if ESP_IDF_VERSION != ESP_IDF_VERSION_VAL(6, 1, 0) && ESP_IDF_VERSION != ESP_IDF_VERSION_VAL(6, 2, 0)
#error "Re-audit urt_spi_rx_needs_bounce against this IDF's spicommon_dma_setup_priv_buffer"
#endif

// spicommon_dma_setup_priv_buffer's test for a receive buffer it must replace with one it allocates.
static bool urt_spi_rx_needs_bounce(spi_host_device_t host, const void *buffer, size_t length)
{
    const spi_bus_attr_t *bus = spi_bus_get_attr(host);
    const spi_dma_ctx_t *dma = spi_bus_get_dma_ctx(host);
    size_t alignment = dma->dma_align_rx_int > bus->cache_align_int ? dma->dma_align_rx_int : bus->cache_align_int;
    uintptr_t bits = (uintptr_t)buffer | (bus->cache_align_int > 1 ? length : 0);
    return !esp_ptr_dma_capable(buffer) || (bits & (alignment - 1));
}

// Small transfers ride inside the descriptor, so command bytes may live in flash rather than DMA-capable RAM. A buffer the IDF
// would bounce is refused instead: with SPI_DEVICE_NO_RETURN_RESULT it never copies a bounce back nor frees it.
static void urt_spi_prepare(urt_spi_context_t *context, spi_transaction_t *transaction, const void *write_data, size_t write_length, void *read_data, size_t read_length)
{
    size_t length = write_length > read_length ? write_length : read_length;
    memset(transaction, 0, sizeof(*transaction));
    transaction->flags = SPI_TRANS_DMA_BUFFER_ALIGN_MANUAL;
    transaction->length = length * 8;
    if (length <= 4)
    {
        if (write_length)
        {
            transaction->flags |= SPI_TRANS_USE_TXDATA;
            memcpy(transaction->tx_data, write_data, write_length);
        }
        if (read_length)
        {
            transaction->flags |= SPI_TRANS_USE_RXDATA;
            context->read_length = read_length;
        }
    }
    else
    {
        transaction->tx_buffer = write_length ? write_data : NULL;
        transaction->rx_buffer = read_length ? read_data : NULL;
        if (read_length)
            transaction->rxlength = read_length * 8;
    }
}

int urt_spi_submit(void *context_ptr, const void *write_data, size_t write_length, void *read_data, size_t read_length, bool duplex, urt_spi_callback_t callback, void *callback_context)
{
    urt_spi_context_t *context = context_ptr;
    if (!context || !atomic_load_explicit(&context->initialized, memory_order_acquire) || !callback || (write_length == 0 && read_length == 0))
        return -1;
    // spi_device_queue_trans takes a FreeRTOS queue with task-context semantics, so a completion callback cannot resubmit directly.
    if (xPortInIsrContext())
        return -1;

    context->callback = callback;
    context->callback_context = callback_context;
    context->read_data = read_data;
    context->read_length = 0;

    spi_transaction_t *transaction = context->transactions;
    if (!duplex && write_length && read_length)
    {
        // Once the write phase is queued holding CS, the read phase must not be refused.
        if (urt_spi_rx_needs_bounce(context->host, read_length <= 4 ? context->transactions[1].rx_data : read_data, read_length))
            return -1;
        urt_spi_prepare(context, transaction, write_data, write_length, NULL, 0);
        transaction->flags |= SPI_TRANS_CS_KEEP_ACTIVE;
        if (spi_device_queue_trans(context->device, transaction, 0) != ESP_OK)
            return -1;
        ++transaction;
        write_length = 0;
    }
    urt_spi_prepare(context, transaction, write_data, write_length, read_data, read_length);
    transaction->user = context;
    return spi_device_queue_trans(context->device, transaction, 0) == ESP_OK ? 0 : -1;
}

int urt_spi_suspend(void *context_ptr)
{
    urt_spi_context_t *context = context_ptr;
    if (!context || !atomic_load_explicit(&context->initialized, memory_order_acquire) || context->mosi_gpio < 0)
        return -1;
    // Hand MOSI's output stage back to the GPIO output register; the caller may now re-init and sample the pin.
    esp_rom_gpio_connect_out_signal(context->mosi_gpio, SIG_GPIO_OUT_IDX, false, false);
    return 0;
}

int urt_spi_resume(void *context_ptr)
{
    urt_spi_context_t *context = context_ptr;
    if (!context || !atomic_load_explicit(&context->initialized, memory_order_acquire) || context->mosi_gpio < 0)
        return -1;
    gpio_set_direction((gpio_num_t)context->mosi_gpio, GPIO_MODE_OUTPUT);
    esp_rom_gpio_connect_out_signal(context->mosi_gpio, spi_periph_signal[context->host].spid_out, false, false);
    return 0;
}


// -- ISR-armable one-shot timers --

void *urt_isr_oneshot_create(esp_timer_cb_t callback, void *context)
{
    const esp_timer_create_args_t args = {
        .callback = callback,
        .arg = context,
        .dispatch_method = ESP_TIMER_TASK,
        .name = "urt-isr-oneshot",
    };
    esp_timer_handle_t timer;
    return esp_timer_create(&args, &timer) == ESP_OK ? timer : NULL;
}

// An arm on the other core either completes before the delete takes the handle or finds none.
static portMUX_TYPE isr_oneshot_lock = portMUX_INITIALIZER_UNLOCKED;

void IRAM_ATTR urt_isr_oneshot_arm(void **slot, uint64_t usecs)
{
    portENTER_CRITICAL_SAFE(&isr_oneshot_lock);
    esp_timer_handle_t timer = *slot;
    if (timer)
    {
        esp_timer_stop(timer);
        esp_timer_start_once(timer, usecs);
    }
    portEXIT_CRITICAL_SAFE(&isr_oneshot_lock);
}

void urt_isr_oneshot_delete(void **slot)
{
    portENTER_CRITICAL(&isr_oneshot_lock);
    esp_timer_handle_t timer = *slot;
    *slot = NULL;
    portEXIT_CRITICAL(&isr_oneshot_lock);
    if (!timer)
        return;
    esp_timer_stop_blocking(timer, portMAX_DELAY);
    esp_timer_delete(timer);
}

// -- SD/MMC host wrappers --

// IDF's host layer only; the card protocol runs in D. esp_driver_sdmmc is optional, and without it there are no hosts.
typedef bool (*urt_sdmmc_callback_t)(void *context, int result, const uint32_t response[4]);

#if SOC_SDMMC_HOST_SUPPORTED && __has_include("driver/sdmmc_host.h")
#include "driver/sdmmc_host.h"

#define SDMMC_WORKER_STACK 4096

typedef struct {
    sdmmc_command_t command;
    urt_sdmmc_callback_t callback;
    void *callback_context;
} urt_sdmmc_request_t;

typedef struct {
    QueueHandle_t queue;
    urt_worker_t worker;
    int slot;
    atomic_bool initialized;
} urt_sdmmc_context_t;

static urt_sdmmc_context_t sdmmc_contexts[SOC_SDMMC_NUM_SLOTS];

static int urt_sdmmc_result(esp_err_t result)
{
    if (result == ESP_OK)
        return 0;
    if (result == ESP_ERR_TIMEOUT)
        return 1;
    if (result == ESP_ERR_INVALID_CRC)
        return 2;
    return 3;
}

static uint32_t urt_sdmmc_khz(uint32_t frequency)
{
    return frequency < 1000 ? 1 : frequency / 1000;
}

static void urt_sdmmc_worker(void *argument)
{
    urt_sdmmc_context_t *context = argument;
    urt_sdmmc_request_t request;

    while (xQueueReceive(context->queue, &request, portMAX_DELAY) == pdTRUE) {
        if (!request.callback)
            break;
        esp_err_t result = sdmmc_host_do_transaction(context->slot, &request.command);
        if (result == ESP_OK)
            result = request.command.error;
        request.callback(request.callback_context, urt_sdmmc_result(result), request.command.response);
    }

    urt_worker_exit(&context->worker);
}

uint32_t urt_sdmmc_count(void)
{
    return SOC_SDMMC_NUM_SLOTS;
}

void *urt_sdmmc_open(unsigned slot, uint8_t width, uint32_t frequency, const int *pins)
{
    if (slot >= SOC_SDMMC_NUM_SLOTS)
        return NULL;

    urt_sdmmc_context_t *context = &sdmmc_contexts[slot];
    if (atomic_exchange_explicit(&context->initialized, true, memory_order_acq_rel))
        return NULL;
    context->slot = slot;

    // All-zero pins select the dedicated IO_MUX pads, which only the ESP32's slots and the P4's slot 0 have.
    sdmmc_slot_config_t config = {
        .cd = SDMMC_SLOT_NO_CD,
        .wp = SDMMC_SLOT_NO_WP,
        .width = width,
    };
    if (pins[0] >= 0) {
        config.clk = pins[0];
        config.cmd = pins[1];
        config.d0 = pins[2];
        config.d1 = pins[3];
        config.d2 = pins[4];
        config.d3 = pins[5];
        config.d4 = pins[6];
        config.d5 = pins[7];
        config.d6 = pins[8];
        config.d7 = pins[9];
    }

    bool slot_initialized = false;
    if (sdmmc_host_init() != ESP_OK || sdmmc_host_init_slot(slot, &config) != ESP_OK)
        goto fail;
    slot_initialized = true;
    if (sdmmc_host_set_bus_width(slot, 1) != ESP_OK || sdmmc_host_set_card_clk(slot, urt_sdmmc_khz(frequency)) != ESP_OK)
        goto fail;

    context->queue = xQueueCreate(1, sizeof(urt_sdmmc_request_t));
    if (!context->queue)
        goto fail;

    if (!urt_worker_start(&context->worker, urt_sdmmc_worker, "urt-sdmmc", SDMMC_WORKER_STACK, context))
        goto fail;
    return context;

fail:
    if (context->queue) {
        vQueueDelete(context->queue);
        context->queue = NULL;
    }
    if (slot_initialized)
        sdmmc_host_deinit_slot(slot);
    atomic_store_explicit(&context->initialized, false, memory_order_release);
    return NULL;
}

void urt_sdmmc_close(void *context_ptr)
{
    urt_sdmmc_context_t *context = context_ptr;
    if (!context || !atomic_exchange_explicit(&context->initialized, false, memory_order_acq_rel))
        return;

    urt_sdmmc_request_t request = {0};
    urt_worker_stop(&context->worker, context->queue, &request);
    vQueueDelete(context->queue);
    context->queue = NULL;
    sdmmc_host_deinit_slot(context->slot);
}

int urt_sdmmc_set_clock(void *context_ptr, uint32_t frequency)
{
    urt_sdmmc_context_t *context = context_ptr;
    return sdmmc_host_set_card_clk(context->slot, urt_sdmmc_khz(frequency)) == ESP_OK ? 0 : -1;
}

int urt_sdmmc_set_bus_width(void *context_ptr, uint8_t width)
{
    urt_sdmmc_context_t *context = context_ptr;
    return sdmmc_host_set_bus_width(context->slot, width) == ESP_OK ? 0 : -1;
}

int urt_sdmmc_submit(void *context_ptr, uint8_t index, uint32_t argument, uint8_t response, const void *data, size_t length, bool read,
                     size_t alignment, uint16_t block_size, uint32_t timeout_ms, urt_sdmmc_callback_t callback, void *callback_context)
{
    static const int response_flags[] = {
        SCF_RSP_R0, SCF_RSP_R1, SCF_RSP_R1B | SCF_WAIT_BUSY, SCF_RSP_R2, SCF_RSP_R3, SCF_RSP_R6, SCF_RSP_R7,
    };
    urt_sdmmc_context_t *context = context_ptr;
    if (!context || !atomic_load_explicit(&context->initialized, memory_order_acquire) || !callback ||
        response >= sizeof(response_flags) / sizeof(response_flags[0]))
        return -1;

    // IDF waits timeout_ms / portTICK_PERIOD_MS ticks, so a shorter timeout would expire at once.
    urt_sdmmc_request_t request = {
        .command = {
            .opcode = index,
            .arg = argument,
            .flags = response_flags[response],
            .timeout_ms = timeout_ms < portTICK_PERIOD_MS ? portTICK_PERIOD_MS : timeout_ms,
        },
        .callback = callback,
        .callback_context = callback_context,
    };
    if (length) {
        request.command.data = (void *)data;
        request.command.datalen = length;
        request.command.buflen = (length + alignment - 1) & ~(alignment - 1);
        request.command.blklen = block_size;
        request.command.flags |= SCF_CMD_ADTC | (read ? SCF_CMD_READ : 0);
    }
    return xQueueSend(context->queue, &request, 0) == pdTRUE ? 0 : -1;
}

#else

uint32_t urt_sdmmc_count(void) { return 0; }
void *urt_sdmmc_open(unsigned slot, uint8_t width, uint32_t frequency, const int *pins) { (void)slot; (void)width; (void)frequency; (void)pins; return NULL; }
void urt_sdmmc_close(void *context) { (void)context; }
int urt_sdmmc_set_clock(void *context, uint32_t frequency) { (void)context; (void)frequency; return -1; }
int urt_sdmmc_set_bus_width(void *context, uint8_t width) { (void)context; (void)width; return -1; }
int urt_sdmmc_submit(void *context, uint8_t index, uint32_t argument, uint8_t response, const void *data, size_t length, bool read,
                     size_t alignment, uint16_t block_size, uint32_t timeout_ms, urt_sdmmc_callback_t callback, void *callback_context)
{
    (void)context; (void)index; (void)argument; (void)response; (void)data; (void)length; (void)read;
    (void)alignment; (void)block_size; (void)timeout_ms; (void)callback; (void)callback_context;
    return -1;
}

#endif


// -- UART driver --
// The IDF configures the port (uart_param_config, uart_set_pin, uart_set_line_inverse need no installed driver), but
// its driver is never installed: our ISR, in urt.driver.esp32.uart, owns the FIFOs through the HAL. RS485 half
// duplex follows the IDF driver's handling: RTS asserted before each FIFO write, released on TX_DONE once idle.

#include "hal/uart_hal.h"
#include "hal/uart_periph.h"

#define NUM_UARTS SOC_UART_NUM

// what the ISR found, in bits shared with the D side
#define URT_UART_RX       (1u << 0)
#define URT_UART_TIMEOUT  (1u << 1)
#define URT_UART_TX       (1u << 2)
#define URT_UART_TX_DONE  (1u << 3)
#define URT_UART_PARITY   (1u << 4)
#define URT_UART_FRAMING  (1u << 5)
#define URT_UART_OVERFLOW (1u << 6)
#define URT_UART_BREAK    (1u << 7)

#define URT_UART_RX_INTR (UART_INTR_RXFIFO_FULL | UART_INTR_RXFIFO_TOUT | UART_INTR_RXFIFO_OVF | UART_INTR_FRAM_ERR | UART_INTR_PARITY_ERR | UART_INTR_BRK_DET)

static uart_hal_context_t uart_hal[NUM_UARTS];
static intr_handle_t uart_intr[NUM_UARTS];
static bool uart_rs485[NUM_UARTS];
static int8_t uart_pins[NUM_UARTS][3];  // TX, RX and DE as routed at open; -1 left as they were

extern void urt_uart_isr(unsigned port);

static void urt_uart_isr_entry(void *arg)
{
    urt_uart_isr((unsigned)(uintptr_t)arg);
}

// D enums: StopBits { half=0, one=1, one_point_five=2, two=3 }
//          Parity   { none=0, even=1, odd=2, mark=3, space=4 }
static const uart_stop_bits_t stop_bits_map[] = {
    UART_STOP_BITS_1, UART_STOP_BITS_1, UART_STOP_BITS_1_5, UART_STOP_BITS_2
};
static const uart_parity_t parity_map[] = {
    UART_PARITY_DISABLE, UART_PARITY_EVEN, UART_PARITY_ODD,
    UART_PARITY_DISABLE, UART_PARITY_DISABLE
};

int urt_uart_open(unsigned port, uint32_t baud_rate, uint8_t data_bits, uint8_t stop_bits, uint8_t parity,
                  int8_t tx_gpio, int8_t rx_gpio, bool rs485_enabled, int8_t de_gpio, bool de_active_high,
                  uint8_t rx_full, uint8_t rx_timeout)
{
    if (port >= NUM_UARTS || uart_intr[port] || data_bits < 5 || data_bits > 8)
        return 0;

    uart_config_t config = {0};
    config.baud_rate = (int)baud_rate;
    config.data_bits = (uart_word_length_t)(UART_DATA_5_BITS + data_bits - 5);
    config.parity = parity < sizeof(parity_map) / sizeof(parity_map[0]) ? parity_map[parity] : UART_PARITY_DISABLE;
    config.stop_bits = stop_bits < sizeof(stop_bits_map) / sizeof(stop_bits_map[0]) ? stop_bits_map[stop_bits] : UART_STOP_BITS_1;
    config.flow_ctrl = UART_HW_FLOWCTRL_DISABLE;
    config.source_clk = UART_SCLK_DEFAULT;

    uart_port_t uart = (uart_port_t)port;
    if (uart_param_config(uart, &config) != ESP_OK ||
        uart_set_pin(uart, tx_gpio, rx_gpio, de_gpio, UART_PIN_NO_CHANGE) != ESP_OK ||
        uart_set_line_inverse(uart, rs485_enabled && !de_active_high ? UART_SIGNAL_RTS_INV : 0) != ESP_OK)
        return 0;
    uart_pins[port][0] = tx_gpio;
    uart_pins[port][1] = rx_gpio;
    uart_pins[port][2] = de_gpio;

    uart_hal_context_t *hal = &uart_hal[port];
    hal->dev = UART_LL_GET_HW(port);    // not uart_hal_init: it resets the framing uart_param_config just set
    uart_hal_set_mode(hal, rs485_enabled ? UART_MODE_RS485_HALF_DUPLEX : UART_MODE_UART);
    uart_rs485[port] = rs485_enabled;
    uart_hal_set_rxfifo_full_thr(hal, rx_full);
    uart_hal_set_txfifo_empty_thr(hal, UART_HW_FIFO_LEN(port) / 2);
    uart_hal_set_rx_timeout(hal, rx_timeout);
    uart_hal_disable_intr_mask(hal, UART_LL_INTR_MASK);
    uart_hal_clr_intsts_mask(hal, UART_LL_INTR_MASK);
    if (esp_intr_alloc(uart_periph_signal[port].irq, 0, urt_uart_isr_entry, (void *)(uintptr_t)port, &uart_intr[port]) != ESP_OK)
    {
        uart_intr[port] = NULL;
        return 0;
    }
    uart_hal_ena_intr_mask(hal, URT_UART_RX_INTR);
    return 1;
}

void urt_uart_close(unsigned port)
{
    if (port >= NUM_UARTS || !uart_intr[port])
        return;
    uart_hal_disable_intr_mask(&uart_hal[port], UART_LL_INTR_MASK);
    esp_intr_free(uart_intr[port]);
    uart_intr[port] = NULL;
    // TODO: the module clock stays on: the IDF driver marks it enabled, and only uart_driver_delete on an installed
    // TODO: driver turns it off; turning it off here would leave the next open with a dead UART.
    for (int i = 0; i < 3; ++i)
        if (uart_pins[port][i] >= 0)
            gpio_reset_pin((gpio_num_t)uart_pins[port][i]);
}

// An open port takes new framing and RX timing in place; its pins and interrupts stay.
int urt_uart_configure(unsigned port, uint32_t baud_rate, uint8_t data_bits, uint8_t stop_bits, uint8_t parity,
                       bool rs485_enabled, bool de_active_high, uint8_t rx_full, uint8_t rx_timeout)
{
    if (port >= NUM_UARTS || !uart_intr[port] || data_bits < 5 || data_bits > 8)
        return 0;
    uart_port_t uart = (uart_port_t)port;
    if (uart_set_baudrate(uart, baud_rate) != ESP_OK ||
        uart_set_word_length(uart, (uart_word_length_t)(UART_DATA_5_BITS + data_bits - 5)) != ESP_OK ||
        uart_set_parity(uart, parity < sizeof(parity_map) / sizeof(parity_map[0]) ? parity_map[parity] : UART_PARITY_DISABLE) != ESP_OK ||
        uart_set_stop_bits(uart, stop_bits < sizeof(stop_bits_map) / sizeof(stop_bits_map[0]) ? stop_bits_map[stop_bits] : UART_STOP_BITS_1) != ESP_OK ||
        uart_set_line_inverse(uart, rs485_enabled && !de_active_high ? UART_SIGNAL_RTS_INV : 0) != ESP_OK)
        return 0;
    uart_hal_context_t *hal = &uart_hal[port];
    uart_hal_set_mode(hal, rs485_enabled ? UART_MODE_RS485_HALF_DUPLEX : UART_MODE_UART);
    uart_rs485[port] = rs485_enabled;
    uart_hal_set_rxfifo_full_thr(hal, rx_full);
    uart_hal_set_rx_timeout(hal, rx_timeout);
    return 1;
}

// In the ISR: what raised it, cleared.
uint32_t urt_uart_take_causes(unsigned port)
{
    uart_hal_context_t *hal = &uart_hal[port];
    uint32_t status = uart_hal_get_intsts_mask(hal);
    uint32_t done = status & UART_INTR_TX_DONE;
    uart_hal_clr_intsts_mask(hal, status & ~done);
    uint32_t causes = 0;
    if (status & UART_INTR_RXFIFO_FULL)
        causes |= URT_UART_RX;
    if (status & UART_INTR_RXFIFO_TOUT)
        causes |= URT_UART_RX | URT_UART_TIMEOUT;
    if (status & UART_INTR_TXFIFO_EMPTY)
        causes |= URT_UART_TX;
    if (status & UART_INTR_PARITY_ERR)
        causes |= URT_UART_PARITY;
    if (status & UART_INTR_FRAM_ERR)
        causes |= URT_UART_FRAMING;
    if (status & UART_INTR_RXFIFO_OVF)
    {
        causes |= URT_UART_OVERFLOW;
        uart_hal_rxfifo_rst(hal);
    }
    if (status & UART_INTR_BRK_DET)
        causes |= URT_UART_BREAK;
    // a TX_DONE before the line is idle is handled on the next one
    if (done && uart_hal_is_tx_idle(hal))
    {
        uart_hal_clr_intsts_mask(hal, UART_INTR_TX_DONE);
        uart_hal_disable_intr_mask(hal, UART_INTR_TX_DONE);
        if (uart_rs485[port])
        {
            uart_hal_rxfifo_rst(hal);
            uart_hal_set_rts(hal, 1);
        }
        causes |= URT_UART_TX_DONE;
    }
    return causes;
}

uint32_t urt_uart_rx_len(unsigned port)
{
    return uart_hal_get_rxfifo_len(&uart_hal[port]);
}

uint32_t urt_uart_rx_read(unsigned port, uint8_t *buf, uint32_t len)
{
    int n = (int)len;
    uart_hal_read_rxfifo(&uart_hal[port], buf, &n);
    return (uint32_t)n;
}

uint32_t urt_uart_tx_room(unsigned port)
{
    return uart_hal_get_txfifo_len(&uart_hal[port]);
}

// Interrupts are off. A stale TX_DONE would release RTS under the new transmission, so it is cleared first.
uint32_t urt_uart_tx_write(unsigned port, const uint8_t *buf, uint32_t len)
{
    uart_hal_context_t *hal = &uart_hal[port];
    if (uart_rs485[port])
    {
        uart_hal_set_rts(hal, 0);
        uart_hal_clr_intsts_mask(hal, UART_INTR_TX_DONE);
        uart_hal_ena_intr_mask(hal, UART_INTR_TX_DONE);
    }
    uint32_t written = 0;
    uart_hal_write_txfifo(hal, buf, len, &written);
    return written;
}

void urt_uart_tx_irq(unsigned port, bool enable)
{
    if (enable)
        uart_hal_ena_intr_mask(&uart_hal[port], UART_INTR_TXFIFO_EMPTY);
    else
        uart_hal_disable_intr_mask(&uart_hal[port], UART_INTR_TXFIFO_EMPTY);
}

bool urt_uart_tx_idle(unsigned port)
{
    return uart_hal_is_tx_idle(&uart_hal[port]);
}

uint32_t urt_uart_fifo_len(unsigned port)
{
    return UART_HW_FIFO_LEN(port);
}

// -- Radio turns --
//
// An access point listens all the time, and so does the 802.15.4 receiver. ESP-IDF gives the one radio to 802.15.4, and
// the access point then hears nobody. While both run, they take turns, each shorter than the other's senders go on
// resending.
//
// Only the timer callback changes the radio. With tickless idle, sleep and receive could block, and sleep is called here
// with interrupts off.

#if CONFIG_ESP_WIFI_ENABLED && CONFIG_IEEE802154_ENABLED && CONFIG_FREERTOS_UNICORE && !CONFIG_FREERTOS_USE_TICKLESS_IDLE
#include "esp_ieee802154.h"
#include "soc/ieee802154_struct.h"

enum { URT_TURN_WIFI_US = 4000, URT_TURN_WPAN_US = 6000, URT_TURN_BUSY_US = 500 };

// What the radio reports, undocumented, while it listens and owes nobody an acknowledgement. The driver calls the 140 us
// before it sends one listening too, and can assert if it is put to sleep then.
enum { URT_WPAN_LISTENS = 0x50205 };

static esp_timer_handle_t urt_turn_timer;
static portMUX_TYPE urt_turn_lock = portMUX_INITIALIZER_UNLOCKED;
static volatile bool urt_turn_ap;
static volatile bool urt_turn_wpan;
static bool urt_turn_is_wifi;

static void urt_turn(void *arg)
{
    (void)arg;
    uint64_t next = URT_TURN_BUSY_US;
    if (urt_turn_is_wifi)
    {
        // A transmit during the Wi-Fi turn has already woken the receiver.
        if (esp_ieee802154_get_state() == ESP_IEEE802154_RADIO_SLEEP)
            esp_ieee802154_receive();
        urt_turn_is_wifi = false;
        // Up to 4 ms more, or regular traffic could keep landing in the wrong turn.
        next = URT_TURN_WPAN_US + (esp_random() & 4095);
    }
    else if (urt_turn_ap)
    {
        // With interrupts off, all that can happen between the check and the sleep is that a frame begins. It is then lost
        // as a whole, as if it had come during the Wi-Fi turn, and its sender resends it.
        portENTER_CRITICAL(&urt_turn_lock);
        if (esp_ieee802154_get_state() == ESP_IEEE802154_RADIO_RECEIVE && IEEE802154.txrx_status.val == URT_WPAN_LISTENS
            && IEEE802154.rx_status.rx_state == 0)
        {
            esp_ieee802154_sleep();
            urt_turn_is_wifi = true;
            next = URT_TURN_WIFI_US;
        }
        portEXIT_CRITICAL(&urt_turn_lock);
    }
    if (urt_turn_ap && urt_turn_wpan)
        esp_timer_start_once(urt_turn_timer, next);
}

// Starting a timer that still runs fails, and the callback then sees the new state by itself.
static void urt_turns_start(void)
{
    if (urt_turn_ap && urt_turn_wpan)
        esp_timer_start_once(urt_turn_timer, URT_TURN_WPAN_US);
}

static void urt_turns_ap(bool on)
{
    urt_turn_ap = on;
    urt_turns_start();
}

static bool urt_turns_wpan_begin(void)
{
    const esp_timer_create_args_t args = { .callback = urt_turn, .name = "radio_turn" };
    if (!urt_turn_timer && esp_timer_create(&args, &urt_turn_timer) != ESP_OK)
        return false;
    urt_turn_wpan = true;
    urt_turns_start();
    return true;
}

static void urt_turns_wpan_end(void)
{
    urt_turn_wpan = false;
    esp_timer_stop_blocking(urt_turn_timer, portMAX_DELAY);
    urt_turn_is_wifi = false;
}
#else
static inline void urt_turns_ap(bool on) { (void)on; }
static inline bool urt_turns_wpan_begin(void) { return true; }
static inline void urt_turns_wpan_end(void) {}
#endif

// USB-Serial-JTAG: the main loop moves the FIFOs and the ISR only latches causes. While the port is open it owns the IN
// FIFO, so console writes from any task land in a ring it drains between packets.

#if SOC_USB_SERIAL_JTAG_SUPPORTED

#include "hal/usb_serial_jtag_ll.h"
#include "soc/usb_serial_jtag_reg.h"
#include "soc/interrupts.h"
#include "soc/soc.h"
#include "esp_private/periph_ctrl.h"

enum { URT_USJ_SOF = 1, URT_USJ_IN_EMPTY = 2, URT_USJ_OUT_RECV = 4, URT_USJ_BUS_RESET = 8 };

extern void urt_usj_ready(void);

static portMUX_TYPE usj_lock = portMUX_INITIALIZER_UNLOCKED;
static intr_handle_t usj_intr;
static _Atomic uint32_t usj_causes;

static uint32_t usj_ll_mask(uint32_t causes)
{
    return (causes & URT_USJ_SOF ? USB_SERIAL_JTAG_INTR_SOF : 0) |
           (causes & URT_USJ_IN_EMPTY ? USB_SERIAL_JTAG_INTR_SERIAL_IN_EMPTY : 0) |
           (causes & URT_USJ_OUT_RECV ? USB_SERIAL_JTAG_INTR_SERIAL_OUT_RECV_PKT : 0) |
           (causes & URT_USJ_BUS_RESET ? USB_SERIAL_JTAG_INTR_BUS_RESET : 0);
}

// SOF and IN_EMPTY are one-shot: the port asks again for the next one.
static void urt_usj_isr(void *arg)
{
    portENTER_CRITICAL_ISR(&usj_lock);
    uint32_t st = usb_serial_jtag_ll_get_intsts_mask();
    usb_serial_jtag_ll_clr_intsts_mask(st);
    uint32_t causes = (st & USB_SERIAL_JTAG_INTR_SOF ? URT_USJ_SOF : 0) |
                      (st & USB_SERIAL_JTAG_INTR_SERIAL_IN_EMPTY ? URT_USJ_IN_EMPTY : 0) |
                      (st & USB_SERIAL_JTAG_INTR_SERIAL_OUT_RECV_PKT ? URT_USJ_OUT_RECV : 0) |
                      (st & USB_SERIAL_JTAG_INTR_BUS_RESET ? URT_USJ_BUS_RESET : 0);
    usb_serial_jtag_ll_disable_intr_mask(usj_ll_mask(causes & (URT_USJ_SOF | URT_USJ_IN_EMPTY)));
    portEXIT_CRITICAL_ISR(&usj_lock);
    if (causes)
    {
        atomic_fetch_or(&usj_causes, causes);
        urt_usj_ready();
    }
}

#if CONFIG_ESP_CONSOLE_USB_SERIAL_JTAG
static uint8_t usj_stdio[256];
static uint16_t usj_stdio_head, usj_stdio_len;
static bool usj_stdio_open;

// A write that finds the ring full loses what does not fit, as a console with no host reading does.
static bool urt_usj_stdio_put(const void *data, size_t size)
{
    portENTER_CRITICAL_SAFE(&usj_lock);
    bool open = usj_stdio_open;
    for (size_t i = 0; open && i < size && usj_stdio_len < sizeof(usj_stdio); ++i, ++usj_stdio_len)
        usj_stdio[(usj_stdio_head + usj_stdio_len) % sizeof(usj_stdio)] = ((const uint8_t *)data)[i];
    portEXIT_CRITICAL_SAFE(&usj_lock);
    if (open)
        urt_usj_ready();
    return open;
}

uint32_t urt_usj_stdio_take(uint8_t *buf, uint32_t max)
{
    portENTER_CRITICAL(&usj_lock);
    uint32_t n = usj_stdio_len < max ? usj_stdio_len : max;
    for (uint32_t i = 0; i < n; ++i)
        buf[i] = usj_stdio[(usj_stdio_head + i) % sizeof(usj_stdio)];
    usj_stdio_head = (usj_stdio_head + n) % sizeof(usj_stdio);
    usj_stdio_len -= n;
    portEXIT_CRITICAL(&usj_lock);
    return n;
}

static void usj_stdio_capture(bool open)
{
    portENTER_CRITICAL(&usj_lock);
    usj_stdio_open = open;
    usj_stdio_head = usj_stdio_len = 0;
    portEXIT_CRITICAL(&usj_lock);
}
#else
static bool urt_usj_stdio_put(const void *data, size_t size) { return false; }
uint32_t urt_usj_stdio_take(uint8_t *buf, uint32_t max) { return 0; }
static void usj_stdio_capture(bool open) {}
#endif

int urt_usj_open(void)
{
    if (usj_intr)
        return 0;
    PERIPH_RCC_ATOMIC() {
        if (!usb_serial_jtag_ll_module_is_enabled())
            usb_serial_jtag_ll_enable_bus_clock(true);
    }
    usb_serial_jtag_ll_disable_intr_mask(USB_SERIAL_JTAG_LL_INTR_MASK);
    usb_serial_jtag_ll_clr_intsts_mask(USB_SERIAL_JTAG_INTR_SOF | USB_SERIAL_JTAG_INTR_BUS_RESET);
    atomic_store(&usj_causes, 0);
    if (esp_intr_alloc(ETS_USB_SERIAL_JTAG_INTR_SOURCE, 0, urt_usj_isr, NULL, &usj_intr) != ESP_OK)
    {
        usj_intr = NULL;
        return 0;
    }
    usb_serial_jtag_ll_ena_intr_mask(USB_SERIAL_JTAG_INTR_SOF | USB_SERIAL_JTAG_INTR_SERIAL_OUT_RECV_PKT | USB_SERIAL_JTAG_INTR_BUS_RESET);
    usj_stdio_capture(true);
    return 1;
}

// The ROM's and the IDF console's direct writes resume, and the pads are the host's to see again.
void urt_usj_close(void)
{
    if (!usj_intr)
        return;
    usj_stdio_capture(false);
    portENTER_CRITICAL(&usj_lock);
    usb_serial_jtag_ll_disable_intr_mask(USB_SERIAL_JTAG_LL_INTR_MASK);
    portEXIT_CRITICAL(&usj_lock);
    esp_intr_free(usj_intr);
    usj_intr = NULL;
    usb_serial_jtag_ll_phy_disable_pull_override();
}

uint32_t urt_usj_take_causes(void)
{
    return atomic_exchange(&usj_causes, 0);
}

void urt_usj_irq_enable(uint32_t causes)
{
    portENTER_CRITICAL(&usj_lock);
    usb_serial_jtag_ll_clr_intsts_mask(usj_ll_mask(causes & URT_USJ_SOF));
    usb_serial_jtag_ll_ena_intr_mask(usj_ll_mask(causes));
    portEXIT_CRITICAL(&usj_lock);
}

uint32_t urt_usj_read(uint8_t *buf, uint32_t len)
{
    return usb_serial_jtag_ll_read_rxfifo(buf, len);
}

uint32_t urt_usj_write(const uint8_t *buf, uint32_t len)
{
    return usb_serial_jtag_ll_write_txfifo(buf, len);
}

void urt_usj_flush(void)
{
    usb_serial_jtag_ll_txfifo_flush();
}

bool urt_usj_writable(void)
{
    return usb_serial_jtag_ll_txfifo_writable();
}

bool urt_usj_readable(void)
{
    return usb_serial_jtag_ll_rxfifo_data_available();
}

uint32_t urt_usj_frame(void)
{
    return REG_GET_FIELD(USB_SERIAL_JTAG_FRAM_NUM_REG, USB_SERIAL_JTAG_SOF_FRAME_INDEX);
}

// Without its D+ pull-up the port looks unplugged to the host.
void urt_usj_attach(bool attach)
{
    if (attach)
    {
        usb_serial_jtag_ll_phy_disable_pull_override();
        return;
    }
    usb_serial_jtag_pull_override_vals_t detached = { 0 };
    usb_serial_jtag_ll_phy_enable_pull_override(&detached);
}

#else
static bool urt_usj_stdio_put(const void *data, size_t size) { return false; }
#endif // SOC_USB_SERIAL_JTAG_SUPPORTED

// -- WiFi wrappers --

#if CONFIG_ESP_WIFI_ENABLED
#if CONFIG_ESP_COEX_SW_COEXIST_ENABLE && CONFIG_SOC_IEEE802154_SUPPORTED
#include "esp_coexist.h"
#endif
#include "esp_wifi.h"
#include "esp_private/wifi.h"
#include "esp_event.h"
#include "esp_mac.h"

static int urt_wifi_refcount;

#ifdef OW_USE_LWIP
#include "esp_netif.h"

static esp_netif_t *urt_wifi_netif_sta;
static esp_netif_t *urt_wifi_netif_ap;
#endif

typedef void (*urt_wifi_event_cb_t)(int event_id, void *data, int data_len);

static urt_wifi_event_cb_t urt_wifi_sta_cb;
static urt_wifi_event_cb_t urt_wifi_ap_cb;

static void urt_wifi_event_handler(void *arg, esp_event_base_t base, int32_t event_id, void *event_data)
{
    if (base == WIFI_EVENT)
    {
        int data_len = 0;
        if (event_id == WIFI_EVENT_STA_DISCONNECTED && event_data)
            data_len = ((wifi_event_sta_disconnected_t *)event_data)->reason;

        switch (event_id)
        {
        case WIFI_EVENT_STA_CONNECTED:
        case WIFI_EVENT_STA_DISCONNECTED:
        case WIFI_EVENT_STA_START:
        case WIFI_EVENT_STA_STOP:
            if (urt_wifi_sta_cb)
                urt_wifi_sta_cb(event_id, event_data, data_len);
            break;

        case WIFI_EVENT_AP_START:
        case WIFI_EVENT_AP_STOP:
            urt_turns_ap(event_id == WIFI_EVENT_AP_START);
            __attribute__((fallthrough));
        case WIFI_EVENT_AP_STACONNECTED:
        case WIFI_EVENT_AP_STADISCONNECTED:
            if (urt_wifi_ap_cb)
                urt_wifi_ap_cb(event_id, event_data, 0);
            break;
        }
    }
#ifdef OW_USE_LWIP
    else if (base == IP_EVENT)
    {
        if (event_id == IP_EVENT_STA_GOT_IP && urt_wifi_sta_cb)
            urt_wifi_sta_cb(event_id, event_data, 0);
    }
#endif
}

int urt_wifi_init(void)
{
    if (urt_wifi_refcount++ > 0)
        return 0;

    wifi_init_config_t cfg = WIFI_INIT_CONFIG_DEFAULT();
    esp_err_t err = esp_wifi_init(&cfg);
    if (err != ESP_OK)
    {
        urt_wifi_refcount--;
        return (int)err;
    }
#if CONFIG_ESP_COEX_SW_COEXIST_ENABLE && CONFIG_SOC_IEEE802154_SUPPORTED
    // Without this Wi-Fi hears nothing while Bluetooth is off, even if the 802.15.4 radio is unused.
    esp_coex_wifi_i154_enable();
#endif

    esp_event_handler_register(WIFI_EVENT, ESP_EVENT_ANY_ID, &urt_wifi_event_handler, NULL);
    return 0;
}

// Each role creates its netif before RX callbacks fire, so esp_netif_receive() has a valid target.
void urt_wifi_netif_sta_up(void)
{
#ifdef OW_USE_LWIP
    if (!urt_wifi_netif_sta)
        urt_wifi_netif_sta = esp_netif_create_default_wifi_sta();
    esp_event_handler_register(IP_EVENT, IP_EVENT_STA_GOT_IP, &urt_wifi_event_handler, NULL);
#endif
}

void urt_wifi_netif_sta_down(void)
{
#ifdef OW_USE_LWIP
    if (urt_wifi_netif_sta)
    {
        esp_netif_destroy(urt_wifi_netif_sta);
        urt_wifi_netif_sta = NULL;
    }
#endif
}

void urt_wifi_netif_ap_up(void)
{
#ifdef OW_USE_LWIP
    if (!urt_wifi_netif_ap)
        urt_wifi_netif_ap = esp_netif_create_default_wifi_ap();
#endif
}

void urt_wifi_netif_ap_down(void)
{
#ifdef OW_USE_LWIP
    if (urt_wifi_netif_ap)
    {
        esp_netif_destroy(urt_wifi_netif_ap);
        urt_wifi_netif_ap = NULL;
    }
#endif
}

void urt_wifi_deinit(void)
{
    if (--urt_wifi_refcount > 0)
        return;

    esp_wifi_stop();
    esp_wifi_deinit();
}

int urt_wifi_sta_config(const char *ssid, const char *password, const uint8_t *bssid)
{
    wifi_config_t cfg = {0};
    if (ssid)
    {
        size_t len = strlen(ssid);
        if (len > sizeof(cfg.sta.ssid) - 1) len = sizeof(cfg.sta.ssid) - 1;
        memcpy(cfg.sta.ssid, ssid, len);
    }
    if (password)
    {
        size_t len = strlen(password);
        if (len > sizeof(cfg.sta.password) - 1) len = sizeof(cfg.sta.password) - 1;
        memcpy(cfg.sta.password, password, len);
    }
    if (bssid)
    {
        memcpy(cfg.sta.bssid, bssid, 6);
        cfg.sta.bssid_set = true;
    }

    return esp_wifi_set_config(WIFI_IF_STA, &cfg) == ESP_OK ? 1 : 0;
}

int urt_wifi_ap_config(const char *ssid, const char *password, uint8_t channel, uint8_t max_conn, uint8_t hidden)
{
    wifi_config_t cfg = {0};
    if (ssid)
    {
        size_t len = strlen(ssid);
        if (len > sizeof(cfg.ap.ssid) - 1) len = sizeof(cfg.ap.ssid) - 1;
        memcpy(cfg.ap.ssid, ssid, len);
        cfg.ap.ssid_len = (uint8_t)len;
    }
    if (password)
    {
        size_t len = strlen(password);
        if (len > sizeof(cfg.ap.password) - 1) len = sizeof(cfg.ap.password) - 1;
        memcpy(cfg.ap.password, password, len);
        cfg.ap.authmode = (len > 0) ? WIFI_AUTH_WPA2_PSK : WIFI_AUTH_OPEN;
    }
    else
        cfg.ap.authmode = WIFI_AUTH_OPEN;

    cfg.ap.channel = channel;
    cfg.ap.max_connection = max_conn > 0 ? max_conn : 4;
    cfg.ap.ssid_hidden = hidden;

    return esp_wifi_set_config(WIFI_IF_AP, &cfg) == ESP_OK ? 1 : 0;
}

int urt_wifi_ap_set_max_clients(uint8_t max_conn)
{
    wifi_config_t cfg = {0};

    if (esp_wifi_get_config(WIFI_IF_AP, &cfg) != ESP_OK)
        return 0;

    cfg.ap.max_connection = max_conn > 0 ? max_conn : 4;
    return esp_wifi_set_config(WIFI_IF_AP, &cfg) == ESP_OK ? 1 : 0;
}

int urt_wifi_sta_get_ap_info(uint8_t *bssid, int *rssi)
{
    wifi_ap_record_t record;
    if (esp_wifi_sta_get_ap_info(&record) != ESP_OK)
        return 0;

    if (bssid)
        memcpy(bssid, record.bssid, sizeof(record.bssid));
    if (rssi)
        *rssi = record.rssi;
    return 1;
}

// Ethernet frame RX callbacks -- one per netif (STA=0, AP=1).
// esp_wifi_internal_reg_rxcb gives us raw Ethernet frames before lwIP,
// so the bridge/routing layer sees all traffic.

// Return non-zero when the callback retains eb and assumes responsibility for
// releasing it with urt_wifi_free_rx_buffer().
typedef int (*urt_wifi_rx_cb_t)(const uint8_t *data, int len, int iface, void *eb);

static urt_wifi_rx_cb_t urt_wifi_rx_callback;

static esp_err_t urt_wifi_sta_rx(void *buffer, uint16_t len, void *eb)
{
    int retained = 0;
    if (urt_wifi_rx_callback)
        retained = urt_wifi_rx_callback((const uint8_t *)buffer, len, 0, eb);
#ifdef OW_USE_LWIP
    (void)retained;
    return esp_netif_receive(urt_wifi_netif_sta, buffer, len, eb);
#else
    if (eb && !retained)
        esp_wifi_internal_free_rx_buffer(eb);
    return ESP_OK;
#endif
}

static esp_err_t urt_wifi_ap_rx(void *buffer, uint16_t len, void *eb)
{
    int retained = 0;
    if (urt_wifi_rx_callback)
        retained = urt_wifi_rx_callback((const uint8_t *)buffer, len, 1, eb);
#ifdef OW_USE_LWIP
    (void)retained;
    return esp_netif_receive(urt_wifi_netif_ap, buffer, len, eb);
#else
    if (eb && !retained)
        esp_wifi_internal_free_rx_buffer(eb);
    return ESP_OK;
#endif
}

void urt_wifi_free_rx_buffer(void *eb)
{
    if (eb)
        esp_wifi_internal_free_rx_buffer(eb);
}

int urt_wifi_set_rx_callback(urt_wifi_rx_cb_t cb)
{
    urt_wifi_rx_callback = cb;
    esp_err_t err;
    err = esp_wifi_internal_reg_rxcb(WIFI_IF_STA, cb ? &urt_wifi_sta_rx : NULL);
    if (err != ESP_OK)
        return 0;
    err = esp_wifi_internal_reg_rxcb(WIFI_IF_AP, cb ? &urt_wifi_ap_rx : NULL);
    return err == ESP_OK ? 1 : 0;
}

void urt_wifi_set_sta_callback(urt_wifi_event_cb_t cb)
{
    urt_wifi_sta_cb = cb;
}

void urt_wifi_set_ap_callback(urt_wifi_event_cb_t cb)
{
    urt_wifi_ap_cb = cb;
}

// Promiscuous (monitor) mode wrappers. ESP-IDF's promiscuous mode coexists
// with STA/AP -- the radio's channel is what they all share. The callback
// fires for every 802.11 frame the radio decodes, including frames with
// FCS errors when the FCSFAIL filter bit is set.

typedef void (*urt_wifi_promisc_cb_t)(int type, int rssi, int channel, int rate, int fcs_fail, int len, const uint8_t *payload);

static urt_wifi_promisc_cb_t urt_wifi_promisc_callback;

static void urt_wifi_promisc_trampoline(void *buf, wifi_promiscuous_pkt_type_t type)
{
    // ESP-IDF reports WIFI_PKT_MISC with metadata but no payload.
    if (!urt_wifi_promisc_callback || !buf || type == WIFI_PKT_MISC)
        return;
    const wifi_promiscuous_pkt_t *pkt = (const wifi_promiscuous_pkt_t *)buf;
    const wifi_pkt_rx_ctrl_t *rx = &pkt->rx_ctrl;
    urt_wifi_promisc_callback((int)type, (int)rx->rssi, (int)rx->channel, (int)rx->rate, (int)rx->rx_state, (int)rx->sig_len, pkt->payload);
}

void urt_wifi_set_promiscuous_callback(urt_wifi_promisc_cb_t cb)
{
    urt_wifi_promisc_callback = cb;
    esp_wifi_set_promiscuous_rx_cb(cb ? &urt_wifi_promisc_trampoline : NULL);
}

int urt_wifi_set_promiscuous(int enable, uint32_t filter_mask)
{
    if (enable)
    {
        wifi_promiscuous_filter_t filt = { .filter_mask = filter_mask };
        esp_wifi_set_promiscuous_filter(&filt);
    }
    return esp_wifi_set_promiscuous(enable ? true : false) == ESP_OK ? 1 : 0;
}

int urt_wifi_set_channel(int primary, int secondary)
{
    return esp_wifi_set_channel((uint8_t)primary, (wifi_second_chan_t)secondary) == ESP_OK ? 1 : 0;
}

// Inject a raw 802.11 frame. ifx selects WIFI_IF_STA (0) or WIFI_IF_AP (1).
// en_sys_seq=true lets the MAC fill the sequence number; the caller can
// still set destination/source MACs and frame control. Used by monitor-mode
// injection paths.
int urt_wifi_raw_tx(int ifx, const uint8_t *frame, int len, int en_sys_seq)
{
    return esp_wifi_80211_tx((wifi_interface_t)ifx, frame, len, en_sys_seq ? true : false) == ESP_OK ? 1 : 0;
}
#else // !CONFIG_ESP_WIFI_ENABLED

typedef void (*urt_wifi_event_cb_t)(int, void *, int);
typedef void (*urt_wifi_rx_cb_t)(const uint8_t *, int, int);
typedef void (*urt_wifi_promisc_cb_t)(int, int, int, int, int, int, const uint8_t *);

int urt_wifi_init(void) { return -1; }
void urt_wifi_deinit(void) {}
void urt_wifi_netif_sta_up(void) {}
void urt_wifi_netif_sta_down(void) {}
void urt_wifi_netif_ap_up(void) {}
void urt_wifi_netif_ap_down(void) {}
int urt_wifi_sta_config(const char *s, const char *p, const uint8_t *b) { (void)s;(void)p;(void)b; return 0; }
int urt_wifi_ap_config(const char *s, const char *p, uint8_t c, uint8_t m, uint8_t h) { (void)s;(void)p;(void)c;(void)m;(void)h; return 0; }
int urt_wifi_ap_set_max_clients(uint8_t m) { (void)m; return 0; }
int urt_wifi_sta_get_ap_info(uint8_t *b, int *r) { (void)b; (void)r; return 0; }
int urt_wifi_set_rx_callback(urt_wifi_rx_cb_t cb) { (void)cb; return 0; }
void urt_wifi_set_sta_callback(urt_wifi_event_cb_t cb) { (void)cb; }
void urt_wifi_set_ap_callback(urt_wifi_event_cb_t cb) { (void)cb; }
int urt_wifi_set_promiscuous(int enable, uint32_t filter_mask) { (void)enable;(void)filter_mask; return 0; }
void urt_wifi_set_promiscuous_callback(urt_wifi_promisc_cb_t cb) { (void)cb; }
int urt_wifi_set_channel(int p, int s) { (void)p;(void)s; return 0; }
int urt_wifi_raw_tx(int ifx, const uint8_t *frame, int len, int en) { (void)ifx;(void)frame;(void)len;(void)en; return 0; }

#endif // CONFIG_ESP_WIFI_ENABLED

// -- IEEE 802.15.4 radio wrappers --

typedef void (*urt_wpan_rx_cb_t)(const uint8_t *frame, int8_t rssi, uint8_t lqi, uint8_t channel, int pending);
typedef void (*urt_wpan_tx_cb_t)(int error, const uint8_t *ack, int8_t rssi, uint8_t lqi, uint8_t channel);

#if CONFIG_IEEE802154_ENABLED
#include "esp_ieee802154.h"

static urt_wpan_rx_cb_t urt_wpan_rx_cb;
static urt_wpan_tx_cb_t urt_wpan_tx_cb;

// Raising the priority relies on masking the radio interrupt, so it needs a single core and a transmit that cannot block.
#if CONFIG_ESP_COEX_SW_COEXIST_ENABLE && CONFIG_FREERTOS_UNICORE && !CONFIG_FREERTOS_USE_TICKLESS_IDLE
static portMUX_TYPE urt_wpan_tx_lock = portMUX_INITIALIZER_UNLOCKED;

static void IRAM_ATTR urt_wpan_tx_priority(bool transmitting)
{
    esp_ieee802154_coex_config_t coex = { .idle = IEEE802154_IDLE, .txrx = transmitting ? IEEE802154_HIGH : IEEE802154_LOW, .txrx_at = IEEE802154_MIDDLE };
    esp_ieee802154_set_coex_config(coex);
}

static esp_err_t urt_wpan_submit(const uint8_t *frame, bool cca)
{
    // The radio interrupt restarts receive at whatever priority is stored, so it must not run before the transmit starts.
    taskENTER_CRITICAL(&urt_wpan_tx_lock);
    urt_wpan_tx_priority(true);
    esp_err_t err = esp_ieee802154_transmit(frame, cca);
    if (err != ESP_OK)
        urt_wpan_tx_priority(false);
    taskEXIT_CRITICAL(&urt_wpan_tx_lock);
    return err;
}
#else
static inline void urt_wpan_tx_priority(bool transmitting) { (void)transmitting; }
static inline esp_err_t urt_wpan_submit(const uint8_t *frame, bool cca) { return esp_ieee802154_transmit(frame, cca); }
#endif

// Release the driver buffer after D has copied it.
static void IRAM_ATTR urt_wpan_rx_done(uint8_t *frame, esp_ieee802154_frame_info_t *info)
{
    if (urt_wpan_rx_cb)
        urt_wpan_rx_cb(frame, info->rssi, info->lqi, info->channel, info->pending ? 1 : 0);
    esp_ieee802154_receive_handle_done(frame);
}

static void IRAM_ATTR urt_wpan_tx_done(const uint8_t *frame, const uint8_t *ack, esp_ieee802154_frame_info_t *info)
{
    (void)frame;
    urt_wpan_tx_priority(false);
    if (urt_wpan_tx_cb)
        urt_wpan_tx_cb(ESP_IEEE802154_TX_ERR_NONE, ack, ack ? info->rssi : 0, ack ? info->lqi : 0, ack ? info->channel : 0);
    if (ack)
        esp_ieee802154_receive_handle_done(ack);
}

static void IRAM_ATTR urt_wpan_tx_failed(const uint8_t *frame, esp_ieee802154_tx_error_t error)
{
    (void)frame;
    urt_wpan_tx_priority(false);
    if (urt_wpan_tx_cb)
        urt_wpan_tx_cb((int)error, NULL, 0, 0, 0);
}

int urt_wpan_enable(urt_wpan_rx_cb_t rx, urt_wpan_tx_cb_t tx)
{
    urt_wpan_rx_cb = rx;
    urt_wpan_tx_cb = tx;
    esp_ieee802154_event_cb_list_t cbs = {
        .rx_done_cb = urt_wpan_rx_done,
        .tx_done_cb = urt_wpan_tx_done,
        .tx_failed_cb = urt_wpan_tx_failed,
    };
    if (esp_ieee802154_event_callback_list_register(cbs) != ESP_OK)
        return -1;
    if (esp_ieee802154_enable() != ESP_OK) {
        esp_ieee802154_event_callback_list_unregister();
        return -1;
    }
    if (!urt_turns_wpan_begin()) {
        esp_ieee802154_disable();
        esp_ieee802154_event_callback_list_unregister();
        return -1;
    }
    return 0;
}

int urt_wpan_transmit(const uint8_t *frame, bool cca)
{
    return urt_wpan_submit(frame, cca) == ESP_OK ? 0 : -1;
}

void urt_wpan_disable(void)
{
    urt_turns_wpan_end();
    // Disabled while it listens, the receiver would go on holding the radio.
    esp_ieee802154_sleep();
    esp_ieee802154_disable();
    urt_wpan_tx_priority(false);
    esp_ieee802154_event_callback_list_unregister();
    urt_wpan_rx_cb = NULL;
    urt_wpan_tx_cb = NULL;
}
#else // !CONFIG_IEEE802154_ENABLED
int urt_wpan_enable(urt_wpan_rx_cb_t rx, urt_wpan_tx_cb_t tx) { (void)rx; (void)tx; return -1; }
int urt_wpan_transmit(const uint8_t *frame, bool cca) { (void)frame; (void)cca; return -1; }
void urt_wpan_disable(void) {}
#endif // CONFIG_IEEE802154_ENABLED

// -- Ethernet (EMAC) wrappers --
//
// eth_esp32_emac_config_t has target-conditional members and a per-target default
// initialiser, so the struct is assembled here and D passes urt_eth_config_t.

#ifdef OW_USE_ETHERNET
#include "esp_eth.h"
#include "esp_event.h"
#include "hal/emac_hal.h"
#include "hal/emac_ll.h"

enum { OW_ETH_IF_DEFAULT, OW_ETH_IF_RMII, OW_ETH_IF_RGMII };
enum { OW_ETH_CLK_DEFAULT, OW_ETH_CLK_EXTERNAL, OW_ETH_CLK_OUTPUT };
enum { OW_ETH_PHY_GENERIC, OW_ETH_PHY_YT8531 };

typedef struct
{
    uint8_t phy;
    int8_t phy_addr;
    int8_t mdc_gpio;
    int8_t mdio_gpio;
    int8_t phy_reset_gpio;
    uint8_t phy_interface;
    uint8_t clock_mode;
    int8_t clock_gpio;
    int8_t clock_loopback_gpio;
    int8_t data_gpio[12];
    bool promiscuous;
    bool flow_control;
    bool timestamp;
    bool tx_checksum;
} urt_eth_config_t;

typedef void (*urt_eth_rx_cb_t)(uint8_t *buffer, uint32_t length, uint32_t seconds, uint32_t nanoseconds, int has_timestamp);
typedef void (*urt_eth_link_cb_t)(int up);

static esp_eth_handle_t urt_eth_handle;
static esp_eth_mac_t *urt_eth_mac;
static esp_eth_phy_t *urt_eth_phy;
static urt_eth_rx_cb_t urt_eth_rx_cb;
static urt_eth_link_cb_t urt_eth_link_cb;
static bool urt_eth_timestamps;
static bool urt_eth_inserting_checksum;

// The callee owns buffer and releases it through urt_eth_free.
static esp_err_t urt_eth_input(esp_eth_handle_t handle, uint8_t *buffer, uint32_t length, void *priv, void *info)
{
    eth_mac_time_t *ts = urt_eth_timestamps ? (eth_mac_time_t *)info : NULL;
    if (urt_eth_rx_cb)
        urt_eth_rx_cb(buffer, length, ts ? ts->seconds : 0, ts ? ts->nanoseconds : 0, ts != NULL);
    else
        free(buffer);
    return ESP_OK;
}

static void urt_eth_event(void *arg, esp_event_base_t base, int32_t id, void *data)
{
    if (!urt_eth_link_cb)
        return;
    if (id == ETHERNET_EVENT_CONNECTED)
        urt_eth_link_cb(1);
    else if (id == ETHERNET_EVENT_DISCONNECTED || id == ETHERNET_EVENT_STOP)
        urt_eth_link_cb(0);
}

static bool urt_eth_pins_given(const int8_t *pins, int count)
{
    for (int i = 0; i < count; ++i)
        if (pins[i] < 0)
            return false;
    return true;
}

static bool urt_eth_phy_ext_update(uint32_t ext_reg, uint32_t clear, uint32_t set)
{
    uint32_t value = ext_reg;
    esp_eth_phy_reg_rw_data_t reg = { .reg_addr = 0x1E, .reg_value_p = &value };
    if (esp_eth_ioctl(urt_eth_handle, ETH_CMD_WRITE_PHY_REG, &reg) != ESP_OK)
        return false;
    reg.reg_addr = 0x1F;
    if (esp_eth_ioctl(urt_eth_handle, ETH_CMD_READ_PHY_REG, &reg) != ESP_OK)
        return false;
    value = (value & ~clear) | set;
    return esp_eth_ioctl(urt_eth_handle, ETH_CMD_WRITE_PHY_REG, &reg) == ESP_OK;
}

// The YT8531 comes out of hardware reset with autonegotiation off, which its datasheet does
// not say, and RGMII needs ~2ns on both clocks: rxc_dly_en, and 13 x 150ps on each tx_delay_sel.
static bool urt_eth_phy_yt8531_init(void)
{
    bool autonegotiate = true;
    return esp_eth_ioctl(urt_eth_handle, ETH_CMD_S_AUTONEGO, &autonegotiate) == ESP_OK &&
           urt_eth_phy_ext_update(0xA001, 0, 1u << 8) &&
           urt_eth_phy_ext_update(0xA003, 0xFF, (13u << 4) | 13u);
}

int urt_eth_close(void)
{
    if (urt_eth_handle)
    {
        esp_eth_stop(urt_eth_handle);
        esp_event_handler_unregister(ETH_EVENT, ESP_EVENT_ANY_ID, &urt_eth_event);
        if (esp_eth_driver_uninstall(urt_eth_handle) != ESP_OK)
            return -1;
        urt_eth_handle = NULL;
    }
    if (urt_eth_phy)
        urt_eth_phy->del(urt_eth_phy);
    if (urt_eth_mac)
        urt_eth_mac->del(urt_eth_mac);
    urt_eth_phy = NULL;
    urt_eth_mac = NULL;
    urt_eth_rx_cb = NULL;
    urt_eth_link_cb = NULL;
    return 0;
}

int urt_eth_open(const urt_eth_config_t *c, urt_eth_rx_cb_t rx, urt_eth_link_cb_t link)
{
    // A failed initialization may still own a driver.
    if (urt_eth_handle && urt_eth_close() != 0)
        return -1;

    eth_mac_config_t mac_config = ETH_MAC_DEFAULT_CONFIG();
    eth_esp32_emac_config_t emac = ETH_ESP32_EMAC_DEFAULT_CONFIG();
    eth_data_interface_t default_interface = emac.interface;

    if (c->mdc_gpio >= 0)
        emac.smi_gpio.mdc_num = c->mdc_gpio;
    if (c->mdio_gpio >= 0)
        emac.smi_gpio.mdio_num = c->mdio_gpio;

    if (c->phy_interface == OW_ETH_IF_RMII)
        emac.interface = EMAC_DATA_INTERFACE_RMII;
#if SOC_EMAC_SUPPORT_1000M
    else if (c->phy_interface == OW_ETH_IF_RGMII)
        emac.interface = EMAC_DATA_INTERFACE_RGMII;
#endif
    else if (c->phy_interface != OW_ETH_IF_DEFAULT)
        return -1;

    // The default initialiser only describes the default interface, so moving off it
    // leaves no pins to fall back on and every one must be given.
    bool moved = emac.interface != default_interface;

    if (emac.interface == EMAC_DATA_INTERFACE_RMII)
    {
        if (moved && (c->clock_mode == OW_ETH_CLK_DEFAULT || c->clock_gpio < 0))
            return -1;
        if (c->clock_mode == OW_ETH_CLK_EXTERNAL)
            emac.clock_config.rmii.clock_mode = EMAC_CLK_EXT_IN;
        else if (c->clock_mode == OW_ETH_CLK_OUTPUT)
            emac.clock_config.rmii.clock_mode = EMAC_CLK_OUT;
        if (c->clock_gpio >= 0)
            emac.clock_config.rmii.clock_gpio = c->clock_gpio;
#if !SOC_EMAC_RMII_CLK_OUT_INTERNAL_LOOPBACK
        // no internal loopback: an output clock comes back in on a second pad
        if (emac.clock_config.rmii.clock_mode == EMAC_CLK_OUT)
        {
            if (c->clock_loopback_gpio < 0)
                return -1;
            emac.clock_config_out_in.rmii.clock_mode = EMAC_CLK_EXT_IN;
            emac.clock_config_out_in.rmii.clock_gpio = c->clock_loopback_gpio;
        }
#endif
#if SOC_EMAC_USE_MULTI_IO_MUX
        if (moved && !urt_eth_pins_given(c->data_gpio, 6))
            return -1;
        eth_mac_rmii_gpio_config_t *p = &emac.emac_dataif_gpio.rmii;
        int *pins[6] = { &p->tx_en_num, &p->txd0_num, &p->txd1_num, &p->crs_dv_num, &p->rxd0_num, &p->rxd1_num };
        for (int i = 0; i < 6; ++i)
            if (c->data_gpio[i] >= 0)
                *pins[i] = c->data_gpio[i];
#endif
    }
#if SOC_EMAC_SUPPORT_1000M
    else if (emac.interface == EMAC_DATA_INTERFACE_RGMII)
    {
        if (moved && !urt_eth_pins_given(c->data_gpio, 12))
            return -1;
        eth_mac_rgmii_gpio_config_t *p = &emac.emac_dataif_gpio.rgmii;
        int *pins[12] = { &p->tx_ctl_num, &p->txd0_num, &p->txd1_num, &p->txd2_num, &p->txd3_num,
                          &p->rx_ctl_num, &p->rxd0_num, &p->rxd1_num, &p->rxd2_num, &p->rxd3_num,
                          &emac.clock_config.rgmii.clock_rx_gpio, &emac.clock_config.rgmii.clock_tx_gpio };
        for (int i = 0; i < 12; ++i)
            if (c->data_gpio[i] >= 0)
                *pins[i] = c->data_gpio[i];
    }
#endif

    eth_phy_config_t phy_config = ETH_PHY_DEFAULT_CONFIG();
    phy_config.phy_addr = c->phy_addr;
    phy_config.reset_gpio_num = c->phy_reset_gpio;
    // esp_eth_start otherwise blocks its caller polling for negotiation, 4s with no cable;
    // the link check finds the result whenever the link arrives.
    phy_config.autonego_timeout_ms = 0;

    urt_eth_mac = esp_eth_mac_new_esp32(&emac, &mac_config);
    urt_eth_phy = esp_eth_phy_new_generic(&phy_config);
    if (!urt_eth_mac || !urt_eth_phy)
    {
        urt_eth_close();
        return -1;
    }

    esp_eth_config_t config = ETH_DEFAULT_CONFIG(urt_eth_mac, urt_eth_phy);
    if (esp_eth_driver_install(&config, &urt_eth_handle) != ESP_OK)
    {
        urt_eth_handle = NULL;
        urt_eth_close();
        return -1;
    }

    urt_eth_rx_cb = rx;
    urt_eth_link_cb = link;
    urt_eth_timestamps = false;
    urt_eth_inserting_checksum = false;
    // The checksum engine only completes a frame it holds whole, and esp_eth runs the FIFO cut-through.
    if (c->tx_checksum)
        emac_ll_trans_store_forward_enable(&EMAC_DMA, true);

    bool promiscuous = c->promiscuous;
    bool flow_control = c->flow_control;
    bool ok = esp_eth_update_input_path_info(urt_eth_handle, &urt_eth_input, NULL) == ESP_OK &&
              esp_event_handler_register(ETH_EVENT, ESP_EVENT_ANY_ID, &urt_eth_event, NULL) == ESP_OK &&
              esp_eth_ioctl(urt_eth_handle, ETH_CMD_S_PROMISCUOUS, &promiscuous) == ESP_OK &&
              esp_eth_ioctl(urt_eth_handle, ETH_CMD_S_FLOW_CTRL, &flow_control) == ESP_OK;
    if (ok && c->phy == OW_ETH_PHY_YT8531)
        ok = urt_eth_phy_yt8531_init();
#ifdef SOC_EMAC_IEEE1588V2_SUPPORTED
    if (ok && c->timestamp)
    {
        eth_mac_ptp_config_t ptp = ETH_MAC_ESP_PTP_DEFAULT_CONFIG();
        ok = esp_eth_mac_ptp_enable(urt_eth_mac, &ptp) == ESP_OK;
        urt_eth_timestamps = ok;
    }
#endif
    if (!ok || esp_eth_start(urt_eth_handle) != ESP_OK)
    {
        urt_eth_close();
        return -1;
    }
    return 0;
}

int urt_eth_tx(const uint8_t *frame, uint32_t length, bool insert_checksum)
{
    // esp_eth applies these descriptor bits to every frame until told otherwise, so flip them per frame:
    // left on, the MAC would also rewrite the checksums of frames this port only bridges.
    if (insert_checksum != urt_eth_inserting_checksum)
    {
        uint32_t bits = EMAC_HAL_TDES0_IP_CRC_INSERT_HDR_PAYLOAD_PSEUDO;
        esp_eth_ioctl(urt_eth_handle, insert_checksum ? ETH_MAC_ESP_CMD_SET_TDES0_CFG_BITS : ETH_MAC_ESP_CMD_CLEAR_TDES0_CFG_BITS, &bits);
        urt_eth_inserting_checksum = insert_checksum;
    }
    return esp_eth_transmit(urt_eth_handle, (void *)frame, length) == ESP_OK ? 0 : -1;
}

void urt_eth_free(void *buffer)
{
    free(buffer);
}

int urt_eth_set_mac(const uint8_t *mac)
{
    return esp_eth_ioctl(urt_eth_handle, ETH_CMD_S_MAC_ADDR, (void *)mac) == ESP_OK ? 0 : -1;
}

int urt_eth_set_promiscuous(bool enable)
{
    return esp_eth_ioctl(urt_eth_handle, ETH_CMD_S_PROMISCUOUS, &enable) == ESP_OK ? 0 : -1;
}

int urt_eth_get_link(int *speed, int *full_duplex)
{
    eth_speed_t s;
    eth_duplex_t d;
    if (esp_eth_ioctl(urt_eth_handle, ETH_CMD_G_SPEED, &s) != ESP_OK || esp_eth_ioctl(urt_eth_handle, ETH_CMD_G_DUPLEX_MODE, &d) != ESP_OK)
        return -1;
    *speed = s == ETH_SPEED_10M ? 0 : s == ETH_SPEED_100M ? 1 : 2;
    *full_duplex = d == ETH_DUPLEX_FULL;
    return 0;
}

// The driver refuses link-mode changes while started.
int urt_eth_set_link_mode(bool autonegotiate, int speed, bool full_duplex)
{
    eth_speed_t s = speed == 0 ? ETH_SPEED_10M : speed == 1 ? ETH_SPEED_100M :
#if SOC_EMAC_SUPPORT_1000M
                    ETH_SPEED_1000M;
#else
                    ETH_SPEED_100M;
#endif
    eth_duplex_t d = full_duplex ? ETH_DUPLEX_FULL : ETH_DUPLEX_HALF;

    if (esp_eth_stop(urt_eth_handle) != ESP_OK)
        return -1;
    bool ok = esp_eth_ioctl(urt_eth_handle, ETH_CMD_S_AUTONEGO, &autonegotiate) == ESP_OK;
    if (ok && !autonegotiate)
        ok = esp_eth_ioctl(urt_eth_handle, ETH_CMD_S_SPEED, &s) == ESP_OK && esp_eth_ioctl(urt_eth_handle, ETH_CMD_S_DUPLEX_MODE, &d) == ESP_OK;
    return esp_eth_start(urt_eth_handle) == ESP_OK && ok ? 0 : -1;
}

#ifdef SOC_EMAC_IEEE1588V2_SUPPORTED
int urt_eth_get_time(uint32_t *seconds, uint32_t *nanoseconds)
{
    eth_mac_time_t t;
    if (esp_eth_mac_get_ptp_time(urt_eth_mac, &t) != ESP_OK)
        return -1;
    *seconds = t.seconds;
    *nanoseconds = t.nanoseconds;
    return 0;
}

int urt_eth_set_time(uint32_t seconds, uint32_t nanoseconds)
{
    eth_mac_time_t t = { .seconds = seconds, .nanoseconds = nanoseconds };
    return esp_eth_mac_set_ptp_time(urt_eth_mac, &t) == ESP_OK ? 0 : -1;
}

int urt_eth_adjust_frequency(int32_t ppb)
{
    return esp_eth_mac_adj_ptp_freq_ppb(urt_eth_mac, ppb) == ESP_OK ? 0 : -1;
}
#endif

#endif // OW_USE_ETHERNET

// -- BLE (NimBLE) wrappers --

#if CONFIG_BT_ENABLED && CONFIG_BT_NIMBLE_ENABLED
#include "nimble/nimble_port.h"
#include "nimble/nimble_port_freertos.h"
#include "host/ble_hs.h"
#include "host/ble_gap.h"

static void urt_nimble_host_task(void *param)
{
    (void)param;
    nimble_port_run();
    nimble_port_freertos_deinit();
}

int urt_ble_init(void)
{
    int rc = nimble_port_init();
    if (rc != 0)
        return rc;
    nimble_port_freertos_init(urt_nimble_host_task);
    return 0;
}

int urt_ble_deinit(void)
{
    int rc = nimble_port_stop();
    if (rc != 0)
        return rc;
    nimble_port_deinit();
    return 0;
}

#else // !BT_NIMBLE

int urt_ble_init(void) { return -1; }
int urt_ble_deinit(void) { return 0; }

#endif // CONFIG_BT_NIMBLE_ENABLED

// -- CAN (TWAI) driver --

#if SOC_TWAI_SUPPORTED
#include "esp_twai.h"
#include "esp_twai_onchip.h"

#define OW_CAN_RX_CAP 32
#define OW_CAN_TX_CAP 16

_Static_assert((OW_CAN_RX_CAP & (OW_CAN_RX_CAP - 1)) == 0, "CAN RX capacity must be a power of two");
_Static_assert(OW_CAN_TX_CAP <= 32, "CAN TX capacity exceeds the ownership bitmap");

typedef bool (*urt_can_rx_cb_t)(unsigned port);

typedef struct {
    uint32_t id;
    uint8_t flags;
    uint8_t dlc;
    uint8_t data[8];
} urt_can_frame_t;

typedef struct {
    twai_frame_t frame;
    uint8_t data[8];
} urt_can_tx_slot_t;

typedef struct {
    twai_node_handle_t handle;
    unsigned port;
    urt_can_rx_cb_t rx_cb;
    _Atomic uint32_t rx_head;
    _Atomic uint32_t rx_tail;
    _Atomic uint32_t rx_drops;
    _Atomic uint32_t errors;
    _Atomic uint32_t tx_used;
    urt_can_frame_t rx[OW_CAN_RX_CAP];
    urt_can_tx_slot_t tx[OW_CAN_TX_CAP];
} urt_can_context_t;

static urt_can_context_t urt_can_contexts[SOC_TWAI_CONTROLLER_NUM];

static urt_can_context_t *urt_can_find(twai_node_handle_t handle)
{
    if (!handle)
        return NULL;
    for (unsigned i = 0; i < SOC_TWAI_CONTROLLER_NUM; ++i)
        if (urt_can_contexts[i].handle == handle)
            return &urt_can_contexts[i];
    return NULL;
}

static bool urt_can_rx_done(twai_node_handle_t handle, const twai_rx_done_event_data_t *edata, void *user_ctx)
{
    (void)edata;
    urt_can_context_t *ctx = (urt_can_context_t *)user_ctx;
    uint8_t data[64];
    twai_frame_t frame = {
        .buffer = data,
        .buffer_len = sizeof(data),
    };
    if (twai_node_receive_from_isr(handle, &frame) != ESP_OK)
        return false;

    uint16_t length = twaifd_dlc2len(frame.header.dlc);
    uint32_t head = atomic_load_explicit(&ctx->rx_head, memory_order_relaxed);
    uint32_t tail = atomic_load_explicit(&ctx->rx_tail, memory_order_acquire);
    if (length > sizeof(ctx->rx[0].data))
    {
        // The portable frame carries only classic-CAN payloads. Account unsupported FD frames as drops, not queue overruns.
        atomic_fetch_add_explicit(&ctx->rx_drops, 1, memory_order_relaxed);
        return false;
    }
    if (head - tail >= OW_CAN_RX_CAP)
    {
        atomic_fetch_add_explicit(&ctx->rx_drops, 1, memory_order_relaxed);
        atomic_fetch_or_explicit(&ctx->errors, 1u << 5, memory_order_relaxed);
        return false;
    }

    urt_can_frame_t *slot = &ctx->rx[head & (OW_CAN_RX_CAP - 1)];
    slot->id = frame.header.id;
    slot->flags = (frame.header.ide ? 1 : 0) | (frame.header.rtr ? 2 : 0) | (frame.header.fdf ? 4 : 0) | (frame.header.brs ? 8 : 0);
    slot->dlc = (uint8_t)length;
    if (frame.header.rtr)
        memset(slot->data, 0, sizeof(slot->data));
    else if (length > 0)
        memcpy(slot->data, data, length);
    atomic_store_explicit(&ctx->rx_head, head + 1, memory_order_release);
    return ctx->rx_cb ? ctx->rx_cb(ctx->port) : false;
}

static bool urt_can_tx_done(twai_node_handle_t handle, const twai_tx_done_event_data_t *edata, void *user_ctx)
{
    (void)handle;
    urt_can_context_t *ctx = (urt_can_context_t *)user_ctx;
    if (!edata->is_tx_success)
        atomic_fetch_or_explicit(&ctx->errors, 1u << 4, memory_order_relaxed);
    if (edata->done_tx_frame)
    {
        urt_can_tx_slot_t *slot = (urt_can_tx_slot_t *)edata->done_tx_frame;
        unsigned index = (unsigned)(slot - ctx->tx);
        if (index < OW_CAN_TX_CAP)
            atomic_fetch_and_explicit(&ctx->tx_used, ~(1u << index), memory_order_release);
    }
    return false;
}

static bool urt_can_error(twai_node_handle_t handle, const twai_error_event_data_t *edata, void *user_ctx)
{
    (void)handle;
    urt_can_context_t *ctx = (urt_can_context_t *)user_ctx;
    uint32_t errors = 0;
    // ESP-IDF 6.0 exposes arbitration, bit, form, stuff, and ACK flags here, but no CRC flag.
    if (edata->err_flags.bit_err)
        errors |= 1u << 0;
    if (edata->err_flags.stuff_err)
        errors |= 1u << 1;
    if (edata->err_flags.form_err)
        errors |= 1u << 3;
    if (edata->err_flags.ack_err)
        errors |= 1u << 4;
    atomic_fetch_or_explicit(&ctx->errors, errors, memory_order_relaxed);
    return false;
}

twai_node_handle_t urt_can_open(unsigned port, uint32_t bitrate, int tx_gpio, int rx_gpio, uint8_t sjw, uint8_t tseg1, uint8_t tseg2, uint16_t brp, urt_can_rx_cb_t rx_cb)
{
    if (port >= SOC_TWAI_CONTROLLER_NUM || bitrate == 0 || tx_gpio < 0 || rx_gpio < 0)
        return NULL;

    urt_can_context_t *ctx = &urt_can_contexts[port];
    if (ctx->handle)
        return ctx->handle;

    twai_onchip_node_config_t config = {
        .io_cfg = {
            .tx = tx_gpio,
            .rx = rx_gpio,
            .quanta_clk_out = -1,
            .bus_off_indicator = -1,
        },
        .bit_timing = {
            .bitrate = bitrate,
        },
        .fail_retry_cnt = -1,
        .tx_queue_depth = OW_CAN_TX_CAP,
    };

    twai_node_handle_t handle = NULL;
    if (twai_new_node_onchip(&config, &handle) != ESP_OK)
        return NULL;

    if (brp > 0)
    {
        twai_timing_advanced_config_t timing = {
            .brp = brp,
            .tseg_1 = tseg1,
            .tseg_2 = tseg2,
            .sjw = sjw,
        };
        if (twai_node_reconfig_timing(handle, &timing, NULL) != ESP_OK)
        {
            twai_node_delete(handle);
            return NULL;
        }
    }

    memset(ctx, 0, sizeof(*ctx));
    ctx->handle = handle;
    ctx->port = port;
    ctx->rx_cb = rx_cb;

    const twai_event_callbacks_t callbacks = {
        .on_tx_done = &urt_can_tx_done,
        .on_rx_done = &urt_can_rx_done,
        .on_error = &urt_can_error,
    };
    if (twai_node_register_event_callbacks(handle, &callbacks, ctx) != ESP_OK || twai_node_enable(handle) != ESP_OK)
    {
        ctx->handle = NULL;
        twai_node_delete(handle);
        return NULL;
    }
    return handle;
}

void urt_can_close(twai_node_handle_t handle)
{
    urt_can_context_t *ctx = urt_can_find(handle);
    if (!ctx)
        return;
    twai_node_disable(handle);
    twai_node_delete(handle);
    memset(ctx, 0, sizeof(*ctx));
}

bool urt_can_transmit(twai_node_handle_t handle, uint32_t id, uint8_t flags, uint8_t dlc, const uint8_t *data)
{
    urt_can_context_t *ctx = urt_can_find(handle);
    if (!ctx || dlc > 8 || (!data && dlc > 0))
        return false;

    uint32_t used = atomic_load_explicit(&ctx->tx_used, memory_order_relaxed);
    unsigned index;
    for (;;)
    {
        for (index = 0; index < OW_CAN_TX_CAP; ++index)
            if (!(used & (1u << index)))
                break;
        if (index == OW_CAN_TX_CAP)
            return false;
        uint32_t desired = used | (1u << index);
        if (atomic_compare_exchange_weak_explicit(&ctx->tx_used, &used, desired, memory_order_acquire, memory_order_relaxed))
            break;
    }

    urt_can_tx_slot_t *slot = &ctx->tx[index];
    memset(slot, 0, sizeof(*slot));
    slot->frame.header.id = id;
    slot->frame.header.dlc = dlc;
    slot->frame.header.ide = (flags & 1) != 0;
    slot->frame.header.rtr = (flags & 2) != 0;
    slot->frame.header.fdf = (flags & 4) != 0;
    slot->frame.header.brs = (flags & 8) != 0;
    slot->frame.buffer = slot->data;
    slot->frame.buffer_len = dlc;
    if (!(flags & 2) && dlc > 0)
        memcpy(slot->data, data, dlc);

    if (twai_node_transmit(handle, &slot->frame, 0) != ESP_OK)
    {
        atomic_fetch_and_explicit(&ctx->tx_used, ~(1u << index), memory_order_release);
        return false;
    }
    return true;
}

bool urt_can_receive(twai_node_handle_t handle, urt_can_frame_t *frame)
{
    urt_can_context_t *ctx = urt_can_find(handle);
    if (!ctx || !frame)
        return false;
    uint32_t tail = atomic_load_explicit(&ctx->rx_tail, memory_order_relaxed);
    uint32_t head = atomic_load_explicit(&ctx->rx_head, memory_order_acquire);
    if (tail == head)
        return false;
    *frame = ctx->rx[tail & (OW_CAN_RX_CAP - 1)];
    atomic_store_explicit(&ctx->rx_tail, tail + 1, memory_order_release);
    return true;
}

uint32_t urt_can_check_errors(twai_node_handle_t handle)
{
    urt_can_context_t *ctx = urt_can_find(handle);
    return ctx ? atomic_exchange_explicit(&ctx->errors, 0, memory_order_relaxed) : 0;
}

uint32_t urt_can_take_rx_drops(twai_node_handle_t handle)
{
    urt_can_context_t *ctx = urt_can_find(handle);
    return ctx ? atomic_exchange_explicit(&ctx->rx_drops, 0, memory_order_relaxed) : 0;
}

uint32_t urt_can_bus_state(twai_node_handle_t handle)
{
    twai_node_status_t status;
    return twai_node_get_info(handle, &status, NULL) == ESP_OK ? (uint32_t)status.state : (uint32_t)TWAI_ERROR_BUS_OFF;
}

uint32_t urt_can_tx_error_count(twai_node_handle_t handle)
{
    twai_node_status_t status;
    return twai_node_get_info(handle, &status, NULL) == ESP_OK ? status.tx_error_count : 0;
}

uint32_t urt_can_rx_error_count(twai_node_handle_t handle)
{
    twai_node_status_t status;
    return twai_node_get_info(handle, &status, NULL) == ESP_OK ? status.rx_error_count : 0;
}

size_t urt_can_rx_available(twai_node_handle_t handle)
{
    urt_can_context_t *ctx = urt_can_find(handle);
    if (!ctx)
        return 0;
    uint32_t head = atomic_load_explicit(&ctx->rx_head, memory_order_acquire);
    uint32_t tail = atomic_load_explicit(&ctx->rx_tail, memory_order_relaxed);
    return head - tail;
}

void urt_can_rx_flush(twai_node_handle_t handle)
{
    urt_can_context_t *ctx = urt_can_find(handle);
    if (!ctx)
        return;
    uint32_t head = atomic_load_explicit(&ctx->rx_head, memory_order_acquire);
    atomic_store_explicit(&ctx->rx_tail, head, memory_order_release);
}

bool urt_can_bus_recover(twai_node_handle_t handle)
{
    return twai_node_recover(handle) == ESP_OK;
}

#else // !SOC_TWAI_SUPPORTED

typedef struct twai_node_base *twai_node_handle_t;
typedef bool (*urt_can_rx_cb_t)(unsigned);
typedef struct {
    uint32_t id;
    uint8_t flags;
    uint8_t dlc;
    uint8_t data[8];
} urt_can_frame_t;

twai_node_handle_t urt_can_open(unsigned port, uint32_t bitrate, int tx_gpio, int rx_gpio, uint8_t sjw, uint8_t tseg1, uint8_t tseg2, uint16_t brp, urt_can_rx_cb_t rx_cb)
{
    return NULL;
}
void urt_can_close(twai_node_handle_t handle) {}
bool urt_can_transmit(twai_node_handle_t handle, uint32_t id, uint8_t flags, uint8_t dlc, const uint8_t *data) { return false; }
bool urt_can_receive(twai_node_handle_t handle, urt_can_frame_t *frame) { return false; }
uint32_t urt_can_check_errors(twai_node_handle_t handle) { return 0; }
uint32_t urt_can_take_rx_drops(twai_node_handle_t handle) { return 0; }
uint32_t urt_can_bus_state(twai_node_handle_t handle) { return 3; } // CanBusState.bus_off
uint32_t urt_can_tx_error_count(twai_node_handle_t handle) { return 0; }
uint32_t urt_can_rx_error_count(twai_node_handle_t handle) { return 0; }
size_t urt_can_rx_available(twai_node_handle_t handle) { return 0; }
void urt_can_rx_flush(twai_node_handle_t handle) {}
bool urt_can_bus_recover(twai_node_handle_t handle) { return false; }

#endif // SOC_TWAI_SUPPORTED

#ifdef OW_USE_LWIP
// -- lwIP netdb wrappers (link-order fix) --
// D object references lwip_getaddrinfo/lwip_freeaddrinfo but the D object
// appears after liblwip.a in the link. These wrappers are in libmain.a
// which is linked with --whole-archive, ensuring they're always present.

int urt_lwip_getaddrinfo(const char *nodename, const char *servname, const struct addrinfo *hints, struct addrinfo **res)
{
    return lwip_getaddrinfo(nodename, servname, hints, res);
}

void urt_lwip_freeaddrinfo(struct addrinfo *ai)
{
    lwip_freeaddrinfo(ai);
}
#endif
