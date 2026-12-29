#!/usr/bin/env bash
# debian-bbrv3.sh - 在 Debian 12/13 (x86_64) 上安装 XanMod 内核（内置 BBRv3）
# 用法:
#   bash debian-bbrv3.sh [--branch lts|main] [--check-only] [--yes] [--reboot]
# 默认分支 lts：更新节奏慢、对 1c1g 和 DKMS 模块更友好；main 为最新主线（仅 Debian 13）。
# 非 x86_64 机器无法装 XanMod，脚本会改为启用系统原生 BBR（v1）。
set -Eeuo pipefail

BRANCH="lts"
CHECK_ONLY=0
ASSUME_YES=0
DO_REBOOT=0
KEYRING="/etc/apt/keyrings/xanmod-archive-keyring.gpg"
KEY_FINGERPRINT="D38D7D1DA1349567ADED882D86F7D09EE734E623"
SYSCTL_FILE="/etc/sysctl.d/99-mserv-bbr.conf"

log()  { printf '\033[32m%s\033[0m\n' "$*"; }
warn() { printf '\033[33m%s\033[0m\n' "$*" >&2; }
die()  { printf '\033[31m错误: %s\033[0m\n' "$*" >&2; exit 1; }

usage() { sed -n '2,6p' "$0" | sed 's/^# \{0,1\}//'; }

confirm() {
    [[ $ASSUME_YES -eq 1 ]] && return 0
    local ans
    read -r -p "$1 [y/N]: " ans
    [[ "$ans" == "y" || "$ans" == "Y" ]]
}

write_bbr_sysctl() {
    mkdir -p /etc/sysctl.d
    cat > "$SYSCTL_FILE" <<'EOF'
# mserv debian-bbrv3.sh
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
EOF
    if sysctl -p "$SYSCTL_FILE" >/dev/null 2>&1; then
        log "已写入并应用 $SYSCTL_FILE"
        sysctl net.core.default_qdisc net.ipv4.tcp_congestion_control
    else
        warn "sysctl 应用失败（容器或内核不支持 BBR 时会出现），重启后请手动核对"
    fi
}

enable_native_bbr() {
    # ARM 等非 x86_64：只能用发行版内核自带的 BBRv1
    warn "当前架构 $(uname -m) 不支持 XanMod，改为启用系统原生 BBR（v1）"
    if [[ $CHECK_ONLY -eq 1 ]]; then
        echo "可用拥塞控制算法: $(sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null || echo 未知)"
        return 0
    fi
    [[ $EUID -eq 0 ]] || die "请以 root 运行"
    confirm "确认启用原生 BBR？" || die "已取消"
    write_bbr_sysctl
    log "原生 BBR 已启用（无需重启；若上面 sysctl 报错则未生效）"
}

detect_psabi_level() {
    # 用动态链接器报告的 x86-64 psABI 等级选包，封顶 v3（XanMod 无 v4 元包）
    local ld help
    for ld in /lib64/ld-linux-x86-64.so.2 /lib/x86_64-linux-gnu/ld-linux-x86-64.so.2; do
        [[ -x "$ld" ]] && break
        ld=""
    done
    if [[ -n "$ld" ]]; then
        help="$("$ld" --help 2>/dev/null || true)"
        if grep -q 'x86-64-v3 (supported' <<<"$help"; then echo 3; return; fi
        if grep -q 'x86-64-v2 (supported' <<<"$help"; then echo 2; return; fi
        echo 1; return
    fi
    # 兜底：按 CPU 标志粗判
    if grep -qm1 'avx2' /proc/cpuinfo; then echo 3
    elif grep -qm1 'sse4_2' /proc/cpuinfo; then echo 2
    else echo 1; fi
}

check_secure_boot() {
    if command -v mokutil >/dev/null 2>&1; then
        if mokutil --sb-state 2>/dev/null | grep -qi 'enabled'; then
            die "Secure Boot 已启用：XanMod 内核未签名，重启后无法加载。请先在 BIOS/UEFI 或服务商面板关闭 Secure Boot"
        fi
    elif [[ -d /sys/firmware/efi ]]; then
        warn "未找到 mokutil，无法确认 Secure Boot 状态；若重启后仍是旧内核，请检查是否开启了 Secure Boot"
    fi
}

main() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --branch)
                shift
                [[ "${1:-}" == "lts" || "${1:-}" == "main" ]] || die "--branch 只能是 lts 或 main"
                BRANCH="$1" ;;
            --check-only) CHECK_ONLY=1 ;;
            --yes|-y) ASSUME_YES=1 ;;
            --reboot) DO_REBOOT=1 ;;
            -h|--help) usage; exit 0 ;;
            *) die "未知参数: $1（bash $0 --help 查看用法）" ;;
        esac
        shift
    done

    local arch
    arch="$(uname -m)"
    if [[ "$arch" != "x86_64" ]]; then
        enable_native_bbr
        return 0
    fi

    [[ -r /etc/os-release ]] || die "找不到 /etc/os-release"
    # shellcheck disable=SC1091
    . /etc/os-release
    [[ "${ID:-}" == "debian" ]] || die "本脚本仅支持 Debian，当前系统: ${ID:-未知}"
    local codename="${VERSION_CODENAME:-}"
    case "$codename" in
        trixie) ;;
        bookworm)
            if [[ "$BRANCH" == "main" ]]; then
                warn "Debian 12 (bookworm) 的 XanMod 源只有 LTS 分支，已自动切换"
                BRANCH="lts"
            fi
            ;;
        *) die "仅支持 Debian 13 (trixie) / 12 (bookworm)，当前: ${VERSION_ID:-未知} ${codename}" ;;
    esac

    local level pkg
    level="$(detect_psabi_level)"
    if [[ "$BRANCH" == "main" && "$level" -lt 2 ]]; then
        warn "CPU 仅支持 x86-64-v1，MAIN 分支无此包，已切换到 LTS"
        BRANCH="lts"
    fi
    if [[ "$BRANCH" == "lts" ]]; then
        pkg="linux-xanmod-lts-x64v${level}"
    else
        pkg="linux-xanmod-x64v${level}"
    fi

    echo "系统: Debian ${VERSION_ID:-} (${codename}) / ${arch}"
    echo "CPU 等级: x86-64-v${level}，分支: ${BRANCH}，将安装: ${pkg}"
    echo "当前内核: $(uname -r)"

    if [[ $CHECK_ONLY -eq 1 ]]; then
        check_secure_boot
        log "检查完成，未做任何修改"
        return 0
    fi

    [[ $EUID -eq 0 ]] || die "请以 root 运行（sudo bash $0 ...）"
    check_secure_boot

    local free_mb
    free_mb="$(df -Pm / | awk 'NR==2 { print $4 }')"
    (( free_mb >= 1024 )) || die "根分区可用空间仅 ${free_mb}MB，装内核至少预留 1024MB"

    confirm "确认安装 XanMod 内核 ${pkg}？（原内核保留，可在 GRUB 菜单回退）" || die "已取消"

    export DEBIAN_FRONTEND=noninteractive
    apt-get update
    apt-get install -y ca-certificates wget gnupg

    log "配置 XanMod 软件源（suite=${codename}）..."
    install -m 0755 -d /etc/apt/keyrings
    local tmpkey
    tmpkey="$(mktemp)"
    # shellcheck disable=SC2064
    trap "rm -f '$tmpkey'" EXIT
    wget -qO "$tmpkey" https://dl.xanmod.org/archive.key
    gpg --dearmor --yes -o "$KEYRING" "$tmpkey"
    local fp
    fp="$(gpg --quiet --show-keys --with-colons "$KEYRING" | awk -F: '$1=="fpr" { print $10; exit }')"
    [[ "$fp" == "$KEY_FINGERPRINT" ]] || die "XanMod 密钥指纹不匹配（得到 ${fp:-空}），已中止，未添加软件源"
    # 清掉旧版脚本可能留下的 releases suite 源，避免重复/失效源
    rm -f /etc/apt/sources.list.d/xanmod-release.list
    cat > /etc/apt/sources.list.d/xanmod-release.sources <<EOF
Types: deb
URIs: https://deb.xanmod.org
Suites: ${codename}
Components: main
Architectures: amd64
Signed-By: ${KEYRING}
EOF

    apt-get update
    apt-get install -y "$pkg"

    write_bbr_sysctl
    warn "注意：重启前运行的仍是旧内核，此时 bbr 是 v1；重启进入 XanMod 后才是 BBRv3"

    log "XanMod 内核安装完成。重启后验证："
    echo "  uname -r    # 应含 xanmod"
    echo "  sysctl net.ipv4.tcp_congestion_control net.core.default_qdisc"

    if [[ $DO_REBOOT -eq 1 ]]; then
        log "正在重启..."
        reboot
    elif confirm "是否立即重启？"; then
        reboot
    else
        echo "请稍后手动执行 reboot"
    fi
}

main "$@"
