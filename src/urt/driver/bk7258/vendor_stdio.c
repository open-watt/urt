/* The formatted output Beken's Wi-Fi libraries make, on picolibc's formatter.
 * Built only with BK7258_WLAN=1. Printed text goes to the uRT log. */
#include <stdarg.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>

void bk7258_wlan_print(int level, const char *tag, const char *text, size_t length);
_Noreturn void bk7258_wlan_assert(const char *text, size_t length);

static void print(int level, const char *tag, const char *format, va_list args)
{
    char text[160];
    int n = vsnprintf(text, sizeof text, format, args);
    if (n > 0)
        bk7258_wlan_print(level, tag, text, (size_t)n < sizeof text ? (size_t)n : sizeof text - 1);
}

#define PRINT(level, tag) \
    do { va_list args; va_start(args, format); print(level, tag, format, args); va_end(args); } while (0)

/* Levels: 1 error, 2 warning, 3 information, 4 debug, 5 verbose. */
void bk_printf(const char *format, ...) { PRINT(3, NULL); }
void bk_printf_ext(int level, char *tag, const char *format, ...) { PRINT(level, tag); }
void bk_printf_raw(int level, char *tag, const char *format, ...) { PRINT(level, tag); }
void bk_null_printf(const char *format, ...) { (void)format; }
void bk_set_printf_sync(uint8_t enable) { (void)enable; }
int bk_get_printf_sync(void) { return 0; }
void shell_log_flush(void) {}
void shell_set_log_level(int level) { (void)level; }

/* The library reports a failure in several pieces, and then has the vendor's assertion stop the chip. */
static char failure[240];
static size_t failure_length;

int shell_assert_out(bool resume, char *format, ...)
{
    if (failure_length > sizeof failure - 80)
        failure_length = 0;
    const size_t room = sizeof failure - failure_length;
    va_list args;
    va_start(args, format);
    const int n = vsnprintf(failure + failure_length, room, format, args);
    va_end(args);
    if (n > 0)
        failure_length += (size_t)n < room ? (size_t)n : room - 1;
    if (!resume)
        bk7258_wlan_assert(failure, failure_length);
    return 1;
}

void bk_reboot_ex(uint32_t source)
{
    (void)source;
    bk7258_wlan_assert(failure, failure_length);
}

int32_t os_snprintf(char *buffer, uint32_t size, const char *format, ...)
{
    va_list args;
    va_start(args, format);
    int n = vsnprintf(buffer, size, format, args);
    va_end(args);
    return n;
}

uint32_t os_strlen(const char *s) { return strlen(s); }
int32_t os_strcmp(const char *a, const char *b) { return strcmp(a, b); }
int32_t os_strncmp(const char *a, const char *b, uint32_t n) { return strncmp(a, b, n); }
int os_strcasecmp(const char *a, const char *b) { return strcasecmp(a, b); }
int os_strncasecmp(const char *a, const char *b, size_t n) { return strncasecmp(a, b, n); }
char *os_strcpy(char *to, const char *from) { return strcpy(to, from); }
char *os_strncpy(char *to, const char *from, uint32_t n) { return strncpy(to, from, n); }
size_t os_strlcpy(char *to, const char *from, size_t n) { return strlcpy(to, from, n); }
char *os_strdup(const char *s) { return strdup(s); }
char *os_strchr(const char *s, int c) { return strchr(s, c); }
char *os_strrchr(const char *s, int c) { return strrchr(s, c); }
char *os_strstr(const char *s, const char *t) { return strstr(s, t); }
uint32_t os_strtoul(const char *s, char **end, int base) { return strtoul(s, end, base); }
