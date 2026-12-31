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

The radio adapter requires no lwIP sources or headers. Compile both
`frame_io.c` and `supplicant.c` with the SDK's `-fshort-enums`. Pass
`--wrap` to the linker for `net_l2_socket_create`, `net_l2_socket_delete`,
`net_quick_dhcp_restore` and `net_quick_dhcp_stop`. These replace the
vendor's private socket mailbox and cached DHCP state.

Pass `--wrap` for `chan_tbtt_start` too. `wifi.d` uses it to correct the
count of open beacon windows when a slow main loop opens one twice, which
would otherwise stop all scans. The offsets it reads come from
`chan_tbtt_start` and `chan_bcn_to_evt` in this archive's `chan.c.o`.

Pass `--wrap` for `fhost_cntrl_cfgrwnx_cmd_send` and `fhost_rx_set_mgmt_cb` for
the second access point. The archive's manager runs one, so `wifi.d` starts the
other through the layer below it, on the station's interface. The first option
keeps that interface an access point while the supplicant attaches, and removes
a client from one access point before it joins the other. The second gives each
management frame to the access point it was sent to.

Pass `--wrap` for `fhost_tx_start` too. `frame_io.c` uses it to discard a
frame from a station that has left its network. A build without the option can
still link, but its Wi-Fi can hang until a reset when the network is lost during
key exchange. When updating the archive, recheck the two offsets it relies on:
the MAC interface pointer at 88 in the driver's interface, which
`fhost_tx_req` loads, and the transmit lock at 1592 in `fhost_tx_env`, which
`fhost_tx_start` takes. It also relies on the fibre scheduler being cooperative.

`frame_io.c` implements the packet and interface layouts used by the
archive. TX headroom comes from the blob. TX frames live in the radio
RAM left after `.wifibss`, because transmit DMA from OCRAM never
completes. RX buffers return to the radio via its release callback. Ethernet frames go to the application
except EAPOL, which goes to the matching interface's supplicant queue.

Pass `--wrap` for `rxu_cntrl_frame_handle` too. The archive delivers and
forwards data from a client that has associated but not logged in, encrypted or
not. `frame_io.c` drops it until the client's port opens, except for EAPOL
addressed to the access point. A build without the option can still link, but
lets that data in. When updating the archive, recheck the descriptor offsets 28
and 84, and the 560-byte station records with the port state at 52, where 2
means open.

Pass `--wrap` for `tx_desc_init_for_fhost` too, or a bridging station's frames
go out as ordinary ones. The archive looks a frame's station up by destination,
which may be a device behind that station. `frame_io.c` addresses the frame to
the station, then restores the destination and sets the four-address flag (0x100)
in the descriptor. When updating the archive, recheck the destination at 34 in
the descriptor, the receive notes at 76 and the aggregate's parts at 80 in the
receive buffer, and the flag at 95 in the driver's interface that turns off
forwarding between clients.

The archive was built with the SDK's `lwipopts.h` and `LWIP_DHCP` set to 1.
That adds one client pointer to `struct netif`. The offsets asserted in both
files match the SDK's lwIP headers compiled with those options for RV32.

The archive calls `lwip_*` entry points for loopback datagrams between
its own tasks. `supplicant.c` implements those calls as local queues.
The queues share the radio fibre scheduler and never emit IP packets.
When updating the archive, recheck the layouts and test WPA association,
DHCP, reconnects and simultaneous AP and STA traffic.
