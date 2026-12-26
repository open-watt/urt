# ESP32-C3 fibre handoff

With ESP-IDF 6.1 exported and ldc2 on PATH, run these commands in this
directory. The QEMU command needs Espressif's qemu-riscv32 package.

```sh
idf.py -B obj -D IDF_TARGET=esp32c3 -D SDKCONFIG="$PWD/obj/sdkconfig" build
idf.py -B obj qemu monitor
```

The peer waits for the application task to block in the real uRT
`co_switch`, then arms a tick interrupt that posts an application wake
on index 0. The owner must stay blocked until the peer switches back.
Expect `PASS` followed by the single-wake result. Exit the monitor after
the verdict. To check sensitivity, temporarily set the ESP fibre index
to 0 and rebuild. That run must report an early return or unblock.
