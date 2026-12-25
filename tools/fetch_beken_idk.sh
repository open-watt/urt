#!/bin/sh
# Fetches the parts of Beken's IDK the BK7258 radio drivers need into DIR, in
# their original layout, so a full SDK checkout also works as BK_IDK_ROOT. The
# commit id pins and verifies every file.
# Usage: tools/fetch_beken_idk.sh DIR
set -eu

dest=${1:?usage: fetch_beken_idk.sh DIR}
ref=c73e6c9fe9ea1b8735ad12dbad1056fe83a9c26a

git init -q "$dest"
git -C "$dest" sparse-checkout set --no-cone --stdin <<PATTERNS
/LICENSE
/include/**/*.h
/components/bk_libs/bk7258/config/*.h
/components/bk_libs/bk7258/libs/libwifi.a
/components/bk_libs/bk7258/libs/libbk_phy.a
/components/bk_libs/bk7258/libs/libbluetooth_controller_controller_only.a
/components/bk_bluetooth/soc/bk7236/bluetooth.c
/components/bk_bluetooth/feat_config/*
/components/bk_wifi/include/**/*.h
/components/bk_wifi/src/*
/components/bk_phy/src/*
/components/bk_common/*.c
/components/bk_*/include/**/*.h
/components/bk_cli/**/*.h
/components/temp_detect/**/*.h
/components/lwip_intf_v2_1/dhcpd/*.h
/components/lwip_intf_v2_1/lwip-2.1.2/port/**/*.h
/components/lwip_intf_v2_1/lwip-2.1.2/src/include/**/*.h
/components/wpa_supplicant-2.10/**/*.h
/middleware/arch/cm33/include/**/*.h
/middleware/boards/bk7258/vnd_cal/**
/middleware/soc/bk7258/**/*.h
/middleware/soc/bk7258/hal/*.c
/middleware/soc/common/**/*.h
/middleware/driver/**/*.h
/middleware/driver/pmu/*.c
/middleware/driver/sys_ctrl/*.c
PATTERNS
git -C "$dest" config remote.origin.url https://github.com/bekencorp/bk_idk
git -C "$dest" config remote.origin.promisor true
git -C "$dest" config remote.origin.partialclonefilter blob:none
git -C "$dest" fetch -q --depth 1 --filter=blob:none origin "$ref"
git -C "$dest" -c advice.detachedHead=false checkout -q "$ref"
