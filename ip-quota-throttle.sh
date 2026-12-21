#!/bin/sh
# 单 IP 下载额度限速（Debian + Alpine 通用，纯 nftables，不碰 tc）
#
# 原理：仅统计服务器回程给客户端 IP 的流量（ct direction reply，即代理下载方向），
#       单个 IP 累计达到额度 -> 限速到设定值 -> 到时自动解除、计数清零、重新累计。
#       限速期间的流量不计入下一轮额度，不会无限续期。
#
# 用法：
#   sh ip-quota-throttle.sh install                 # 默认：下满 10GB 限速 5Mbps，1 小时后解除
#   QUOTA_GB=20 LIMIT_MBPS=10 BAN_HOURS=2 sh ip-quota-throttle.sh install
#   sh ip-quota-throttle.sh status                  # 查看当前限速名单与各 IP 累计流量
#   sh ip-quota-throttle.sh uninstall               # 完全卸载并清理所有文件
#
# 注意：只适用于直连节点（Reality / SS 直连等，用户 IP 直连服务器）。
#       CF 隧道节点回程目的 IP 是 Cloudflare 边缘节点，所有用户会算成一个 IP，不能用。

set -e

QUOTA_GB="${QUOTA_GB:-10}"
LIMIT_MBPS="${LIMIT_MBPS:-5}"
BAN_HOURS="${BAN_HOURS:-1}"

# 简单参数校验
case "$QUOTA_GB$LIMIT_MBPS$BAN_HOURS" in
  *[!0-9]*)
    echo "错误：QUOTA_GB、LIMIT_MBPS、BAN_HOURS 必须为正整数"
    exit 1
    ;;
esac

QUOTA_BYTES=$((QUOTA_GB * 1000000000))
LIMIT_KBYTES=$((LIMIT_MBPS * 125))
BURST_KBYTES=$((LIMIT_KBYTES / 10))
[ "$BURST_KBYTES" -lt 32 ] && BURST_KBYTES=32

show_status() {
  echo "========================================"
  echo " 当前规则：满 ${QUOTA_GB}GB 限速 ${LIMIT_MBPS}Mbps（持续 ${BAN_HOURS}h）"
  echo "========================================"
  echo ""
  echo ">>> 被限速的 IP（IPv4 / IPv6）"
  if ! nft list table inet ipquota >/dev/null 2>&1; then
    echo "  (ipquota 未运行)"
    return 0
  fi

  t4="$(nft list set inet ipquota throttled4 2>/dev/null | sed -n '/elements = {/,/}/p')"
  t6="$(nft list set inet ipquota throttled6 2>/dev/null | sed -n '/elements = {/,/}/p')"
  if [ -n "$t4" ]; then echo "$t4"; fi
  if [ -n "$t6" ]; then echo "$t6"; fi
  if [ -z "$t4" ] && [ -z "$t6" ]; then echo "  (无)"; fi

  echo ""
  echo ">>> 各 IP 累计下载流量"
  print_usage() {
    set_name="$1"
    nft list set inet ipquota "$set_name" 2>/dev/null | awk -v RS=',' '
      /bytes/ {
        ip=""; bytes=0
        for (i=1; i<=NF; i++) {
          if ($i == "bytes") bytes=$(i+1)
          if (ip=="" && $i ~ /^[0-9a-fA-F.:]+$/ && $i ~ /[.:]/) ip=$i
        }
        if (ip != "" && bytes > 0) {
          if (bytes >= 1000000000)
            printf "  %-40s %.2f GB\n", ip, bytes/1000000000
          else
            printf "  %-40s %.2f MB\n", ip, bytes/1000000
        }
      }'
  }
  u4="$(print_usage usage4)"
  u6="$(print_usage usage6)"
  if [ -n "$u4" ]; then echo "$u4"; fi
  if [ -n "$u6" ]; then echo "$u6"; fi
  if [ -z "$u4" ] && [ -z "$u6" ]; then echo "  (无记录)"; fi
}

do_uninstall() {
  nft delete table inet ipquota 2>/dev/null || true
  rm -rf /usr/local/lib/ipquota
  rm -f /usr/local/bin/ipquota-check.sh \
        /etc/systemd/system/ipquota.service \
        /etc/local.d/ipquota.start

  if command -v systemctl >/dev/null 2>&1; then
    systemctl disable --now ipquota.service >/dev/null 2>&1 || true
    systemctl daemon-reload >/dev/null 2>&1 || true
  fi

  if command -v crontab >/dev/null 2>&1; then
    (crontab -l 2>/dev/null | grep -v 'ipquota-check.sh' || true) | crontab - 2>/dev/null || true
  fi

  echo "ipquota 已完全卸载并清理残留文件。"
}

do_install() {
  if [ "$(id -u)" -ne 0 ]; then
    echo "错误：请使用 root 权限运行安装。"
    exit 1
  fi

  # 1. 自动补装 nftables
  if ! command -v nft >/dev/null 2>&1; then
    echo "正在安装 nftables..."
    if command -v apt-get >/dev/null 2>&1; then
      apt-get update && apt-get install -y nftables
    elif command -v apk >/dev/null 2>&1; then
      apk add --no-cache nftables
    fi
  fi
  command -v nft >/dev/null 2>&1 || { echo "失败：nftables 安装失败"; exit 1; }

  # 2. 写入 nftables 规则（独立表，不动现有防火墙）
  mkdir -p /usr/local/lib/ipquota
  cat > /usr/local/lib/ipquota/ipquota.nft <<EOF
table inet ipquota {
    set usage4 { type ipv4_addr; flags dynamic,timeout; timeout 24h; counter; size 65536; }
    set usage6 { type ipv6_addr; flags dynamic,timeout; timeout 24h; counter; size 65536; }
    set throttled4 { type ipv4_addr; flags dynamic,timeout; size 65536; }
    set throttled6 { type ipv6_addr; flags dynamic,timeout; size 65536; }
    set meter4 { type ipv4_addr; flags dynamic,timeout; timeout 1m; size 65536; }
    set meter6 { type ipv6_addr; flags dynamic,timeout; timeout 1m; size 65536; }
    chain output {
        type filter hook output priority 0; policy accept;
        ct direction reply ip daddr @throttled4 update @meter4 { ip daddr limit rate over $LIMIT_KBYTES kbytes/second burst $BURST_KBYTES kbytes } drop
        ct direction reply ip6 daddr @throttled6 update @meter6 { ip6 daddr limit rate over $LIMIT_KBYTES kbytes/second burst $BURST_KBYTES kbytes } drop
        ct direction reply ip daddr @throttled4 return
        ct direction reply ip6 daddr @throttled6 return
        ct direction reply update @usage4 { ip daddr }
        ct direction reply update @usage6 { ip6 daddr }
    }
}
EOF

  # 立即重载规则（先删旧表再加载，确保幂等）
  nft delete table inet ipquota 2>/dev/null || true
  if ! nft -f /usr/local/lib/ipquota/ipquota.nft; then
    echo "失败：无法加载 nftables 规则（若为 LXC/OpenVZ 小鸡，可能缺少 CAP_NET_ADMIN 权限）。"
    exit 1
  fi
  nft list table inet ipquota >/dev/null 2>&1 || { echo "失败：规则表不存在，未生效"; exit 1; }

  # 3. 写入每分钟检查脚本（超额度 -> 加入限速名单并清零计数）
  cat > /usr/local/bin/ipquota-check.sh <<EOF
#!/bin/sh
QUOTA_BYTES=$QUOTA_BYTES
BAN_HOURS=$BAN_HOURS
LIMIT_MBPS=$LIMIT_MBPS

check_set() {
  usage_set="\$1"
  throttled_set="\$2"
  nft list set inet ipquota "\$usage_set" 2>/dev/null | awk -v RS=',' '
    /bytes/ {
      ip=""; bytes=0
      for (i=1; i<=NF; i++) {
        if (\$i == "bytes") bytes=\$(i+1)
        if (ip=="" && \$i ~ /^[0-9a-fA-F.:]+\$/ && \$i ~ /[.:]/) ip=\$i
      }
      if (ip != "" && bytes > 0) print ip, bytes
    }' | while read -r ip bytes; do
    if [ "\$bytes" -ge "\$QUOTA_BYTES" ]; then
      nft add element inet ipquota "\$throttled_set" "{ \$ip timeout \${BAN_HOURS}h }" 2>/dev/null
      nft delete element inet ipquota "\$usage_set" "{ \$ip }" 2>/dev/null
      echo "\$(date '+%F %T') throttle \$ip downloaded=\$bytes bytes, limit \${LIMIT_MBPS}Mbps for \${BAN_HOURS}h" >> /var/log/ipquota.log
    fi
  done
}
check_set usage4 throttled4
check_set usage6 throttled6
EOF
  chmod +x /usr/local/bin/ipquota-check.sh

  # 4. 开机自启
  if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
    cat > /etc/systemd/system/ipquota.service <<'EOF'
[Unit]
Description=Per-IP download quota throttle (nftables)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/bin/sh -c 'nft delete table inet ipquota 2>/dev/null; nft -f /usr/local/lib/ipquota/ipquota.nft'
ExecStop=/usr/sbin/nft delete table inet ipquota
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable ipquota.service >/dev/null 2>&1 || true
  elif command -v rc-update >/dev/null 2>&1; then
    cat > /etc/local.d/ipquota.start <<'EOF'
#!/bin/sh
nft delete table inet ipquota 2>/dev/null
nft -f /usr/local/lib/ipquota/ipquota.nft
EOF
    chmod +x /etc/local.d/ipquota.start
    rc-update add local default >/dev/null 2>&1 || true
  fi

  # 5. 每分钟检查（crontab 为空时 grep 非零退出，set -e 下必须兜底）
  if command -v crontab >/dev/null 2>&1; then
    ( (crontab -l 2>/dev/null | grep -v 'ipquota-check.sh' || true); echo "* * * * * /usr/local/bin/ipquota-check.sh" ) | crontab -
  fi
  # Alpine 需确保 cron 在跑（busybox crond / dcron 任一）
  if command -v rc-service >/dev/null 2>&1; then
    rc-service crond status >/dev/null 2>&1 || rc-service dcron status >/dev/null 2>&1 || rc-service crond start >/dev/null 2>&1 || true
  fi

  echo "ipquota ON: 单 IP 下满 ${QUOTA_GB}GB -> 限速 ${LIMIT_MBPS}Mbps -> ${BAN_HOURS} 小时后自动解除（IPv4+IPv6）"
  nft list table inet ipquota | head -n 20
}

case "${1:-install}" in
  install)   do_install ;;
  status)    show_status ;;
  uninstall) do_uninstall ;;
  *)
    echo "用法: sh ip-quota-throttle.sh [install|status|uninstall]"
    exit 1
    ;;
esac
