#!/bin/sh
set -eu
D=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
command -v python3 >/dev/null || { echo '需要从 OpenWrt 官方源安装 python3' >&2; exit 1; }
exec python3 "$D/install.py" "$@"
