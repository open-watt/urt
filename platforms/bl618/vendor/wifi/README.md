# BL616 / BL618 Wi-Fi vendor libraries

The unmodified archives and headers are from Bouffalo SDK commit
[`e6e8da79a50aeb4fcb67ac380c3bd8885cd56faf`](https://github.com/bouffalolab/bouffalo_sdk/tree/e6e8da79a50aeb4fcb67ac380c3bd8885cd56faf),
the revision pinned by Sipeed's M0P Dock examples. The SDK's license is in
`LICENSE`.

| Archive | SDK path | SHA-256 |
| --- | --- | --- |
| `libwifi6.a` | `components/wireless/wifi6/lib/libwifi6.a` | `c2327b4d624c0195de2cbaa5548beb2238f0a4d22025e9270e10d605e95504a9` |
| `librf.a` | `drivers/soc/bl616/rf/lib/librf.a` | `b902f6c885367ddd564183b66b875389b6117d13239806f73fd541a4dca0d83b` |

The Wi-Fi headers come from `components/wireless/wifi6/inc` and
`components/wireless/wifi6/bl6_os_adapter/include`. The RF headers come from
`drivers/soc/bl616/rf/inc`. Keep these headers and archives on the same revision.

Compile the matching lwIP sources and the frame adapter with the SDK's
`-fshort-enums`. The radio's station authentication code accesses the
`netconn` receive mailbox at byte 16 and its event callback at byte 44.
The frame adapter asserts both offsets. It sends EAPOL frames through
`net_eth_receive` on the TCP/IP thread for the vendor supplicant, while
OpenWatt handles ordinary Ethernet traffic and DHCP.
