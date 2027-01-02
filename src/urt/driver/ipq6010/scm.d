// Calls into the secure firmware, per Linux's qcom_scm-smc.c.
module urt.driver.ipq6010.scm;

nothrow @nogc:

// The secure firmware's service for the other processors on the chip.
enum PilCall : uint
{
    init_image = 0x8200_0000 | 0x0201,
    auth_and_reset = 0x0100_0000 | 0x0205,
    shutdown = 0x0100_0000 | 0x0206,
}

// Returns 0 on success, or the secure firmware's error.
int pil_call(PilCall call, ulong a, ulong b = 0, ulong c = 0)
{
    const ulong[8] request = [0x4200_0000 | (call & 0xffff), call >> 24, a, b, c, 0, 0, 0];
    ulong[8] r = request;
    for (bool first = true; first || r[0] == 1; first = false)
    {
        // A call that an interrupt cut short goes on from the session in x6.
        const ulong state = r[0], session = r[6];
        r = request;
        r[0] = state;
        r[6] = session;
        asm nothrow @nogc
        {
            "ldp x0, x1, [%0]; ldp x2, x3, [%0, #16]; ldp x4, x5, [%0, #32]; ldp x6, x7, [%0, #48]; smc #0; stp x0, x1, [%0]; str x6, [%0, #48]"
                :: "r"(r.ptr) : "x0", "x1", "x2", "x3", "x4", "x5", "x6", "x7", "x8", "x9", "x10", "x11", "x12", "x13", "x14", "x15", "x16", "x17", "memory";
        }
    }
    return cast(int)(r[0] ? r[0] : r[1]);
}
