#!/bin/sh
D=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
exec sh "$D/repair.sh" "rollback" "$@"
