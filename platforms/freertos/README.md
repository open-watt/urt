# Standalone FreeRTOS

Add `OS=freertos` to the normal STM32H7 or RP2350 make command. The first
build uses Python 3 with tarfile data filters to download and verify
FreeRTOS-Kernel V11.2.0. For offline builds set `FREERTOS_KERNEL` to an
extracted copy of that version. Bare-metal builds skip the download.

Compile native tasks against the same FreeRTOSConfig.h and port flags as the
kernel. The single-core scheduler runs at 1 kHz. The application starts at
priority 3 with a 16 KiB stack. Native xTaskCreate counts stack words and
the uRT interface counts bytes. Each task also reserves 4352 bytes plus
alignment space for thread-local data in its task control block. Kernel
allocations share the uRT heap.

Use the FromISR calls only at interrupt priorities permitted by the port.
The reactor uses notification index 0 on its owner task and fibres use
index 1. Reserve index 1 in any native task that uses fibres. Each task
must resume, abort and destroy its own fibres before exiting.

Join each successful `thread_spawn` exactly once. Its opaque handle tracks
completion separately from the kernel task and stays valid after task exit.
Joining waits for the entry function to return. FreeRTOS may reclaim the
task stack later when the idle task runs.
