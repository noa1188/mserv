#!/usr/bin/env bash
# reinstall.sh - 网络重装系统（Debian 13/12、Ubuntu 24.04/22.04）
# 底层使用 leitbogioro/Tools 的 InstallNET.sh，固定 commit + sha256 校验后才执行。
# 警告：重装会清空整块系统盘！执行前务必备份，并确认服务商面板能进 VNC/救援模式。
# 用法:
#   bash reinstall.sh [--dry-run] [--nomemcheck]
#   --dry-run      只走完问答并打印将执行的命令，不下载、不重装
#   --nomemcheck   跳过上游内存检查（仅排障用，不保证装成功，默认不加）
set -Eeuo pipefail

UPSTREAM_COMMIT="2b95e296be3784ad3a4c5150a8ea9878931e4513"
UPSTREAM_SHA256="423779ae6bbc3410fe5c3b32ae1aeaf079531e9bd00572b391095d442899c1ce"
UPSTREAM_URL="https://raw.githubusercontent.com/leitbogioro/Tools/${UPSTREAM_COMMIT}/Linux_reinstall/InstallNET.sh"

DRY_RUN=0
NOMEMCHECK=0

log()  { printf '\033[32m%s\033[0m\n' "$*"; }
warn() { printf '\033[33m%s\033[0m\n' "$*" >&2; }
die()  { printf '\033[31m错误: %s\033[0m\n' "$*" >&2; exit 1; }

usage() { sed -n '2,9p' "$0" | sed 's/^# \{0,1\}//'; }

ask() { # ask 提示 默认值 -> 输出答案
    local prompt="$1" def="${2:-}" ans
    if [[ -n "$def" ]]; then
        read -r -p "${prompt} [${def}]: " ans
        echo "${ans:-$def}"
    else
        read -r -p "${prompt}: " ans
        echo "$ans"
    fi
}

generate_password() {
    # 20 位字母数字，避免特殊符号在上游 sed 处理时出问题
    if command -v openssl >/dev/null 2>&1; then
        openssl rand -base64 24 | tr -dc 'A-Za-z0-9' | head -c 20
    else
        tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 20
    fi
    echo
}

read_password() {
    local p1 p2
    while true; do
        read -r -s -p "设置重装后的 root 密码（至少 12 位；直接回车自动生成强密码）: " p1
        echo
        if [[ -z "$p1" ]]; then
            GENERATED_PWD="$(generate_password)"
            warn "已生成随机密码，请立即保存（只显示这一次）: ${GENERATED_PWD}"
            CUSTOM_PWD="$GENERATED_PWD"
            return 0
        fi
        if [[ ! "$p1" =~ ^[A-Za-z0-9._!@#%+=:-]{12,64}$ ]]; then
            warn "密码需 12~64 位，仅限字母数字和 . _ ! @ # % + = : -（空格和引号会让上游脚本出错）"
            continue
        fi
        read -r -s -p "再输一次确认: " p2
        echo
        [[ "$p1" == "$p2" ]] || { warn "两次输入不一致，请重试"; continue; }
        CUSTOM_PWD="$p1"
        return 0
    done
}

show_preflight() {
    echo "=============================================================="
    echo " 当前机器信息（请核对，重装将清空系统盘）"
    echo "=============================================================="
    echo "主机名: $(hostname 2>/dev/null || echo 未知)"
    if [[ -r /etc/os-release ]]; then
        # shellcheck disable=SC1091
        ( . /etc/os-release; echo "当前系统: ${PRETTY_NAME:-未知}" )
    fi
    echo "架构: $(uname -m)    内存: $(awk '/MemTotal/ { printf "%dMB", $2/1024 }' /proc/meminfo)"
    echo "磁盘:"
    lsblk -d -o NAME,SIZE,TYPE 2>/dev/null | sed 's/^/  /' || true
    echo "IPv4: $(ip -4 -o addr show scope global 2>/dev/null | awk '{ print $2, $4 }' | head -3 | tr '\n' ';' || true)"
    echo "IPv6: $(ip -6 -o addr show scope global 2>/dev/null | awk '{ print $2, $4 }' | head -3 | tr '\n' ';' || true)"
    echo "默认网关: $(ip route show default 2>/dev/null | head -1 || echo 未知)"
    echo "=============================================================="
}

main() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --dry-run) DRY_RUN=1 ;;
            --nomemcheck) NOMEMCHECK=1 ;;
            -h|--help) usage; exit 0 ;;
            *) die "未知参数: $1（bash $0 --help 查看用法）" ;;
        esac
        shift
    done

    if [[ $DRY_RUN -eq 0 ]]; then
        [[ $EUID -eq 0 ]] || die "请以 root 运行（sudo bash $0）"
    fi
    for cmd in wget ip awk grep sha256sum; do
        command -v "$cmd" >/dev/null 2>&1 || die "缺少命令 $cmd，请先安装（如 apt-get install -y wget iproute2 gawk grep coreutils）"
    done

    show_preflight

    echo "请选择要重装的系统:"
    echo "  1) Debian 13 (Trixie)   【推荐：当前 stable】"
    echo "  2) Debian 12 (Bookworm) 【兼容选项，已转入 LTS】"
    echo "  3) Ubuntu 24.04 LTS"
    echo "  4) Ubuntu 22.04 LTS"
    echo "  0) 退出"
    local choice os_flag os_name is_debian=0
    choice="$(ask "请输入编号" "1")"
    case "$choice" in
        1) os_flag=(-debian 13);    os_name="Debian 13";    is_debian=1 ;;
        2) os_flag=(-debian 12);    os_name="Debian 12";    is_debian=1 ;;
        3) os_flag=(-ubuntu 24.04); os_name="Ubuntu 24.04" ;;
        4) os_flag=(-ubuntu 22.04); os_name="Ubuntu 22.04" ;;
        0) exit 0 ;;
        *) die "输入无效" ;;
    esac

    if [[ $is_debian -eq 0 ]]; then
        warn "重要：上游脚本对 Ubuntu 采用 dd 镜像模式，你下面设置的密码不会生效，"
        warn "装完是上游公开的默认密码。装完第一件事必须登录改密码，并尽快改用 SSH 密钥。"
        local ack
        ack="$(ask "输入 yes 表示已知晓并继续" "")"
        [[ "$ack" == "yes" ]] || die "已取消"
    fi

    CUSTOM_PWD=""
    GENERATED_PWD=""
    read_password

    local port
    port="$(ask "SSH 端口（改非 22 前确认服务商防火墙/安全组已放行）" "22")"
    [[ "$port" =~ ^[0-9]+$ ]] && (( port >= 1 && port <= 65535 )) || die "SSH 端口需为 1~65535 的整数"

    local timezone
    timezone="$(ask "时区" "Asia/Shanghai")"
    [[ "$timezone" =~ ^[A-Za-z_]+/[A-Za-z_]+$ ]] || die "时区格式应如 Asia/Shanghai"

    local -a extra=()
    if [[ $is_debian -eq 1 ]]; then
        extra+=(-firmware)
        local swap_mb
        swap_mb="$(ask "预留 swap 大小 MB（0 为不预留，1c1g 建议 512）" "512")"
        [[ "$swap_mb" =~ ^[0-9]+$ ]] || die "swap 大小需为整数 MB"
        (( swap_mb > 0 )) && extra+=(-swap "$swap_mb")
        local bbr
        bbr="$(ask "是否启用原生 BBR + fq（y/n）" "y")"
        [[ "$bbr" == "y" || "$bbr" == "Y" ]] && extra+=(--bbr)
    fi
    if [[ $NOMEMCHECK -eq 1 ]]; then
        warn "已启用 --nomemcheck：跳过内存检查，低内存机器可能装到一半失败失联"
        extra+=(--nomemcheck)
    fi

    echo "--------------------------------------------------------------"
    echo "目标系统: ${os_name}    SSH 端口: ${port}    时区: ${timezone}"
    if [[ $is_debian -eq 1 ]]; then
        echo "root 密码: 已设置（不在此回显）"
    else
        echo "root 密码: 上游默认密码（你设置的密码对 Ubuntu 不生效，装完立即改）"
    fi
    warn "重装会清空系统盘全部数据，且过程不可中断。确认已备份、能进服务商 VNC/救援模式。"
    local confirm_word
    confirm_word="$(ask "确认重装请输入 REINSTALL" "")"
    [[ "$confirm_word" == "REINSTALL" ]] || die "已取消，未做任何修改"

    local -a cmd=(bash InstallNET.sh "${os_flag[@]}" -pwd "$CUSTOM_PWD" -port "$port" -timezone "$timezone" "${extra[@]}")

    if [[ $DRY_RUN -eq 1 ]]; then
        local -a shown=("${cmd[@]}")
        shown[5]="********"
        log "[dry-run] 将下载并校验: $UPSTREAM_URL"
        log "[dry-run] sha256 应为: $UPSTREAM_SHA256"
        log "[dry-run] 将执行: ${shown[*]}"
        return 0
    fi

    local tmpdir
    tmpdir="$(mktemp -d)"
    # shellcheck disable=SC2064
    trap "rm -rf '$tmpdir'" EXIT
    log "下载上游脚本（固定 commit ${UPSTREAM_COMMIT:0:12}）..."
    wget -qO "$tmpdir/InstallNET.sh" "$UPSTREAM_URL" \
        || die "下载失败，请检查网络；未做任何修改"
    echo "${UPSTREAM_SHA256}  ${tmpdir}/InstallNET.sh" | sha256sum -c - >/dev/null \
        || die "sha256 校验不通过，文件可能被篡改或上游已更新；已中止，未执行"
    log "校验通过"

    if [[ -f /etc/selinux/config ]] && command -v sestatus >/dev/null 2>&1; then
        if sestatus 2>/dev/null | grep -qi 'enabled'; then
            setenforce 0 2>/dev/null || true
        fi
    fi

    warn "即将开始重装，机器会自动重启进入安装。安装期间不要关机，完成后用新端口 SSH 登录。"
    cd "$tmpdir"
    # 上游脚本会改写 GRUB 并重启；用 exec 交接，trap 清理不再执行（临时目录随重装消失）
    trap - EXIT
    exec "${cmd[@]}"
}

main "$@"
