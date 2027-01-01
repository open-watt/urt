/* The stdio calls Realtek's WLAN driver makes, on picolibc's formatter.
 * Nothing routes libc stdout to a console on bare metal, so printed text goes
 * to the uRT log instead. */
#include <stdarg.h>
#include <stddef.h>
#include <stdio.h>

void ameba_wlan_print(const char *text, size_t length);

int _rtl_printf(const char *format, ...)
{
    char text[160];
    va_list args;
    va_start(args, format);
    int n = vsnprintf(text, sizeof text, format, args);
    va_end(args);
    if (n > 0)
        ameba_wlan_print(text, (size_t)n < sizeof text ? (size_t)n : sizeof text - 1);
    return n;
}

int DiagPrintf(const char *format, ...) __attribute__((alias("_rtl_printf")));

int _rtl_snprintf(char *buffer, size_t size, const char *format, ...)
{
    va_list args;
    va_start(args, format);
    int n = vsnprintf(buffer, size, format, args);
    va_end(args);
    return n;
}

int _rtl_sscanf(const char *text, const char *format, ...)
{
    va_list args;
    va_start(args, format);
    int n = vsscanf(text, format, args);
    va_end(args);
    return n;
}
