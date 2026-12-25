#!/bin/sh
# Fetches the Realtek AmebaD files the WLAN and Bluetooth drivers need into DIR,
# keeping the ameba-rtos-d layout so a full SDK checkout also works as
# AMEBA_SDK_ROOT. Every file is pinned by commit and checked by SHA-256.
# Usage: tools/fetch_ameba_sdk.sh DIR
set -eu

dest=${1:?usage: fetch_ameba_sdk.sh DIR}
hci=component/common/bluetooth/realtek/sdk/board/amebad/src/hci
ref=7569200fb8304daa61a9f09ccf439ada38d6de2e
asdk=project/realtek_amebaD_va0_example/GCC-RELEASE/project_hp/asdk

while read -r sha path; do
    mkdir -p "$dest/$(dirname "$path")"
    curl -fsSL --retry 3 -o "$dest/$path" "https://raw.githubusercontent.com/Ameba-AIoT/ameba-rtos-d/$ref/$path"
    printf '%s  %s\n' "$sha" "$dest/$path" | sha256sum --check --quiet
done <<FILES
1235059a9a55c4d38be25e2da351098de30f23130c4083bdae8efedee372c5b4 $asdk/lib/application/lib_wlan.a
873f2aeb52eb4351114d723e0dd1c0c06577cc1aeaba85a48196fc5bf4965e67 $asdk/lib/application/lib_wps.a
69cda094546e51e04bba3c1ece7a61e097c60826fdfd6e4423b831f5a4ebcc75 $asdk/ld/rlx8721d_rom_symbol_acut.ld
ce460fc272e0b2b38a9152937067a5c29d44d56bbbc5bd2c493e5af8d4f8448c $hci/bt_normal_patch.c
FILES

# PROVIDE lets uRT's own definitions replace ROM routines it reimplements.
sed -n 's/^[[:space:]]*\([A-Za-z_][A-Za-z0-9_]*\)[[:space:]]*=[[:space:]]*\(0x[0-9a-fA-F]*\)[[:space:]]*;.*/PROVIDE(\1 = \2);/p' \
    "$dest/$asdk/ld/rlx8721d_rom_symbol_acut.ld" > "$dest/rom_symbols_provide.ld"
test -s "$dest/rom_symbols_provide.ld"

# The Bluetooth controller's firmware is a C array of byte literals. The driver imports it as a file.
python3 - "$dest/$hci/bt_normal_patch.c" "$dest/ameba_bt_patch.bin" <<'EOF'
import re, sys
source = open(sys.argv[1], encoding='latin-1').read()
array = source[source.index('rtlbt_fw[] = {'):].split('}')[0]
open(sys.argv[2], 'wb').write(bytes(int(b, 16) for b in re.findall(r'0x[0-9a-fA-F]{2}', array)))
EOF
printf '%s  %s\n' dac6f7a6b040dfc969acbbbe15b78eca420712ed9d8f652d3007d48396be24a1 "$dest/ameba_bt_patch.bin" | sha256sum --check --quiet
