// Single-core ARM968E-S has no exclusives. Preserve IRQ and FIQ
// independently, including when called from an ISR. Compile in ARM mode.
// The width helpers follow the single-core RP2040 implementation.
#include <stdint.h>
#include <stdbool.h>

static inline unsigned enter(void)
{
    unsigned saved, masked;
    __asm__ volatile ("mrs %0, cpsr\n\torr %1, %0, #0xc0\n\tmsr cpsr_c, %1"
                      : "=&r"(saved), "=&r"(masked) :: "memory");
    return saved;
}

static inline void leave(unsigned saved)
{
    __asm__ volatile ("msr cpsr_c, %0" :: "r"(saved) : "memory");
}

// LLVM emits the libatomic ABI. Use the strongest ordering for all requests.
// Let the linker discard unused operations and widths independently.
#define ATOMIC_FUNC(op, N) __attribute__((section(".text.atomic." #op "." #N)))
#define ATOMICS(N, T) \
ATOMIC_FUNC(load, N) T __atomic_load_##N(const volatile void *ptr, int order) \
{ \
    unsigned saved = enter(); \
    T old = *(const volatile T *)ptr; \
    leave(saved); \
    return old; \
} \
ATOMIC_FUNC(store, N) void __atomic_store_##N(volatile void *ptr, T value, int order) \
{ \
    unsigned saved = enter(); \
    *(volatile T *)ptr = value; \
    leave(saved); \
} \
bool compare_exchange_##N(volatile void *, void *, T, int, int) __asm__("__atomic_compare_exchange_" #N); \
ATOMIC_FUNC(compare_exchange, N) bool compare_exchange_##N(volatile void *ptr, void *expected, T value, int success, int failure) \
{ \
    unsigned saved = enter(); \
    T old = *(volatile T *)ptr; \
    bool equal = old == *(T *)expected; \
    if (equal) \
        *(volatile T *)ptr = value; \
    else \
        *(T *)expected = old; \
    leave(saved); \
    return equal; \
} \
RMW(N, T, exchange, value) \
RMW(N, T, fetch_add, old + value) \
RMW(N, T, fetch_sub, old - value)

#define RMW(N, T, op, expr) \
ATOMIC_FUNC(op, N) T __atomic_##op##_##N(volatile void *ptr, T value, int order) \
{ \
    unsigned saved = enter(); \
    T old = *(volatile T *)ptr; \
    *(volatile T *)ptr = expr; \
    leave(saved); \
    return old; \
}

ATOMICS(1, uint8_t)
ATOMICS(2, uint16_t)
ATOMICS(4, uint32_t)
ATOMICS(8, uint64_t)
