module urt.driver.fibre;

version (Windows) {}
else version (FreeRTOS) {}
else version (X86_64)
    public import urt.driver.x86.fibre;
else version (X86)
    public import urt.driver.x86.fibre;
else version (ARM)
    public import urt.driver.arm.fibre;
else version (AArch64)
    public import urt.driver.aarch64.fibre;
else version (RISCV64)
    public import urt.driver.riscv.fibre;
else version (RISCV32)
    public import urt.driver.riscv.fibre;
else version (MIPS32)
    public import urt.driver.mips.fibre;
else version (Xtensa)
    public import urt.driver.xtensa.fibre;
else
    static assert(false, "Fibre switching is unavailable for this architecture");
