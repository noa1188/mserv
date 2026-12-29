#!/usr/bin/env bash
# swap.sh - Linux VPS 一键添加/删除 swap（针对 1c1g 优化）
# 用法:
#   bash swap.sh                 交互菜单
#   bash swap.sh add [MB]        添加 swap（不填大小则交互询问）
#   bash swap.sh remove          删除本脚本创建的 /swapfile
#   bash swap.sh status          查看状态
# 选项: --yes 跳过确认  --no-tune 不改内核参数
set -Eeuo pipefail

SWAPFILE="/swapfile"
SYSCTL_FILE="/etc/sysctl.d/99-mserv-swap.conf"
ASSUME_YES=0
TUNE=1

log()  { printf '\033[32m%s\033[0m\n' "$*"; }
warn() { printf '\033[33m%s\033[0m\n' "$*" >&2; }
die()  { printf '\033[31m错误: %s\033[0m\n' "$*" >&2; exit 1; }

usage() {
    sed -n '2,8p' "$0" | sed 's/^# \{0,1\}//'
}

need_root() {
    [[ $EUID -eq 0 ]] || die "请以 root 运行（sudo bash $0 ...）"
}

check_environment() {
    # OpenVZ / LXC / Docker 等容器里通常无权创建 swap，提前说清而不是中途失败
    if [[ -d /proc/vz ]]; then
        die "检测到 OpenVZ，容器内无法自行添加 swap，请联系服务商调整配额"
    fi
    if command -v systemd-detect-virt >/dev/null 2>&1; then
        local virt
        virt="$(systemd-detect-virt --container 2>/dev/null || true)"
        if [[ -n "$virt" && "$virt" != "none" ]]; then
            die "检测到容器环境（$virt），容器内无法自行添加 swap"
        fi
    fi
    [[ -f /.dockerenv ]] && die "检测到 Docker 容器，容器内无法自行添加 swap"
    return 0
}

confirm() {
    [[ $ASSUME_YES -eq 1 ]] && return 0
    local ans
    read -r -p "$1 [y/N]: " ans
    [[ "$ans" == "y" || "$ans" == "Y" ]]
}

fstab_has_swapfile() {
    awk -v f="$SWAPFILE" '$1 == f { found=1 } END { exit !found }' /etc/fstab
}

swapfile_active() {
    awk -v f="$SWAPFILE" '$1 == f { found=1 } END { exit !found }' /proc/swaps
}

other_swap_exists() {
    # /proc/swaps 第一行是表头；存在非 /swapfile 的条目即视为已有其他 swap/zram
    awk -v f="$SWAPFILE" 'NR > 1 && $1 != f { found=1 } END { exit !found }' /proc/swaps
}

create_swapfile() {
    local size_mb="$1" fstype
    fstype="$(stat -f -c %T / 2>/dev/null || echo unknown)"
    if [[ "$fstype" == "btrfs" ]]; then
        # btrfs 上的 swapfile 必须 NODATACOW 且预分配，dd 回退解决不了
        if command -v btrfs >/dev/null 2>&1; then
            btrfs filesystem mkswapfile --size "${size_mb}M" "$SWAPFILE"
        else
            truncate -s 0 "$SWAPFILE"
            chattr +C "$SWAPFILE"
            fallocate -l "${size_mb}M" "$SWAPFILE"
        fi
    elif ! fallocate -l "${size_mb}M" "$SWAPFILE" 2>/dev/null; then
        warn "fallocate 不可用，改用 dd 创建（较慢）..."
        dd if=/dev/zero of="$SWAPFILE" bs=1M count="$size_mb" status=progress
    fi
    chmod 600 "$SWAPFILE"
}

rollback_add() {
    warn "创建失败，正在回滚..."
    if swapfile_active; then
        swapoff "$SWAPFILE" 2>/dev/null || true
    fi
    rm -f "$SWAPFILE"
}

apply_tuning() {
    cat > "$SYSCTL_FILE" <<'EOF'
# mserv swap.sh: 小内存 VPS 减少主动换出
vm.swappiness = 10
vm.vfs_cache_pressure = 50
EOF
    sysctl -p "$SYSCTL_FILE" >/dev/null
    log "内核参数已写入 $SYSCTL_FILE（swappiness=10, vfs_cache_pressure=50）"
}

add_swap() {
    need_root
    check_environment

    if [[ -e "$SWAPFILE" ]] || fstab_has_swapfile || swapfile_active; then
        die "$SWAPFILE 已存在或已在 fstab 中，请先执行 bash $0 remove"
    fi
    if other_swap_exists; then
        warn "检测到系统已有其他 swap/zram："
        swapon --show || true
        confirm "仍要再添加一个 swapfile 吗？" || die "已取消"
    fi

    local mem_mb recommend size_mb="${1:-}"
    mem_mb="$(awk '/MemTotal/ { printf "%d", $2/1024 }' /proc/meminfo)"
    recommend=$(( mem_mb / 2 ))
    (( recommend < 512 )) && recommend=512
    (( recommend > 2048 )) && recommend=2048

    if [[ -z "$size_mb" ]]; then
        log "当前内存 ${mem_mb}MB，推荐 swap ${recommend}MB（1c1g 建议 512M~1G）"
        read -r -p "请输入 swap 大小 MB（直接回车用推荐值）: " size_mb
        size_mb="${size_mb:-$recommend}"
    fi
    [[ "$size_mb" =~ ^[0-9]+$ ]] || die "大小必须是整数 MB"
    (( size_mb >= 128 && size_mb <= 8192 )) || die "大小需在 128~8192 MB 之间"

    local free_mb reserve_mb=512
    free_mb="$(df -Pm / | awk 'NR==2 { print $4 }')"
    if (( free_mb < size_mb + reserve_mb )); then
        die "磁盘空间不足：可用 ${free_mb}MB，需要 ${size_mb}MB 且至少保留 ${reserve_mb}MB"
    fi

    log "正在创建 ${size_mb}MB swapfile..."
    # 任一步失败都回滚，不写 fstab、不报成功
    if ! create_swapfile "$size_mb"; then rollback_add; die "创建 swapfile 失败"; fi
    if ! mkswap "$SWAPFILE" >/dev/null; then rollback_add; die "mkswap 失败"; fi
    if ! swapon "$SWAPFILE"; then rollback_add; die "swapon 失败（文件系统或内核不支持）"; fi

    cp -a /etc/fstab "/etc/fstab.bak.$(date +%Y%m%d%H%M%S)"
    printf '%s none swap defaults 0 0\n' "$SWAPFILE" >> /etc/fstab

    if [[ $TUNE -eq 1 ]]; then
        apply_tuning || warn "内核参数应用失败，可手动检查 $SYSCTL_FILE"
    fi

    log "swap 创建成功，当前状态："
    swapon --show
    free -h
}

remove_swap() {
    need_root
    if [[ ! -e "$SWAPFILE" ]] && ! fstab_has_swapfile; then
        die "未发现 $SWAPFILE，无需删除"
    fi
    confirm "确认删除 $SWAPFILE？" || die "已取消"

    if swapfile_active; then
        log "正在关闭 $SWAPFILE（只关这一个，不影响其他 swap）..."
        # 关不掉就停下，绝不兜底 swapoff -a、绝不强删正在使用的文件
        swapoff "$SWAPFILE" || die "swapoff 失败，可能内存不足以回收已换出页面；未做任何删除"
    fi

    cp -a /etc/fstab "/etc/fstab.bak.$(date +%Y%m%d%H%M%S)"
    local tmp
    tmp="$(mktemp)"
    awk -v f="$SWAPFILE" '$1 != f' /etc/fstab > "$tmp"
    cat "$tmp" > /etc/fstab
    rm -f "$tmp" "$SWAPFILE"

    if [[ -f "$SYSCTL_FILE" ]]; then
        rm -f "$SYSCTL_FILE"
        sysctl -w vm.swappiness=60 >/dev/null 2>&1 || true
        sysctl -w vm.vfs_cache_pressure=100 >/dev/null 2>&1 || true
        log "已移除 $SYSCTL_FILE 并恢复内核参数默认值"
    fi
    log "swap 已删除"
    free -h
}

show_status() {
    echo "== swap 设备 =="
    swapon --show 2>/dev/null || echo "（无）"
    echo "== 内存 =="
    free -h
    echo "== fstab =="
    grep -E 'swap' /etc/fstab || echo "（fstab 无 swap 条目）"
    echo "== 内核参数 =="
    sysctl vm.swappiness vm.vfs_cache_pressure 2>/dev/null || true
    [[ -f "$SYSCTL_FILE" ]] && echo "调优文件: $SYSCTL_FILE"
    return 0
}

main() {
    local cmd="" size=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            add|remove|status) cmd="$1" ;;
            --yes|-y) ASSUME_YES=1 ;;
            --no-tune) TUNE=0 ;;
            -h|--help) usage; exit 0 ;;
            [0-9]*) size="$1" ;;
            *) die "未知参数: $1（bash $0 --help 查看用法）" ;;
        esac
        shift
    done

    case "$cmd" in
        add) add_swap "$size" ;;
        remove) remove_swap ;;
        status) show_status ;;
        "")
            echo "Linux VPS 一键添加/删除 swap"
            echo "1) 添加 swap"
            echo "2) 删除 swap"
            echo "3) 查看状态"
            local num
            read -r -p "请输入数字 [1-3]: " num
            case "$num" in
                1) add_swap "$size" ;;
                2) remove_swap ;;
                3) show_status ;;
                *) die "输入无效" ;;
            esac
            ;;
    esac
}

main "$@"
