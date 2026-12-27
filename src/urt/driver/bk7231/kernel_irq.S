#include "portasm.s"

    .global bk_port_irq
    .type bk_port_irq, %function
bk_port_irq:
    portSAVE_CONTEXT
    @ lr is now the saved frame base. Word 17 holds the IRQ return address.
    ldr     r0, [lr, #68]
    sub     r0, r0, #4
    bl      bk_dispatch_irq
    portRESTORE_CONTEXT
    .size bk_port_irq, . - bk_port_irq
