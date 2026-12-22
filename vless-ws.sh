#!/bin/sh

# ========== 颜色定义 (兼容 Alpine ash / Debian dash) ==========
ESC=$(printf '\033')
RED="${ESC}[31m"
GREEN="${ESC}[32m"
YELLOW="${ESC}[33m"
BLUE="${ESC}[34m"
PURPLE="${ESC}[35m"
CYAN="${ESC}[36m"
WHITE="${ESC}[97m"
GRAY="${ESC}[90m"
BOLD="${ESC}[1m"
PLAIN="${ESC}[0m"

# ========== 提示函数 ==========
msg_info()    { printf "  ${CYAN}➜${PLAIN} %s\n" "$1"; }
msg_ok()      { printf "  ${GREEN}✔${PLAIN} %s\n" "$1"; }
msg_warn()    { printf "  ${YELLOW}▲${PLAIN} %s\n" "$1"; }
msg_err()     { printf "  ${RED}✘${PLAIN} %s\n" "$1"; }
line_sep()    { printf "${GRAY}────────────────────────────────────────${PLAIN}\n"; }

VERSION="2026.12.23.3"
NODES_FILE="/etc/xray/nodes.env"
CONF_FILE="/etc/xray/config.json"

# ========== 基础检测 ==========
if [ "$(id -u)" -ne 0 ]; then
    msg_err "请使用 root 用户运行此脚本。"
    exit 1
fi

detect_os() {
    # 自动识别具体发行版：读 /etc/os-release 的 PRETTY_NAME
    OS_NAME=""
    if [ -f /etc/os-release ]; then
        OS_NAME=$(sed -n 's/^PRETTY_NAME="\(.*\)"$/\1/p' /etc/os-release | head -1)
        [ -z "$OS_NAME" ] && OS_NAME=$(sed -n 's/^PRETTY_NAME=\(.*\)$/\1/p' /etc/os-release | head -1)
    fi
    if [ -f /etc/alpine-release ]; then
        OS="alpine"
        [ -z "$OS_NAME" ] && OS_NAME="Alpine Linux v$(cat /etc/alpine-release)"
    elif [ -f /etc/debian_version ]; then
        OS="debian"
        [ -z "$OS_NAME" ] && OS_NAME="Debian GNU/Linux $(cat /etc/debian_version)"
    else
        msg_err "仅支持 Debian / Ubuntu 和 Alpine Linux 系统。"
        exit 1
    fi
}

detect_arch() {
    ARCH=$(uname -m)
    case "$ARCH" in
        x86_64|amd64)   XRAY_FILE="Xray-linux-64.zip" ;;
        aarch64|arm64)  XRAY_FILE="Xray-linux-arm64-v8a.zip" ;;
        armv7l)         XRAY_FILE="Xray-linux-arm32-v7a.zip" ;;
        *)
            msg_err "不支持的 CPU 架构: $ARCH"
            exit 1
            ;;
    esac
}

get_status_badge() {
    if [ ! -x /usr/local/bin/xray ]; then
        printf "${RED}● 未安装${PLAIN}"
        return
    fi
    if [ "$OS" = "alpine" ]; then
        if rc-service xray status >/dev/null 2>&1; then
            printf "${GREEN}● 运行中${PLAIN}"
        else
            printf "${YELLOW}● 已停止${PLAIN}"
        fi
    else
        if systemctl is-active --quiet xray 2>/dev/null; then
            printf "${GREEN}● 运行中${PLAIN}"
        else
            printf "${YELLOW}● 已停止${PLAIN}"
        fi
    fi
}

pause_back() {
    echo ""
    printf "${GRAY}按回车键返回主菜单...${PLAIN}"
    read -r _
}

# ========== 节点存储 ==========
# nodes.env 每行一条: 协议|端口|UUID|WS路径(tcp为空)
migrate_nodes() {
    mkdir -p /etc/xray
    if [ ! -f "$NODES_FILE" ] && [ -f /etc/xray/node.env ]; then
        # 旧版单节点迁移
        PORT=""; UUID=""; WS_PATH=""
        . /etc/xray/node.env
        if [ -n "$PORT" ] && [ -n "$UUID" ]; then
            printf 'ws|%s|%s|%s\n' "$PORT" "$UUID" "$WS_PATH" > "$NODES_FILE"
            msg_info "已把旧版单节点迁移到多节点存储。"
        fi
        rm -f /etc/xray/node.env
    fi
    [ -f "$NODES_FILE" ] || : > "$NODES_FILE"
}

node_count() {
    awk 'END{print NR+0}' "$NODES_FILE" 2>/dev/null || echo 0
}

port_in_use() {
    awk -F'|' -v p="$1" '$2==p{found=1} END{exit !found}' "$NODES_FILE"
}

# 按 nodes.env 生成 config.json（多 inbounds）
gen_config() {
    {
        printf '{\n  "log": {"loglevel": "warning"},\n  "inbounds": [\n'
        FIRST=1
        while IFS='|' read -r PROTO PORT UUID WS_PATH; do
            [ -z "$PROTO" ] && continue
            [ "$FIRST" -eq 1 ] || printf ',\n'
            FIRST=0
            if [ "$PROTO" = "ws" ]; then
                printf '    {"port": %s, "protocol": "vless", "settings": {"clients": [{"id": "%s"}], "decryption": "none"}, "streamSettings": {"network": "ws", "wsSettings": {"path": "%s"}}}' "$PORT" "$UUID" "$WS_PATH"
            else
                printf '    {"port": %s, "protocol": "vless", "settings": {"clients": [{"id": "%s"}], "decryption": "none"}, "streamSettings": {"network": "tcp"}}' "$PORT" "$UUID"
            fi
        done < "$NODES_FILE"
        printf '\n  ],\n  "outbounds": [{"protocol": "freedom"}]\n}\n'
    } > "$CONF_FILE"
}

apply_config() {
    gen_config
    if ! /usr/local/bin/xray run -test -c "$CONF_FILE" >/dev/null 2>&1; then
        msg_err "配置文件校验失败，未重启服务。"
        return 1
    fi
    if [ "$OS" = "alpine" ]; then
        rc-service xray restart >/dev/null 2>&1
    else
        systemctl restart xray
    fi
    return 0
}

# ========== 输入校验 ==========
ask_port() {
    while true; do
        printf "  ${CYAN}▸${PLAIN} 请输入监听端口 ${GRAY}(1-65535)${PLAIN}: "
        read -r PORT
        case "$PORT" in
            ''|*[!0-9]*)
                msg_warn "请输入纯数字端口。"
                continue
                ;;
        esac
        PORT=$(printf '%s' "$PORT" | sed 's/^0*//')
        [ -z "$PORT" ] && PORT=0
        if [ "${#PORT}" -gt 5 ] || [ "$PORT" -lt 1 ] || [ "$PORT" -gt 65535 ]; then
            msg_warn "端口范围必须在 1 ~ 65535 之间。"
            continue
        fi
        if port_in_use "$PORT"; then
            msg_warn "端口 ${PORT} 已被已有代理占用，请换一个。"
            continue
        fi
        break
    done
}

ask_ws_path() {
    while true; do
        printf "  ${CYAN}▸${PLAIN} 请输入 WS 路径 ${GRAY}(回车随机生成，如 /ws)${PLAIN}: "
        read -r WS_PATH
        if [ -z "$WS_PATH" ]; then
            WS_PATH="/$(head -c10 /dev/urandom | od -An -tx1 | tr -d ' \n')"
            msg_info "已随机生成 WS 路径: ${YELLOW}${WS_PATH}${PLAIN}"
            break
        fi
        case "$WS_PATH" in
            /*)
                case "$WS_PATH" in
                    *[!A-Za-z0-9/_-]*)
                        msg_warn "路径只能包含字母、数字和 -_/，请重新输入。"
                        continue
                        ;;
                esac
                break
                ;;
            *)
                msg_warn "路径必须以 / 开头，请重新输入。"
                continue
                ;;
        esac
    done
}

ask_proto() {
    while true; do
        printf "  ${CYAN}▸${PLAIN} 选择协议 ${GRAY}[1] vless-ws  [2] vless-tcp${PLAIN}: "
        read -r PCHOICE
        case "$PCHOICE" in
            1|'') PROTO="ws"; break ;;
            2) PROTO="tcp"; break ;;
            *) msg_warn "请输入 1 或 2。" ;;
        esac
    done
}

# 收集一个新代理并写入 nodes.env（不重启，调用方负责 apply）
collect_node() {
    ask_proto
    ask_port
    if [ "$PROTO" = "ws" ]; then
        ask_ws_path
    else
        WS_PATH=""
    fi
    UUID=$(/usr/local/bin/xray uuid)
    printf '%s|%s|%s|%s\n' "$PROTO" "$PORT" "$UUID" "$WS_PATH" >> "$NODES_FILE"
    msg_ok "已添加 vless-${PROTO} 代理，端口 ${PORT}，UUID ${UUID}"
}

# ========== 输出节点列表 ==========
print_node_links() {
    # $1=IP_LINK $2=标签后缀
    if [ "$PROTO" = "ws" ]; then
        ENCODED_PATH=$(printf '%s' "$WS_PATH" | sed 's|/|%2F|g')
        printf "  ${GRAY}%s直连版:${PLAIN}\n" "$2"
        printf "${GREEN}vless://%s@%s:%s?encryption=none&security=none&type=ws&path=%s#VLESS-WS-%s${PLAIN}\n" \
            "$UUID" "$1" "$PORT" "$ENCODED_PATH" "$PORT"
    else
        printf "  ${GRAY}%s直连版:${PLAIN}\n" "$2"
        printf "${GREEN}vless://%s@%s:%s?encryption=none&security=none&type=tcp#VLESS-TCP-%s${PLAIN}\n" \
            "$UUID" "$1" "$PORT" "$PORT"
    fi
}

show_node_info() {
    migrate_nodes
    COUNT=$(node_count)
    if [ "$COUNT" -eq 0 ]; then
        msg_warn "未检测到节点信息，请先安装。"
        return
    fi

    # 先列出全部代理，让用户选编号（回车=全部）
    echo ""
    printf "  ${GRAY}代理列表:${PLAIN}\n"
    IDX=0
    while IFS='|' read -r PROTO PORT UUID WS_PATH; do
        [ -z "$PROTO" ] && continue
        IDX=$((IDX + 1))
        printf "  ${WHITE}[%s]${PLAIN} vless-%s  端口 %s  %s\n" "$IDX" "$PROTO" "$PORT" "$WS_PATH"
    done < "$NODES_FILE"

    while true; do
        printf "  ${CYAN}▸${PLAIN} 输入要查看的编号 ${GRAY}(1-%s，回车全部显示)${PLAIN}: " "$COUNT"
        read -r SEL
        if [ -z "$SEL" ]; then
            SEL=0
            break
        fi
        case "$SEL" in
            *[!0-9]*)
                msg_warn "请输入数字编号，或回车全部显示。"
                continue
                ;;
        esac
        SEL=$(printf '%s' "$SEL" | sed 's/^0*//')
        [ -z "$SEL" ] && SEL=0
        if [ "${#SEL}" -gt 5 ] || [ "$SEL" -lt 1 ] || [ "$SEL" -gt "$COUNT" ]; then
            msg_warn "编号超出范围（1-%s），请重新输入。" "$COUNT"
            continue
        fi
        break
    done

    # 再选 IP 版本
    while true; do
        printf "  ${CYAN}▸${PLAIN} 链接显示 ${GRAY}[1] IPv4  [2] IPv6  [3] 都显示（回车默认 IPv4）${PLAIN}: "
        read -r IPCHOICE
        case "$IPCHOICE" in
            1|'') SHOW_V4=1; SHOW_V6=0; break ;;
            2) SHOW_V4=0; SHOW_V6=1; break ;;
            3) SHOW_V4=1; SHOW_V6=1; break ;;
            *) msg_warn "请输入 1、2 或 3。" ;;
        esac
    done

    IPV4=$(curl -s4m 4 https://api.ipify.org)
    IPV6=$(curl -s6m 4 https://api64.ipify.org)
    case "$IPV6" in *:*) ;; *) IPV6="" ;; esac
    if [ -z "$IPV6" ]; then
        IPV6=$(ip -6 addr show scope global 2>/dev/null | awk '/inet6/{sub(/\/.*/,"",$2); print $2; exit}')
    fi

    if [ "$SHOW_V6" -eq 1 ] && [ -z "$IPV6" ]; then
        msg_warn "本机没有公网 IPv6，不显示 IPv6 链接。"
        SHOW_V6=0
        [ "$SHOW_V4" -eq 0 ] && SHOW_V4=1
    fi
    if [ "$SHOW_V4" -eq 1 ] && [ -z "$IPV4" ]; then
        msg_warn "未检测到公网 IPv4。"
        SHOW_V4=0
    fi

    echo ""
    printf "${CYAN}╭──────────────────────────────────────╮${PLAIN}\n"
    printf "${CYAN}│${PLAIN}   ${BOLD}${WHITE}VLESS (无 TLS) 节点列表${PLAIN}            ${CYAN}│${PLAIN}\n"
    printf "${CYAN}╰──────────────────────────────────────╯${PLAIN}\n"
    [ "$SHOW_V4" -eq 1 ] && printf "  ${GRAY}IPv4:${PLAIN} ${WHITE}%s${PLAIN}\n" "$IPV4"
    [ "$SHOW_V6" -eq 1 ] && printf "  ${GRAY}IPv6:${PLAIN} ${WHITE}%s${PLAIN}\n" "$IPV6"
    printf "  ${GRAY}代理数:${PLAIN} ${GREEN}%s${PLAIN}\n" "$COUNT"

    IDX=0
    while IFS='|' read -r PROTO PORT UUID WS_PATH; do
        [ -z "$PROTO" ] && continue
        IDX=$((IDX + 1))
        if [ "$SEL" -ne 0 ] && [ "$IDX" -ne "$SEL" ]; then
            continue
        fi
        line_sep
        if [ "$PROTO" = "ws" ]; then
            printf "  ${BOLD}${WHITE}[%s] vless-ws${PLAIN}  ${GRAY}端口:${PLAIN} ${GREEN}%s${PLAIN}  ${GRAY}路径:${PLAIN} ${WHITE}%s${PLAIN}\n" "$IDX" "$PORT" "$WS_PATH"
        else
            printf "  ${BOLD}${WHITE}[%s] vless-tcp${PLAIN}  ${GRAY}端口:${PLAIN} ${GREEN}%s${PLAIN}\n" "$IDX" "$PORT"
        fi
        printf "  ${GRAY}UUID:${PLAIN} ${YELLOW}%s${PLAIN}\n" "$UUID"
        [ "$SHOW_V4" -eq 1 ] && print_node_links "$IPV4" "IPv4 "
        [ "$SHOW_V6" -eq 1 ] && print_node_links "[$IPV6]" "IPv6 "
    done < "$NODES_FILE"
    line_sep
}

# ========== 添加 / 删除代理 ==========
add_node() {
    echo ""
    if [ ! -x /usr/local/bin/xray ]; then
        msg_warn "Xray 尚未安装，请先选 1 安装。"
        return
    fi
    migrate_nodes
    collect_node
    if apply_config; then
        msg_ok "服务已重启，新代理生效。"
        show_node_info
    else
        # 回滚刚添加的一行
        sed -i '$d' "$NODES_FILE"
        gen_config
    fi
}

delete_node() {
    echo ""
    migrate_nodes
    COUNT=$(node_count)
    if [ "$COUNT" -eq 0 ]; then
        msg_warn "没有可删除的代理。"
        return
    fi
    IDX=0
    while IFS='|' read -r PROTO PORT UUID WS_PATH; do
        [ -z "$PROTO" ] && continue
        IDX=$((IDX + 1))
        printf "  ${WHITE}[%s]${PLAIN} vless-%s  端口 %s  %s\n" "$IDX" "$PROTO" "$PORT" "$WS_PATH"
    done < "$NODES_FILE"
    printf "  ${CYAN}▸${PLAIN} 输入要删除的编号 ${GRAY}(1-%s，回车取消)${PLAIN}: " "$COUNT"
    read -r DEL
    case "$DEL" in
        ''|*[!0-9]*)
            msg_info "已取消删除。"
            return
            ;;
    esac
    DEL=$(printf '%s' "$DEL" | sed 's/^0*//')
    [ -z "$DEL" ] && DEL=0
    if [ "${#DEL}" -gt 5 ] || [ "$DEL" -lt 1 ] || [ "$DEL" -gt "$COUNT" ]; then
        msg_warn "编号超出范围，已取消。"
        return
    fi
    if [ "$COUNT" -eq 1 ]; then
        msg_warn "只剩最后一个代理，删掉服务将无入站；如需清空请用卸载。"
        return
    fi
    sed -i "${DEL}d" "$NODES_FILE"
    if apply_config; then
        msg_ok "已删除编号 ${DEL} 的代理，服务已重启。"
        show_node_info
    fi
}

# ========== 安装流程 ==========
install_xray() {
    echo ""
    printf "${BOLD}${CYAN}[1/4]${PLAIN} 安装基础依赖...\n"
    if [ "$OS" = "alpine" ]; then
        apk update >/dev/null 2>&1
        apk add curl unzip ca-certificates >/dev/null 2>&1
        if ! command -v curl >/dev/null 2>&1 || ! command -v unzip >/dev/null 2>&1; then
            msg_err "依赖安装失败（curl/unzip 未装上），请检查 apk 源后重试。"
            return 1
        fi
        rc-service xray stop >/dev/null 2>&1
    else
        apt-get update >/dev/null 2>&1
        apt-get install -y curl unzip ca-certificates >/dev/null 2>&1
        if ! command -v curl >/dev/null 2>&1 || ! command -v unzip >/dev/null 2>&1; then
            msg_err "依赖安装失败（curl/unzip 未装上），请检查 apt 源后重试。"
            return 1
        fi
        systemctl stop xray >/dev/null 2>&1
    fi
    msg_ok "依赖就绪"

    printf "${BOLD}${CYAN}[2/4]${PLAIN} 下载 Xray v26.11.9 (${ARCH})...\n"
    mkdir -p /etc/xray /usr/local/bin
    if ! curl -fsSL -o /tmp/xray.zip "https://github.com/XTLS/Xray-core/releases/download/v26.11.9/${XRAY_FILE}"; then
        msg_err "Xray 下载失败，请检查网络或 GitHub 连通性。"
        return 1
    fi
    unzip -o /tmp/xray.zip xray -d /usr/local/bin/ >/dev/null 2>&1
    chmod +x /usr/local/bin/xray
    rm -f /tmp/xray.zip

    if [ ! -x /usr/local/bin/xray ]; then
        msg_err "Xray 解压失败。"
        return 1
    fi
    msg_ok "Xray 核心安装完成"

    printf "${BOLD}${CYAN}[3/4]${PLAIN} 配置节点参数...\n"
    migrate_nodes
    if [ "$(node_count)" -gt 0 ]; then
        printf "  ${CYAN}▸${PLAIN} 已有 %s 个代理，保留它们吗？ ${GRAY}[Y/n]${PLAIN}: " "$(node_count)"
        read -r KEEP
        case "$KEEP" in
            n|N)
                : > "$NODES_FILE"
                collect_node
                ;;
            *)
                msg_info "保留现有代理。"
                ;;
        esac
    else
        collect_node
    fi

    gen_config
    if ! /usr/local/bin/xray run -test -c "$CONF_FILE" >/dev/null 2>&1; then
        msg_err "配置文件语法校验失败，请检查输入内容。"
        return 1
    fi
    msg_ok "配置文件校验通过"

    printf "${BOLD}${CYAN}[4/4]${PLAIN} 配置开机自启并启动服务...\n"
    if [ "$OS" = "alpine" ]; then
        cat << 'SVC' > /etc/init.d/xray
#!/sbin/openrc-run
name="xray"
description="Xray VLESS Service"
command="/usr/local/bin/xray"
command_args="run -c /etc/xray/config.json"
command_background=true
pidfile="/run/${RC_SVCNAME}.pid"

depend() {
    need net
    after firewall
}
SVC
        chmod +x /etc/init.d/xray
        rc-update add xray default >/dev/null 2>&1
        rc-service xray restart >/dev/null 2>&1
        # 看门狗：每 5 分钟检查，挂了自动拉起
        printf '#!/bin/sh\npgrep -f "[x]ray run" >/dev/null || rc-service xray restart\n' > /usr/local/bin/xray-watchdog.sh
        chmod +x /usr/local/bin/xray-watchdog.sh
        grep -q xray-watchdog /etc/crontabs/root 2>/dev/null || echo '*/5 * * * * /usr/local/bin/xray-watchdog.sh' >> /etc/crontabs/root
        rc-update add crond default >/dev/null 2>&1
        rc-service crond restart >/dev/null 2>&1 || rc-service dcron restart >/dev/null 2>&1
    else
        cat << 'SVC' > /etc/systemd/system/xray.service
[Unit]
Description=Xray Service
Documentation=https://github.com/xtls
After=network.target nss-lookup.target
StartLimitIntervalSec=0

[Service]
User=root
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE
NoNewPrivileges=true
ExecStart=/usr/local/bin/xray run -c /etc/xray/config.json
Restart=on-failure
RestartPreventExitStatus=23
LimitNPROC=10000
LimitNOFILE=1000000

[Install]
WantedBy=multi-user.target
SVC
        systemctl daemon-reload
        systemctl enable xray >/dev/null 2>&1
        systemctl restart xray
    fi

    # 安装全局快捷命令 vless
    SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
    SCRIPT_PATH="${SCRIPT_DIR}/$(basename "$0")"
    if [ -f "$SCRIPT_PATH" ] && [ "$SCRIPT_PATH" != "/usr/local/bin/vless" ]; then
        cp -f "$SCRIPT_PATH" /usr/local/bin/vless
        chmod +x /usr/local/bin/vless
    fi

    msg_ok "服务已启动，输入 ${CYAN}vless${PLAIN} 可随时唤出面板"
    show_node_info
}

# ========== 服务控制 ==========
restart_xray() {
    echo ""
    if [ ! -x /usr/local/bin/xray ]; then
        msg_warn "Xray 尚未安装。"
        return
    fi
    if [ "$OS" = "alpine" ]; then
        rc-service xray restart >/dev/null 2>&1
    else
        systemctl restart xray
    fi
    msg_ok "Xray 服务已重启。"
}

stop_xray() {
    echo ""
    if [ ! -x /usr/local/bin/xray ]; then
        msg_warn "Xray 尚未安装。"
        return
    fi
    if [ "$OS" = "alpine" ]; then
        rc-service xray stop >/dev/null 2>&1
    else
        systemctl stop xray
    fi
    msg_ok "Xray 服务已停止。"
}

check_status() {
    echo ""
    if [ "$OS" = "alpine" ]; then
        rc-service xray status
    else
        systemctl status xray --no-pager
    fi
}

# ========== 一键卸载 ==========
uninstall_xray() {
    echo ""
    printf "  ${YELLOW}▲${PLAIN} 确认彻底卸载 Xray 及所有配置吗？ ${GRAY}[y/N]${PLAIN}: "
    read -r CONFIRM
    case "$CONFIRM" in
        y|Y) ;;
        *)
            msg_info "已取消卸载。"
            return
            ;;
    esac

    if [ "$OS" = "alpine" ]; then
        rc-service xray stop >/dev/null 2>&1
        rc-update del xray default >/dev/null 2>&1
        rm -f /etc/init.d/xray /usr/local/bin/xray-watchdog.sh
        if [ -f /etc/crontabs/root ]; then
            grep -v xray-watchdog /etc/crontabs/root > /tmp/crontab.tmp 2>/dev/null && mv /tmp/crontab.tmp /etc/crontabs/root
            rc-service crond restart >/dev/null 2>&1 || rc-service dcron restart >/dev/null 2>&1
        fi
    else
        systemctl stop xray >/dev/null 2>&1
        systemctl disable xray >/dev/null 2>&1
        rm -f /etc/systemd/system/xray.service
        systemctl daemon-reload
    fi

    rm -rf /etc/xray /usr/local/bin/xray /usr/local/bin/vless
    msg_ok "卸载完成！程序、配置、开机自启与快捷命令已全部清除。"
}

# ========== 更新脚本 ==========
update_script() {
    echo ""
    msg_info "当前版本 ${VERSION}，正在下载最新版..."
    TMP_NEW="/tmp/vless-new.sh"
    if ! curl -fsSL -m 30 "https://go.177780.xyz/vless?t=$(date +%s)" -o "$TMP_NEW" 2>/dev/null; then
        msg_warn "短链下载失败，改用 GitHub 原始链接..."
        if ! curl -fsSL -m 30 "https://raw.githubusercontent.com/xiaojuzi70/vps-speed-limit/main/vless-ws.sh?t=$(date +%s)" -o "$TMP_NEW" 2>/dev/null; then
            msg_err "下载失败，保留旧版（${VERSION}）。"
            rm -f "$TMP_NEW"
            return 1
        fi
    fi
    if [ "$(head -1 "$TMP_NEW")" != "#!/bin/sh" ] || ! sh -n "$TMP_NEW" 2>/dev/null; then
        msg_err "新版校验不过（首行或语法有问题），保留旧版（${VERSION}）。"
        rm -f "$TMP_NEW"
        return 1
    fi
    NEW_VER=$(sed -n 's/^VERSION="\(.*\)"$/\1/p' "$TMP_NEW" | head -1)
    cp -f "$TMP_NEW" /usr/local/bin/vless && chmod +x /usr/local/bin/vless
    # 当前运行的脚本文件也覆盖（管道运行时 $0 不是文件则跳过）
    case "$0" in
        */*)
            if [ -f "$0" ] && [ "$0" != "/usr/local/bin/vless" ]; then
                cp -f "$TMP_NEW" "$0" 2>/dev/null && chmod +x "$0" 2>/dev/null
            fi
            ;;
    esac
    rm -f "$TMP_NEW"
    msg_ok "已更新到 ${NEW_VER:-最新版}，正在重新打开菜单..."
    sleep 1
    exec sh /usr/local/bin/vless
}

# ========== 主菜单 ==========
show_menu() {
    detect_os
    detect_arch
    migrate_nodes
    while true; do
        command -v clear >/dev/null 2>&1 && clear
        STATUS=$(get_status_badge)

        printf "${CYAN}╭──────────────────────────────────────╮${PLAIN}\n"
        printf "${CYAN}│${PLAIN}    ${BOLD}${WHITE}VLESS (无 TLS) 管理面板${PLAIN}            ${CYAN}│${PLAIN}\n"
        printf "${CYAN}╰──────────────────────────────────────╯${PLAIN}\n"
        printf "  ${GRAY}系统:${PLAIN} %-15s ${GRAY}架构:${PLAIN} %s  ${GRAY}代理数:${PLAIN} %s\n" "$OS_NAME" "$ARCH" "$(node_count)"
        printf "  ${GRAY}状态:${PLAIN} %s  ${GRAY}脚本版本:${PLAIN} %s\n" "$STATUS" "$VERSION"
        line_sep
        printf "  ${GREEN}1.${PLAIN} 安装 / 重装\n"
        printf "  ${GREEN}2.${PLAIN} 添加代理（vless-ws / vless-tcp）\n"
        printf "  ${CYAN}3.${PLAIN} 查看节点列表与导入链接\n"
        printf "  ${YELLOW}4.${PLAIN} 删除单个代理\n"
        printf "  ${BLUE}5.${PLAIN} 启动 / 重启服务\n"
        printf "  ${YELLOW}6.${PLAIN} 停止服务\n"
        printf "  ${PURPLE}7.${PLAIN} 查看服务运行日志/状态\n"
        printf "  ${RED}8.${PLAIN} 一键彻底卸载\n"
        printf "  ${CYAN}9.${PLAIN} 更新脚本到最新版\n"
        line_sep
        printf "  ${GRAY}0. 退出脚本${PLAIN}\n"
        echo ""
        printf "  ${BOLD}${CYAN}请选择 [0-9]:${PLAIN} "
        read -r CHOICE

        case "$CHOICE" in
            1) install_xray ; pause_back ;;
            2) add_node ; pause_back ;;
            3) show_node_info ; pause_back ;;
            4) delete_node ; pause_back ;;
            5) restart_xray ; pause_back ;;
            6) stop_xray ; pause_back ;;
            7) check_status ; pause_back ;;
            8) uninstall_xray ; pause_back ;;
            9) update_script ;;
            0) echo "" ; exit 0 ;;
            *) msg_warn "输入无效，请输入 0-9。" ; sleep 1 ;;
        esac
    done
}

show_menu
