// picolibc syscall stubs.
module urt.driver.ch32.syscalls;

@nogc nothrow:

extern(C) int _write(int fd, const void* buf, size_t count)
{
    import urt.driver.stm32.uart : uart0_hw_puts;
    if (fd == 1 || fd == 2)
        uart0_hw_puts((cast(const(char)*)buf)[0 .. count]);
    return cast(int)count;
}

extern(C) int _read(int, void*, size_t) { return 0; }
extern(C) int _close(int) { return -1; }
extern(C) int _lseek(int, int, int) { return 0; }
extern(C) int _fstat(int, void*) { return 0; }
extern(C) int _isatty(int) { return 1; }
extern(C) void _exit(int)
{
    import urt.driver.reset : reset_record_crash, system_reset;
    reset_record_crash();
    system_reset();
}
extern(C) int _kill(int, int) { return -1; }
extern(C) int _getpid() { return 1; }
