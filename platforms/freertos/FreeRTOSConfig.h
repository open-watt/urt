#pragma once

#ifdef URT_KM4
extern unsigned int CPU_ClkGet(unsigned char fpga);
#define configCPU_CLOCK_HZ CPU_ClkGet(0)
#else
#define configCPU_CLOCK_HZ URT_CPU_HZ
#endif
#define configTICK_RATE_HZ 1000
#define configTICK_TYPE_WIDTH_IN_BITS TICK_TYPE_WIDTH_32_BITS
#define configENABLE_MPU 0
#define configUSE_PREEMPTION 1
#define configUSE_IDLE_HOOK 0
#ifdef URT_KM4
#define configUSE_TICK_HOOK 1
#else
#define configUSE_TICK_HOOK 0
#endif
#define configMAX_PRIORITIES 8
#define configMINIMAL_STACK_SIZE 256
#define configSTACK_DEPTH_TYPE uint32_t
#define configTOTAL_HEAP_SIZE 0
#define configUSE_MUTEXES 1
#define configUSE_COUNTING_SEMAPHORES 1
#define configTASK_NOTIFICATION_ARRAY_ENTRIES 2
#define configCHECK_FOR_STACK_OVERFLOW 2
#define INCLUDE_vTaskDelete 1
#define INCLUDE_vTaskSuspend 1
#define INCLUDE_uxTaskPriorityGet 1
#define INCLUDE_xTaskGetCurrentTaskHandle 1
#define INCLUDE_vTaskDelay 1
#ifdef __riscv
#define configMTIME_BASE_ADDRESS 0
#define configMTIMECMP_BASE_ADDRESS 0
#else
#define SVC_Handler SVCall_Handler
#define vPortSVCHandler SVCall_Handler
#define xPortPendSVHandler PendSV_Handler
#define xPortSysTickHandler SysTick_Handler
#define configENABLE_TRUSTZONE 0
#ifdef URT_KM4
#define configRUN_FREERTOS_SECURE_ONLY 0
#else
#define configRUN_FREERTOS_SECURE_ONLY 1
#endif
#define configMAX_SYSCALL_INTERRUPT_PRIORITY 0x80
#ifdef __ARM_FP
#define configENABLE_FPU 1
#else
#define configENABLE_FPU 0
#endif

#endif

// Each task control block owns its thread-local storage.
typedef struct { unsigned char data[URT_TLS_BYTES + 15]; } UrtTLS;
extern void *urt_thread_pointer;
void urt_init_tls(UrtTLS *);
#define configUSE_C_RUNTIME_TLS_SUPPORT 1
#define configTLS_BLOCK_TYPE UrtTLS
#define configINIT_TLS_BLOCK(block, top) urt_init_tls(&(block))
#define URT_TLS_PTR(block) ((void *)(((uintptr_t)(block) + 15u) & ~(uintptr_t)15u))
#ifdef __riscv
#define configSET_TLS_BLOCK(block) __asm volatile ("mv tp, %0" :: "r"(URT_TLS_PTR(&(block))) : "memory")
#else
#define configSET_TLS_BLOCK(block) (urt_thread_pointer = URT_TLS_PTR(&(block)))
#endif
#define configDEINIT_TLS_BLOCK(block) ((void)0)
