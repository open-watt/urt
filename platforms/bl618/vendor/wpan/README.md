# BL616, BL618 and BL808 802.15.4 vendor library

The unmodified archive is from Bouffalo SDK v2.3.41, commit
[`c789267800a3bf9dd4a5d1514791a9a9562c002b`](https://github.com/bouffalolab/bouffalo_sdk/tree/c789267800a3bf9dd4a5d1514791a9a9562c002b).
The SDK's license is in `LICENSE`.

| Archive | SDK path | SHA-256 |
| --- | --- | --- |
| `liblmac154.a` | `components/wireless/lmac154/lmac154/lib/liblmac154_bl616.a` | `6da174879f46fdf54950327d65fa3cc161cb0678c9d00555b561ccd3ae02d59f` |

It is newer than the Wi-Fi and Bluetooth libraries, whose SDK has no 802.15.4
library. It works with their RF library: the only RF call it adds sets the
transmit power, and `wpan.d` supplies it.

`lmac154_init` and `lmac154_enableCoex` reset the radio arbiter's priorities.
Set the shared ones again afterwards, or Bluetooth loses its turn.

`lmac154_triggerParamTx` returns above zero when the radio is busy. The library
then keeps the frame in `lmac154_txParam_list` and sends it from its interrupt
handler. `lmac154_init` leaves that list alone, so `wpan.d` empties it, or a
frame left from before a restart would be sent forever.

Make the symbol `lmac154_recvInfo` global in a copy of the archive before
linking, with `objcopy --globalize-symbol`. In promiscuous mode the interrupt
handler passes a frame to the stack named by bits 29 and 30 of its first word,
which only a filtered frame sets. `wpan.d` sets bit 29, or the radio would hear
nothing until it had once run with its filter on. Recheck this when updating the
archive.

Pass `--wrap=mm_hw_idle_evt` and `--defsym=arch_memcpy=memcpy` to the linker.

## BL808

The BL808 has the same 802.15.4 block, and Bouffalo has no library for it. This
one drives it with three functions replaced by `src/urt/driver/bl808_m0/wpan.d`:

- `LMAC154_GET_MPDU` and `LMAC154_SET_MPDU`, because the frame buffers are 256
  bytes, twice the BL618's, with the length in the last word.
- `lmac154_writeTxAckFrame`, because a send with a set start time never reaches
  the air, so acknowledgements are started by hand.

Weaken all three in the same copy. The first two are local to the library, and
`objcopy` weakens only global symbols, so make them global in a step before.

The chip hears Wi-Fi or 802.15.4, never both, so the driver alternates between
them while Wi-Fi is open. The radio's power is not adjustable on the BL808: the
library leaves that to the BL618's RF library.
