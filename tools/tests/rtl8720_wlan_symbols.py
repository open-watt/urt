#!/usr/bin/env python3
"""Check that an image linked with Realtek's WLAN driver holds no RTOS or lwIP code,
and none of the driver's own logins and old ciphers, which uRT replaces.

Every symbol defined in the final ELF is examined, whichever archive or source
it came from, so neither a vendor update nor a new caller can pull them in.

Usage: rtl8720_wlan_symbols.py ELF [NM]
"""
import re
import subprocess
import sys

FORBIDDEN = re.compile(
    r'(x|v|ux|pc|pv|ul|e|prv)(Task|Queue|Semaphore|Timer|Event|Stream|Message|Port|List|Co)[A-Z]\w*'
    r'|(os|rt)_?(Thread|Mutex|Semaphore|Kernel|Message)\w*'
    r'|(pbuf|netif|netifapi|tcpip|lwip|etharp|ethernetif|ip4|ip6|icmp|igmp|dhcp|tcp|udp|memp|LwIP)_\w+'
    r'|sys_(arch|init|now|sem|mutex|mbox|thread|timeout|untimeout|check_timeouts|msleep|jiffies)\w*'
    r'|DecWPA2KeyData|rtw_sae_process_peer_commit|rtw_(tkip|wep|gcmp)_(en|de)crypt|omac1_aes_128')

# uRT defines these itself, as the driver calls them by name.
PROVIDED = {'vTaskDelay', 'xTaskGetTickCount', 'netif_rx', 'netif_is_valid_IP', 'netif_post_sleep_processing'}


def forbidden(symbols):
    return sorted(s for s in symbols if FORBIDDEN.fullmatch(s) and s not in PROVIDED)


def main():
    nm = sys.argv[2] if len(sys.argv) > 2 else 'arm-none-eabi-nm'
    out = subprocess.run([nm, '--defined-only', '--format=posix', sys.argv[1]], check=True, capture_output=True, text=True)
    symbols = {line.split()[0] for line in out.stdout.splitlines()}
    assert 'rltk_wlan_init' in symbols, 'the image does not contain the driver'

    planted = {'DecWPA2KeyData', 'xQueueGenericSend', 'vTaskStartScheduler', 'xTaskCreate', 'pbuf_alloc', 'sys_mbox_post', 'tcpip_init'}
    assert forbidden(planted | PROVIDED) == sorted(planted)

    bad = forbidden(symbols)
    if bad:
        sys.exit('unwanted code is linked: ' + ' '.join(bad))


if __name__ == '__main__':
    main()
