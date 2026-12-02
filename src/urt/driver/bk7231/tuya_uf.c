#include "include.h"
#include "flash_pub.h"

#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

extern UINT32 flash_ctrl(UINT32 command, void *argument);
extern UINT32 flash_read(char *buffer, UINT32 length, UINT32 address);
extern UINT32 flash_write(char *buffer, UINT32 length, UINT32 address);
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

int urt_beken_uf_flash_change(uint32_t address, const void *buffer, uint32_t length)
{
    PROTECT_TYPE previous;
    if (flash_ctrl(CMD_FLASH_GET_PROTECT, &previous) != FLASH_SUCCESS)
        return -1;

    PROTECT_TYPE half = FLASH_PROTECT_HALF;
    if (flash_ctrl(CMD_FLASH_SET_PROTECT, &half) != FLASH_SUCCESS)
        return -1;

    UINT32 result = buffer
        ? flash_write((char *)buffer, length, address)
        : flash_ctrl(CMD_FLASH_ERASE_SECTOR, &address);
    UINT32 restored = flash_ctrl(CMD_FLASH_SET_PROTECT, &previous);
    if (result != FLASH_SUCCESS || restored != FLASH_SUCCESS)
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
