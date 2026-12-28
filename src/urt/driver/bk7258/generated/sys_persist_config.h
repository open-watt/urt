/* The vendor's build generates this from its settings, for a startup routine that uRT replaces. */
typedef struct { uint32_t r0, r1, r2, r3, r4, r5, r6, r7, r8, r9, r10, r11, r12, r13, r14, r15; } sys_persist_sys_t;
int sys_persist_check_crc(void);
sys_persist_sys_t *get_sys_persist_sys(void);
