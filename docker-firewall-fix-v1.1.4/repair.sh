#!/bin/sh
set -eu
umask 077

VERSION=V1.1.4
BASE=/root/tgeek-docker-fw-v1.1.2
BACKUP="$BASE/baseline"
GUARD=/etc/nftables.d/91-tgeek-docker-guard.nft
CONFIG=/etc/config/tgeek_docker_fw
OWNED="$BASE/owned-devices"
INSTALLED=/usr/libexec/tgeek-docker-fw-v112
SERVICE=/etc/init.d/tgeek-docker-fw-v112
ROOT=$(CDPATH= cd -- "$(dirname "$0")" && pwd)
SELF="$ROOT/repair.sh"

log() { echo "[TGEEK $VERSION] $*"; }
fail() { log "ERROR: $*" >&2; exit 1; }

port_valid() {
    case "$1" in
        ""|*[!0-9]*) return 1 ;;
    esac
    [ "$1" -ge 1 ] 2>/dev/null &&
    [ "$1" -le 65535 ] 2>/dev/null
}

device_valid() {
    case "$1" in
        docker0) return 0 ;;
        br-*)
            echo "$1" | grep -Eq '^br-[0-9a-f]{12}$'
            return $?
            ;;
    esac
    return 1
}

wan_valid() {
    case "$1" in
        ""|*[!A-Za-z0-9_.:-]*) return 1 ;;
        *) return 0 ;;
    esac
}

backend() {
    docker info --format '{{.FirewallBackend}}' 2>/dev/null
}

check_base() {
    [ "$(id -u)" = 0 ] || fail "需要 root 权限"

    . /etc/openwrt_release
    case "$DISTRIB_RELEASE" in
        25.12.6|25.12.7) ;;
        *) fail "仅支持 OpenWrt 25.12.6 或 25.12.7" ;;
    esac
    [ "$DISTRIB_ARCH" = x86_64 ] ||
        fail "仅支持 x86_64"

    for C in docker uci nft fw4 ubus jsonfilter \
        iptables-save ip6tables-save; do
        command -v "$C" >/dev/null 2>&1 ||
            fail "缺少命令 $C"
    done

    [ "$(docker version --format '{{.Server.Version}}')" = 29.6.1 ] ||
        fail "Docker 版本不是 29.6.1"

    [ "$(docker info --format '{{.Swarm.LocalNodeState}}')" = inactive ] ||
        fail "不支持 Swarm"

    DROOT=$(docker info --format '{{.DockerRootDir}}' | sed 's:/*$::')
    UROOT=$(uci -q get dockerd.globals.data_root | sed 's:/*$::')
    [ "$DROOT" = "$UROOT" ] ||
        fail "Docker 数据目录不一致"

    fw4 check >/dev/null || fail "FW4 检查失败"
}

preflight() {
    check_base

    case "$(backend)" in
        *nftables*) ;;
        *) fail "当前 Docker 尚未使用 nftables；本维护包不会盲目重启迁移" ;;
    esac

    [ "$(uci -q get dockerd.globals.firewall_backend || :)" = nftables ] ||
        fail "Docker nftables 尚未持久化到 UCI"

    [ -z "$(uci changes firewall)" ] ||
        fail "FW4 存在未提交修改，请先保存"
    [ -z "$(uci changes dockerd)" ] ||
        fail "Docker 存在未提交修改，请先保存"

    for OLD in tgeek-docker-firewall-fix tgeek-docker-fw; do
        if [ -e "/etc/init.d/$OLD" ]; then
            fail "旧管理服务仍存在：$OLD"
        fi
    done

    if [ -f "$GUARD" ]; then
        grep -q 'chain tgeek_docker_wan_guard' "$GUARD" ||
            fail "现有 Guard 不属于已识别的 TGEEK 规则"
    fi

    log "Docker 已使用原生 nftables"
    log "数据目录：$(docker info --format '{{.DockerRootDir}}')"
    log "现有容器数：$(docker ps -aq | wc -l)"
    log "不需要重启 Docker"
}

backup_cmd() {
    check_base
    mkdir -p "$BASE/snapshots"

    B="$BASE/snapshots/$(date +%Y%m%d-%H%M%S)-$$"
    mkdir -p "$B"

    cp -p /etc/config/firewall "$B/firewall"
    cp -p /etc/config/dockerd "$B/dockerd"
    cp -p /etc/config/network "$B/network"
    [ ! -f "$GUARD" ] || cp -p "$GUARD" "$B/guard"
    [ ! -f "$CONFIG" ] || cp -p "$CONFIG" "$B/config"

    docker ps -a > "$B/containers.txt"
    docker network ls > "$B/networks.txt"
    docker info > "$B/docker-info.txt"
    iptables-save > "$B/iptables.txt"
    ip6tables-save > "$B/ip6tables.txt"
    nft -a list ruleset > "$B/nftables.txt"

    log "备份完成：$B"
}

collect_bridges() {
    OUT="$1"
    echo docker0 > "$OUT"

    docker network ls -q --filter driver=bridge |
    while IFS= read -r ID; do
        [ -n "$ID" ] || continue

        INFO=$(docker network inspect -f \
          '{{.Name}}|{{.Id}}|{{index .Options "com.docker.network.bridge.name"}}' \
          "$ID") || exit 1

        NAME=${INFO%%|*}
        REST=${INFO#*|}
        FULLID=${REST%%|*}
        DEV=${REST#*|}

        case "$DEV" in
            ""|"<no value>"|"<nil>")
                if [ "$NAME" = bridge ]; then
                    DEV=docker0
                else
                    DEV="br-$(printf '%.12s' "$FULLID")"
                fi
                ;;
        esac

        if device_valid "$DEV"; then
            if [ "$DEV" = docker0 ] ||
               [ -d "/sys/class/net/$DEV" ]; then
                echo "$DEV"
            fi
        else
            log "WARN：跳过非标准 Docker Bridge 设备 $DEV" >&2
        fi
    done >> "$OUT"

    sort -u "$OUT" > "$OUT.sorted"
    mv "$OUT.sorted" "$OUT"
}

collect_wans() {
    OUT="$1"
    : > "$OUT"

    for SEC in $(uci show firewall |
      sed -n 's/^firewall\.\([^=]*\)=zone$/\1/p'); do

        ZNAME=$(uci -q get "firewall.$SEC.name" || :)
        case "$ZNAME" in
            wan|wan[0-9]*|wan_*) ;;
            *) continue ;;
        esac

        for DEV in $(uci -q get "firewall.$SEC.device" || :); do
            wan_valid "$DEV" && echo "$DEV" >> "$OUT"
        done

        for IFACE in $(uci -q get "firewall.$SEC.network" || :); do
            DEV=$(uci -q get "network.$IFACE.device" || :)
            wan_valid "$DEV" && echo "$DEV" >> "$OUT"

            PROTO=$(uci -q get "network.$IFACE.proto" || :)
            if [ "$PROTO" = pppoe ]; then
                echo "pppoe-$IFACE" >> "$OUT"
            fi

            DEV=$(ubus call "network.interface.$IFACE" status 2>/dev/null |
              jsonfilter -e '@.l3_device' 2>/dev/null || :)
            wan_valid "$DEV" && echo "$DEV" >> "$OUT"
        done
    done

    # Preserve previously protected WAN device names when offline.
    if [ -f "$GUARD" ]; then
        sed -n 's/.*iifname "\([^"]*\)" oifname "docker0".*/\1/p' \
          "$GUARD" |
        while IFS= read -r DEV; do
            wan_valid "$DEV" && echo "$DEV"
        done >> "$OUT"
    fi

    sort -u "$OUT" > "$OUT.sorted"
    mv "$OUT.sorted" "$OUT"

    [ -s "$OUT" ] || fail "无法识别 WAN 设备"
}

render_guard() {
    DEVFILE="$1"
    WANFILE="$2"
    OUT="$3"

    {
        echo 'chain tgeek_docker_wan_guard {'
        echo '    type filter hook forward priority filter - 2; policy accept;'

        while IFS= read -r WAN; do
            while IFS= read -r DEV; do

                for SEC in $(uci -q show tgeek_docker_fw |
                    sed -n 's/^tgeek_docker_fw\.\([^=]*\)=allow$/\1/p'); do

                    ENABLED=$(uci -q get "tgeek_docker_fw.$SEC.enabled" || echo 1)
                    [ "$ENABLED" = 1 ] || continue

                    PROTO=$(uci -q get "tgeek_docker_fw.$SEC.proto" || :)
                    HOST=$(uci -q get "tgeek_docker_fw.$SEC.host_port" || :)
                    CONT=$(uci -q get "tgeek_docker_fw.$SEC.container_port" || :)

                    case "$PROTO" in tcp|udp) ;; *) fail "非法协议" ;; esac
                    port_valid "$HOST" || fail "非法宿主机端口"
                    port_valid "$CONT" || fail "非法容器端口"

                    printf '    iifname "%s" oifname "%s" ct state new ct status dnat %s dport %s ct original proto-dst %s accept\n' \
                      "$WAN" "$DEV" "$PROTO" "$CONT" "$HOST"
                done

                printf '    iifname "%s" oifname "%s" ct state new counter drop\n' \
                  "$WAN" "$DEV"

            done < "$DEVFILE"
        done < "$WANFILE"

        echo '}'
    } > "$OUT"
}

zone_sync() {
    DEVFILE="$1"
    ADDED="$2"
    : > "$ADDED"

    EXISTING=$(uci -q get firewall.docker || :)
    if [ -z "$EXISTING" ]; then
        uci set firewall.docker=zone
        uci set firewall.docker.name=docker
        uci set firewall.docker.input=ACCEPT
        uci set firewall.docker.output=ACCEPT
        uci set firewall.docker.forward=ACCEPT
    else
        [ "$EXISTING" = zone ] || fail "Docker 区域类型冲突"
        [ "$(uci -q get firewall.docker.name)" = docker ] ||
            fail "Docker 区域名称冲突"
    fi

    # Remove only devices previously inserted by this patch.
    if [ -f "$OWNED" ]; then
        while IFS= read -r DEV; do
            [ -n "$DEV" ] || continue
            uci -q del_list firewall.docker.device="$DEV" || :
        done < "$OWNED"
    fi

    while IFS= read -r DEV; do
        [ -n "$DEV" ] || continue

        CURRENT=$(uci -q get firewall.docker.device || :)
        if ! printf '%s\n' "$CURRENT" |
          tr ' ' '\n' | grep -Fxq "$DEV"; then
            uci add_list firewall.docker.device="$DEV"
            echo "$DEV" >> "$ADDED"
        fi
    done < "$DEVFILE"

    OUT=$(uci -q get firewall.tgeek_docker_out || :)
    if [ -z "$OUT" ]; then
        uci set firewall.tgeek_docker_out=forwarding
        uci set firewall.tgeek_docker_out.src=docker
        uci set firewall.tgeek_docker_out.dest=wan
    else
        [ "$OUT" = forwarding ] || fail "已有同名非转发配置"
        [ "$(uci -q get firewall.tgeek_docker_out.src)" = docker ] ||
            fail "已有转发源不匹配"
        [ "$(uci -q get firewall.tgeek_docker_out.dest)" = wan ] ||
            fail "已有转发目标不匹配"
    fi

    uci commit firewall
}

sync_cmd() {
    [ -f "$CONFIG" ] || fail "尚未安装，配置文件不存在"

    if [ -n "$(uci changes firewall)" ]; then
        log "WARN：FW4 有待保存修改，跳过同步"
        return 1
    fi

    LOCK=/tmp/tgeek-docker-fw-v112.lock
    mkdir "$LOCK" 2>/dev/null || {
        log "同步已在进行中"
        return 0
    }

    T="/tmp/tgeek-docker-sync.$$"
    mkdir -p "$T"

    trap 'rm -rf "$T"; rmdir "$LOCK" 2>/dev/null || :' EXIT

    cp -p /etc/config/firewall "$T/firewall.old"
    [ ! -f "$GUARD" ] || cp -p "$GUARD" "$T/guard.old"
    [ ! -f "$OWNED" ] || cp -p "$OWNED" "$T/owned.old"

    collect_bridges "$T/bridges"
    collect_wans "$T/wans"
    render_guard "$T/bridges" "$T/wans" "$T/new.nft"
    zone_sync "$T/bridges" "$T/new-owned"

    mkdir -p /etc/nftables.d
    cp "$T/new.nft" "$GUARD"
    chmod 600 "$GUARD"

    NEED_RELOAD=1
    if cmp -s "$T/firewall.old" /etc/config/firewall &&
       [ -f "$T/guard.old" ] &&
       cmp -s "$T/guard.old" "$GUARD"; then
        NEED_RELOAD=0
    fi

    if [ "$NEED_RELOAD" = 1 ]; then
        if ! fw4 check >/dev/null 2>&1 ||
           ! /etc/init.d/firewall reload >/dev/null 2>&1; then

            log "同步失败，恢复修改前的 FW4"

            cp -p "$T/firewall.old" /etc/config/firewall
            if [ -f "$T/guard.old" ]; then
                cp -p "$T/guard.old" "$GUARD"
            else
                rm -f "$GUARD"
            fi

            /etc/init.d/firewall reload >/dev/null 2>&1 || :
            return 1
        fi
    fi

    cp "$T/new-owned" "$OWNED"
    log "Docker Bridge / WAN Guard 同步完成"
}

check_install() {
    check_base

    case "$(backend)" in
        *nftables*) log "PASS：Docker nftables 已运行" ;;
        *) fail "Docker 未使用 nftables" ;;
    esac

    [ "$(uci -q get dockerd.globals.firewall_backend || :)" = nftables ] ||
        fail "Docker 持久化后端不是 nftables"

    fw4 check >/dev/null || fail "FW4 检查失败"

    [ -f "$CONFIG" ] || fail "TGEEK 配置不存在"

    nft list chain inet fw4 tgeek_docker_wan_guard >/dev/null 2>&1 ||
        fail "WAN Guard 未加载"

    log "PASS：FW4 + Docker nftables + WAN Guard"
    log "当前容器数：$(docker ps -aq | wc -l)"

    if nft list table ip docker-bridges >/dev/null 2>&1; then
        log "PASS：Docker IPv4 原生规则表存在"
    else
        log "INFO：当前未检测到 Docker IPv4 规则表"
        log "没有容器时不因此判定修复失败"
    fi
}

install_cmd() {
    preflight

    if [ "${1:-}" != "--apply" ]; then
        log "只读预检查完成，尚未修改系统"
        log "正式安装：sh install.sh --apply"
        return 0
    fi

    mkdir -p "$BASE"
    if [ ! -d "$BACKUP" ]; then
        mkdir -p "$BACKUP"

        cp -p /etc/config/firewall "$BACKUP/firewall"
        cp -p /etc/config/dockerd "$BACKUP/dockerd"
        [ ! -f "$GUARD" ] || cp -p "$GUARD" "$BACKUP/guard"
        [ ! -f "$CONFIG" ] || cp -p "$CONFIG" "$BACKUP/config"

        [ -n "$(uci -q get firewall.docker || :)" ] ||
            touch "$BACKUP/zone-created"
        [ -n "$(uci -q get firewall.tgeek_docker_out || :)" ] ||
            touch "$BACKUP/out-created"
    fi

    if [ ! -f "$CONFIG" ]; then
        printf "config globals 'main'\n" > "$CONFIG"
        chmod 600 "$CONFIG"
    fi

    if ! sh "$SELF" sync; then
        log "安装同步失败，请检查 FW4"
        exit 1
    fi

    mkdir -p "$INSTALLED"
    for F in install.sh install.py backup.sh repair.sh verify.sh rollback.sh README.md; do
        cp "$ROOT/$F" "$INSTALLED/$F"
    done

    cat > "$SERVICE" <<'EOF'
#!/bin/sh /etc/rc.common
USE_PROCD=1
START=99
STOP=10

start_service() {
    procd_open_instance
    procd_set_param command /bin/sh /usr/libexec/tgeek-docker-fw-v112/repair.sh watch
    procd_set_param respawn 3600 5 5
    procd_close_instance
}
EOF

    chmod 755 "$SERVICE"
    "$SERVICE" enable
    "$SERVICE" start

    sh "$SELF" verify
    log "V1.1.4 防火墙规则已应用"
}

watch_cmd() {
    while :; do
        if docker info >/dev/null 2>&1; then
            sh "$SELF" sync >/dev/null 2>&1 || :

            docker events --filter type=network \
                --format '{{.Action}}' 2>/dev/null |
            while IFS= read -r ACTION; do
                sleep 2
                sh "$SELF" sync >/dev/null 2>&1 || :
            done
        fi
        sleep 5
    done
}

permission_cmd() {
    ACTION="$1"
    PROTO="${2:-}"
    HOST="${3:-}"
    CONT="${4:-}"

    case "$PROTO" in tcp|udp) ;; *) fail "协议必须是 tcp 或 udp" ;; esac
    port_valid "$HOST" || fail "宿主机端口无效"
    port_valid "$CONT" || fail "容器端口无效"

    [ -f "$CONFIG" ] || fail "尚未安装配置"

    SEC="allow_${PROTO}_${HOST}_${CONT}"
    TMP="/tmp/tgeek-docker-acl.$$"
    cp -p "$CONFIG" "$TMP"

    if [ "$ACTION" = allow ]; then
        uci set "tgeek_docker_fw.$SEC=allow"
        uci set "tgeek_docker_fw.$SEC.proto=$PROTO"
        uci set "tgeek_docker_fw.$SEC.host_port=$HOST"
        uci set "tgeek_docker_fw.$SEC.container_port=$CONT"
        uci set "tgeek_docker_fw.$SEC.enabled=1"
    else
        uci -q delete "tgeek_docker_fw.$SEC" || :
    fi

    uci commit tgeek_docker_fw

    if ! sh "$SELF" sync; then
        cp -p "$TMP" "$CONFIG"
        rm -f "$TMP"
        fail "授权修改失败，已恢复配置"
    fi

    rm -f "$TMP"
    log "$ACTION $PROTO $HOST -> $CONT 完成"
}

rollback_cmd() {
    [ -d "$BACKUP" ] || fail "没有 V1.1.2 安装前备份"

    if [ -f "$SERVICE" ]; then
        "$SERVICE" stop 2>/dev/null || :
        "$SERVICE" disable 2>/dev/null || :
        rm -f "$SERVICE"
    fi

    # Restore original firewall configuration. Changes made to
    # firewall after installation will also be reverted.
    cp -p "$BACKUP/firewall" /etc/config/firewall

    if [ -f "$BACKUP/guard" ]; then
        cp -p "$BACKUP/guard" "$GUARD"
    else
        rm -f "$GUARD"
    fi

    if [ -f "$BACKUP/config" ]; then
        cp -p "$BACKUP/config" "$CONFIG"
    else
        rm -f "$CONFIG"
    fi

    rm -f "$OWNED"

    fw4 check || fail "回滚后 FW4 检查失败"
    /etc/init.d/firewall reload ||
        fail "回滚后 FW4 reload 失败"

    log "V1.1.2 防火墙配置已回滚"
    log "Docker 服务及后端未被修改"
}

case "${1:-status}" in
    install) shift; install_cmd "$@" ;;
    backup) backup_cmd ;;
    sync) sync_cmd ;;
    verify) check_install ;;
    rollback) rollback_cmd ;;
    watch) watch_cmd ;;
    allow|deny)
        ACTION="$1"
        shift
        permission_cmd "$ACTION" "$@"
        ;;
    status)
        check_base
        log "Backend: $(backend)"
        docker network ls
        [ ! -f "$GUARD" ] || nft list chain inet fw4 tgeek_docker_wan_guard
        ;;
    *) fail "用法：install [--apply] | backup | sync | verify | rollback | allow | deny | status" ;;
esac
