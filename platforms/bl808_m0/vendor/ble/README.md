# BL808 Bluetooth LE vendor library

Bouffalo has no Bluetooth library for the BL808. The BL616's drives it: the
interrupts, the registers at `0x28000000` and the shared memory at `0x28010000`
are the same. The unmodified archive is from Bouffalo SDK commit
[`e6e8da79a50aeb4fcb67ac380c3bd8885cd56faf`](https://github.com/bouffalolab/bouffalo_sdk/tree/e6e8da79a50aeb4fcb67ac380c3bd8885cd56faf).
The SDK's license is in `LICENSE`.

| Archive | SDK path | SHA-256 |
| --- | --- | --- |
| `libbtblecontroller_bl616_ble1m10s1bredr0.a` | `components/wireless/bluetooth/btblecontroller/lib/libbtblecontroller_bl616_ble1m10s1bredr0.a` | `5f825edd951d0cbc7b0d3008fe3f9f42fe1d07f708b7a999a6a5fb47184bb555` |

It uses the radio that the Wi-Fi libraries set up. `ble_port.d` supplies what it
asks of the SDK, and sets the three modem registers whose values differ on the
BL808.

The SDK's smaller `ble1m0s1` variants cannot scan.
