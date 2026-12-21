#!/bin/sh
# 单 IP 下载额度限速（Debian + Alpine 通用，纯 nftables，不碰 tc，和现有 30Mbps/IP 脚本不冲突）
#
# 原理：只统计服务器回给用户 IP 的流量（ct direction reply，即代理下载方向），
#       单个 IP 累计达到额度 -> 限速到设定值 -> 到时自动解除、计数清零、重新累计。
#       限速期间的流量不计入下一轮额度，不会无限续期。
#
# 用法：
#   sh ip-quota-throttle.sh                          # 默认：下满 1GB 限速 5Mbps，1 小时后解除
#   QUOTA_GB=10
#   sh ip-quota-throttle.sh status                   # 看谁在被限速、各 IP 已下多少
#   sh ip-quota-throttle.sh uninstall                # 完全卸载
#
# 注意：只适用于直连节点（Reality / SS 直连等，用户 IP 直连服务器）。
#       CF 隧道节点回程目的 IP 是 Cloudflare 边缘节点，所有用户会算成一个 IP，不能用。
#       LXC 小鸡若没有 net_admin 权限，nft 建表会失败，脚本会明确报错、不会假装成功。

QUOTA_GB=10
LIMIT_MBPS="${LIMIT_MBPS:-5}"
BAN_HOURS="${BAN_HOURS:-1}"
QUOTA_BYTES=$((QUOTA_GB * 1000000000))
LIMIT_KBYTES=$((LIMIT_MBPS * 125))
BURST_KBYTES=$((LIMIT_KBYTES / 10))
[ "$BURST_KBYTES" -lt 32 ] && BURST_KBYTES=32

case "$1" in
status)
  echo "=== 被限速的 IP ==="
  nft list set inet ipquota throttled4 2>/dev/null | grep -A2 elements || echo "(无)"
  nft list set inet ipquota throttled6 2>/dev/null | grep -A2 elements || true
  echo "=== 各 IP 累计下载 ==="
  nft list set inet ipquota usage4 2>/dev/null | grep -A5 elements || echo "(无)"
  nft list set inet ipquota usage6 2>/dev/null | grep -A5 elements || true
  exit 0
  ;;
uninstall)
  nft delete table inet ipquota 2>/dev/null
  rm -f /usr/local/bin/ipquota-check.sh /etc/systemd/system/ipquota.service /etc/local.d/ipquota.start
  systemctl disable ipquota.service >/dev/null 2>&1
  systemctl daemon-reload >/dev/null 2>&1
  crontab -l 2>/dev/null | grep -v ipquota-check | crontab - 2>/dev/null
  echo "ipquota 已卸载"
  exit 0
  ;;
esac

# 1. 自动补装 nftables
if ! command -v nft >/dev/null 2>&1; then
  if command -v apt-get >/dev/null 2>&1; then
    apt-get update && apt-get install -y nftables
  elif command -v apk >/dev/null 2>&1; then
    apk add --no-cache nftables
  fi
fi
command -v nft >/dev/null 2>&1 || { echo "失败：nftables 装不上"; exit 1; }

# 2. 写 nft 规则（独立表 ipquota，不动现有防火墙规则）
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

# 3. 写检查脚本（每分钟跑：超额度 -> 加入限速名单并清零计数）
cat > /usr/local/bin/ipquota-check.sh <<EOF
#!/bin/sh
QUOTA_BYTES=$QUOTA_BYTES
BAN_HOURS=$BAN_HOURS
check_set() {
  usage_set="\$1"; throttled_set="\$2"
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
      echo "\$(date '+%F %T') throttle \$ip downloaded=\$bytes bytes, limit ${LIMIT_MBPS}Mbps for \${BAN_HOURS}h" >> /var/log/ipquota.log
    fi
  done
}
check_set usage4 throttled4
check_set usage6 throttled6
EOF
chmod +x /usr/local/bin/ipquota-check.sh

# 4. 加载规则并验证（建表失败就明确报错，不假装成功）
nft delete table inet ipquota 2>/dev/null
if ! nft -f /usr/local/lib/ipquota/ipquota.nft; then
  echo "失败：nft 规则加载不了（LXC 小鸡可能没给 net_admin 权限），未生效"
  exit 1
fi
nft list table inet ipquota >/dev/null 2>&1 || { echo "失败：规则表不存在，未生效"; exit 1; }

# 5. 开机自启 + 每分钟检查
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
  systemctl enable ipquota.service >/dev/null 2>&1
elif command -v rc-update >/dev/null 2>&1; then
  cat > /etc/local.d/ipquota.start <<'EOF'
#!/bin/sh
nft delete table inet ipquota 2>/dev/null
nft -f /usr/local/lib/ipquota/ipquota.nft
EOF
  chmod +x /etc/local.d/ipquota.start
  rc-update add local default >/dev/null 2>&1
fi
( crontab -l 2>/dev/null | grep -v ipquota-check; echo "* * * * * /usr/local/bin/ipquota-check.sh" ) | crontab -
# Alpine 需确保 cron 在跑（busybox crond / dcron 任一）
command -v rc-service >/dev/null 2>&1 && { rc-service crond status >/dev/null 2>&1 || rc-service dcron status >/dev/null 2>&1 || rc-service crond start >/dev/null 2>&1; }

echo "ipquota ON: 单 IP 下满 ${QUOTA_GB}GB -> 限速 ${LIMIT_MBPS}Mbps -> ${BAN_HOURS} 小时后自动解除（IPv4+IPv6）"
nft list table inet ipquota | head -n 20
