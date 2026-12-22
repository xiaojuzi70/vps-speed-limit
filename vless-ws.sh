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

# ========== 基础检测 ==========
if [ "$(id -u)" -ne 0 ]; then
    msg_err "请使用 root 用户运行此脚本。"
    exit 1
fi

detect_os() {
    if [ -f /etc/alpine-release ]; then
        OS="alpine"
        OS_NAME="Alpine Linux"
    elif [ -f /etc/debian_version ]; then
        OS="debian"
        OS_NAME="Debian / Ubuntu"
    else
        msg_err "仅支持 Debian 和 Alpine Linux 系统。"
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

# ========== 输出节点卡片 ==========
show_node_info() {
    if [ ! -f /etc/xray/node.env ]; then
        msg_warn "未检测到节点信息，请先安装 VLESS-WS。"
        return
    fi
    . /etc/xray/node.env

    SERVER_IP=$(curl -s4m 4 https://api.ipify.org)
    [ -z "$SERVER_IP" ] && SERVER_IP=$(curl -s6m 4 https://api64.ipify.org)
    [ -z "$SERVER_IP" ] && SERVER_IP="你的服务器IP"

    case "$SERVER_IP" in
        *:*) IP_LINK="[${SERVER_IP}]" ;;
        *)   IP_LINK="${SERVER_IP}" ;;
    esac

    ENCODED_PATH=$(printf '%s' "$WS_PATH" | sed 's|/|%2F|g')
    SHOW_PATH="${WS_PATH:-（空）}"

    echo ""
    printf "${CYAN}╭──────────────────────────────────────╮${PLAIN}\n"
    printf "${CYAN}│${PLAIN}   ${BOLD}${WHITE}VLESS-WS (无 TLS) 节点配置信息${PLAIN}     ${CYAN}│${PLAIN}\n"
    printf "${CYAN}╰──────────────────────────────────────╯${PLAIN}\n"
    printf "  ${GRAY}服务器IP :${PLAIN} ${WHITE}%s${PLAIN}\n" "$SERVER_IP"
    printf "  ${GRAY}监听端口 :${PLAIN} ${GREEN}%s${PLAIN}\n" "$PORT"
    printf "  ${GRAY}用户UUID :${PLAIN} ${YELLOW}%s${PLAIN}\n" "$UUID"
    printf "  ${GRAY}传输协议 :${PLAIN} ${CYAN}ws${PLAIN}\n"
    printf "  ${GRAY}WS 路径  :${PLAIN} ${WHITE}%s${PLAIN}\n" "$SHOW_PATH"
    printf "  ${GRAY}传输安全 :${PLAIN} ${PURPLE}none (无 TLS)${PLAIN}\n"
    printf "  ${GRAY}开机自启 :${PLAIN} ${GREEN}已启用${PLAIN}\n"
    line_sep
    printf "  ${BOLD}${CYAN}节点导入链接 (可直接复制):${PLAIN}\n\n"
    printf "  ${GRAY}直连版:${PLAIN}\n"
    printf "${GREEN}vless://%s@%s:%s?encryption=none&security=none&type=ws&path=%s#VLESS-WS${PLAIN}\n" \
        "$UUID" "$IP_LINK" "$PORT" "$ENCODED_PATH"
    printf "  ${GRAY}CloudFront 套域名版（把 你的CFT域名 换成你的域名）:${PLAIN}\n"
    printf "${GREEN}vless://%s@你的CFT域名:443?encryption=none&security=tls&sni=你的CFT域名&type=ws&host=你的CFT域名&path=%s#VLESS-WS-CFT${PLAIN}\n" \
        "$UUID" "$ENCODED_PATH"
    line_sep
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
    UUID=$(/usr/local/bin/xray uuid)
    msg_info "已自动生成 UUID: ${YELLOW}${UUID}${PLAIN}"

    while true; do
        printf "  ${CYAN}▸${PLAIN} 请输入监听端口 ${GRAY}(1-65535)${PLAIN}: "
        read -r PORT
        case "$PORT" in
            ''|*[!0-9]*)
                msg_warn "请输入纯数字端口。"
                continue
                ;;
        esac
        # 去前导零（08080→8080），全零归一为 0
        PORT=$(printf '%s' "$PORT" | sed 's/^0*//')
        [ -z "$PORT" ] && PORT=0
        if [ "${#PORT}" -gt 5 ]; then
            msg_warn "端口范围必须在 1 ~ 65535 之间。"
            continue
        fi
        if [ "$PORT" -lt 1 ] || [ "$PORT" -gt 65535 ]; then
            msg_warn "端口范围必须在 1 ~ 65535 之间。"
            continue
        fi
        break
    done

    while true; do
        printf "  ${CYAN}▸${PLAIN} 请输入 WS 路径 ${GRAY}(回车随机生成，如 /ws)${PLAIN}: "
        read -r WS_PATH
        if [ -z "$WS_PATH" ]; then
            WS_PATH="/$(head -c6 /dev/urandom | od -An -tx1 | tr -d ' \n')"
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

    cat << CONF > /etc/xray/config.json
{
  "log": {
    "loglevel": "warning"
  },
  "inbounds": [
    {
      "port": ${PORT},
      "protocol": "vless",
      "settings": {
        "clients": [
          {
            "id": "${UUID}"
          }
        ],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "ws",
        "wsSettings": {
          "path": "${WS_PATH}"
        }
      }
    }
  ],
  "outbounds": [
    {
      "protocol": "freedom"
    }
  ]
}
CONF

    cat << ENV > /etc/xray/node.env
PORT="${PORT}"
UUID="${UUID}"
WS_PATH="${WS_PATH}"
ENV

    if ! /usr/local/bin/xray run -test -c /etc/xray/config.json >/dev/null 2>&1; then
        msg_err "配置文件语法校验失败，请检查输入内容。"
        return 1
    fi
    msg_ok "配置文件校验通过"

    printf "${BOLD}${CYAN}[4/4]${PLAIN} 配置开机自启并启动服务...\n"
    if [ "$OS" = "alpine" ]; then
        cat << 'SVC' > /etc/init.d/xray
#!/sbin/openrc-run
name="xray"
description="Xray VLESS-WS Service"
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

# ========== 主菜单 ==========
show_menu() {
    detect_os
    detect_arch
    while true; do
        command -v clear >/dev/null 2>&1 && clear
        STATUS=$(get_status_badge)

        printf "${CYAN}╭──────────────────────────────────────╮${PLAIN}\n"
        printf "${CYAN}│${PLAIN}    ${BOLD}${WHITE}VLESS-WS (无 TLS) 管理面板${PLAIN}        ${CYAN}│${PLAIN}\n"
        printf "${CYAN}╰──────────────────────────────────────╯${PLAIN}\n"
        printf "  ${GRAY}系统:${PLAIN} %-15s ${GRAY}架构:${PLAIN} %s\n" "$OS_NAME" "$ARCH"
        printf "  ${GRAY}状态:${PLAIN} %s\n" "$STATUS"
        line_sep
        printf "  ${GREEN}1.${PLAIN} 安装 / 重装 VLESS-WS\n"
        printf "  ${CYAN}2.${PLAIN} 查看节点信息与导入链接\n"
        printf "  ${BLUE}3.${PLAIN} 启动 / 重启服务\n"
        printf "  ${YELLOW}4.${PLAIN} 停止服务\n"
        printf "  ${PURPLE}5.${PLAIN} 查看服务运行日志/状态\n"
        printf "  ${RED}6.${PLAIN} 一键彻底卸载\n"
        line_sep
        printf "  ${GRAY}0. 退出脚本${PLAIN}\n"
        echo ""
        printf "  ${BOLD}${CYAN}请选择 [0-6]:${PLAIN} "
        read -r CHOICE

        case "$CHOICE" in
            1) install_xray ; pause_back ;;
            2) show_node_info ; pause_back ;;
            3) restart_xray ; pause_back ;;
            4) stop_xray ; pause_back ;;
            5) check_status ; pause_back ;;
            6) uninstall_xray ; pause_back ;;
            0) echo "" ; exit 0 ;;
            *) msg_warn "输入无效，请输入 0-6。" ; sleep 1 ;;
        esac
    done
}

show_menu
