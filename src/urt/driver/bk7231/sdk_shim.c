#include "include.h"
#include "flash_pub.h"

#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

extern UINT32 flash_ctrl(UINT32 command, void *argument);
extern UINT32 flash_read(char *buffer, UINT32 length, UINT32 address);
extern UINT32 flash_write(char *buffer, UINT32 length, UINT32 address);

extern void bk_send_string(unsigned char uport, const char *string);
#if OW_BEKEN_BDK
#include "include.h"
#include "BkDriverFlash.h"

extern bk_logic_partition_t *__real_bk_flash_get_info(bk_partition_t partition);
extern int uart_print_port;

bk_logic_partition_t *__wrap_bk_flash_get_info(bk_partition_t partition)
{
    // The Tuya bootloader layout keeps the factory RF TLVs at 0x1d0000.
    static const bk_logic_partition_t factory_rf = {
        .partition_owner = BK_FLASH_EMBEDDED,
        .partition_description = "RF Firmware",
        .partition_start_addr = 0x1d0000,
        .partition_length = 0x1000,
        .partition_options = PAR_OPT_READ_EN | PAR_OPT_WRITE_DIS,
    };
    if (partition == BK_PARTITION_RF_FIRMWARE)
        return (bk_logic_partition_t *)&factory_rf;
    return __real_bk_flash_get_info(partition);
}

void set_printf_port(unsigned char port)
{
    uart_print_port = port;
}

static unsigned char get_printf_port(void)
{
    return uart_print_port;
}
#else
extern unsigned char get_printf_port(void);
#endif
extern void urt_log_vendor(const char *msg, unsigned len);

void sta_ip_start(void)
{
}

void sta_ip_down(void)
{
}

void uap_ip_down(void)
{
}

void net_wlan_remove_netif(void *mac)
{
    (void)mac;
}

#if OW_BEKEN_BDK
void net_wlan_add_netif(void *mac)
{
    // OpenWatt owns the IP interfaces.
    (void)mac;
}
#endif

int __wrap_printf(const char *fmt, ...)
{
    char buf[128];
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    if (n > 0)
        bk_send_string(get_printf_port(), buf);
    return n;
}

void __wrap_bk_printf(const char *fmt, ...)
{
    char buf[160];
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    if (n > 0)
        urt_log_vendor(buf, n < (int)sizeof(buf) ? n : (int)sizeof(buf) - 1);
}

#ifdef URT_BEKEN_TUYA_UF
extern void urt_beken_uf_log(const char *message, size_t length);

// UF only uses these on short file names. Keep the byte loops in Thumb even when the SDK builds in ARM mode.
__attribute__((target("thumb")))
int __wrap_strcmp(const char *left, const char *right)
{
    unsigned char a, b;
    do
    {
        a = (unsigned char)*left++;
        b = (unsigned char)*right++;
    } while (a && a == b);
    return (int)a - (int)b;
}

__attribute__((target("thumb")))
char *__wrap_strncpy(char *dest, const char *source, size_t count)
{
    char *out = dest;
    while (count--)
    {
        char value = *source;
        *out++ = value;
        source += value != 0;
    }
    return dest;
}

int PrintErrLog(const char *format, ...)
{
    char message[128];
    va_list args;
    va_start(args, format);
    int count = vsnprintf(message, sizeof(message), format, args);
    va_end(args);
    if (count > 0)
    {
        size_t length = (size_t)count;
        if (length >= sizeof(message))
            length = sizeof(message) - 1;
        urt_beken_uf_log(message, length);
    }
    return count;
}
#endif

static volatile bool flash_busy;
static bool restore_pending;
static UINT32 restore_mode;

static bool set_protection(UINT32 mode)
{
    UINT32 actual;
    // The SDK's SET command can report success without checking the status register.
    return flash_ctrl(CMD_FLASH_SET_PROTECT, &mode) == FLASH_SUCCESS &&
           flash_ctrl(CMD_FLASH_GET_PROTECT, &actual) == FLASH_SUCCESS && actual == mode;
}

static bool restore_protection(void)
{
    restore_pending = !set_protection(restore_mode);
    return !restore_pending;
}

static int change_flash(uint32_t address, const void *buffer, uint32_t length)
{
    // A later caller must recover the saved mode before it can start a new transaction.
    if ((restore_pending && !restore_protection()) ||
        flash_ctrl(CMD_FLASH_GET_PROTECT, &restore_mode) != FLASH_SUCCESS)
        return -1;

    UINT32 result = FLASH_FAILURE;
    if (set_protection(FLASH_PROTECT_HALF))
        result = buffer
            ? flash_write((char *)buffer, length, address)
            : flash_ctrl(CMD_FLASH_ERASE_SECTOR, &address);
    if (!restore_protection() || result != FLASH_SUCCESS)
        return -1;

    // The vendor program/erase calls can report success for protected sectors.
    const unsigned char *expected = buffer;
    unsigned char actual[32];
    for (uint32_t offset = 0; offset < length; offset += sizeof(actual))
    {
        uint32_t count = length - offset;
        if (count > sizeof(actual))
            count = sizeof(actual);
        if (flash_read((char *)actual, count, address + offset) != FLASH_SUCCESS)
            return -1;
        if (expected)
        {
            if (memcmp(actual, expected + offset, count) != 0)
                return -1;
        }
        else
        {
            for (uint32_t i = 0; i < count; ++i)
                if (actual[i] != 0xFF)
                    return -1;
        }
    }
    return 0;
}

int urt_beken_flash_change(uint32_t address, const void *buffer, uint32_t length)
{
    GLOBAL_INT_DECLARATION();
    GLOBAL_INT_DISABLE();
    bool busy = flash_busy;
    flash_busy = true;
    GLOBAL_INT_RESTORE();
    if (busy)
        return -1;

    // Only the owner can clear the flag. Interrupts stay enabled during flash I/O.
    int result = change_flash(address, buffer, length);
    __asm__ volatile("" ::: "memory");
    flash_busy = false;
    return result;
}
