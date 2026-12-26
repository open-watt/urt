#!/bin/sh
# Fetches the parts of Beken's IDK that a chip's radio drivers need into DIR, in
# their original layout, so a full SDK checkout also works as BK_IDK_ROOT. The
# commit id pins and verifies every file. Each chip needs its own DIR.
# Usage: tools/fetch_beken_idk.sh DIR [bk7258|bk7239n]
set -eu

dest=${1:?usage: fetch_beken_idk.sh DIR [bk7258|bk7239n]}
chip=${2:-bk7258}
case $chip in
    bk7258) ref=c73e6c9fe9ea1b8735ad12dbad1056fe83a9c26a bluetooth=bk7236 ;;
    bk7239n) ref=b54a2eeec03ad08afcbfb9b26a93ac0bdf449175 bluetooth=bk7239n ;;
    *) echo "no radio files known for $chip" >&2; exit 1 ;;
esac

git init -q "$dest"
git -C "$dest" sparse-checkout set --no-cone --stdin <<PATTERNS
/LICENSE
/include/**/*.h
/components/bk_libs/$chip/config/*.h
/components/bk_libs/$chip/libs/libwifi.a
/components/bk_libs/$chip/libs/libbk_phy.a
/components/bk_libs/$chip/libs/libbluetooth_controller_controller_only.a
/components/bk_libs/$chip/libs/libbk_coex.a
/components/bk_libs/$chip/libs/libproduct.a
/components/bk_libs/$chip/libs/libmac802154.a
/components/bk_bluetooth/soc/$bluetooth/bluetooth.c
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
/middleware/boards/$chip/vnd_cal/**
/middleware/soc/$chip/**/*.h
/middleware/soc/$chip/hal/*.c
/middleware/soc/$chip/sys_persist_config.csv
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
