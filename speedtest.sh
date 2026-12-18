#!/bin/bash
# 独立测速脚本 —— 从 vps-speed-limit 里抽出的测速部分
# 自动安装 Ookla speedtest（Debian/Ubuntu 走 apt，其他走官方二进制，含 Alpine）
# 实时动态显示进度，结果保存到 /root/speedtest_history/
# 用法：bash speedtest.sh

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; NC='\033[0m'
info()  { echo -e "${GREEN}[信息]${NC} $1"; }
warn()  { echo -e "${YELLOW}[警告]${NC} $1"; }
error() { echo -e "${RED}[错误]${NC} $1"; }
HISTORY_DIR="/root/speedtest_history"
# ---------- 运行测速（实时动态显示进度，并保存干净结果） ----------
run_speedtest() {
    local ts outfile rawfile
    ts=$(date '+%Y%m%d_%H%M%S')
    mkdir -p "$HISTORY_DIR"
    outfile="$HISTORY_DIR/speedtest_${ts}.txt"
    echo "$(date '+%Y/%m/%d %H:%M')" > "$outfile"

    # 关键：speedtest 只有在 stdout 是终端(TTY)时才会显示实时动态刷新的数字。
    # 一旦用管道(如 | tee)就会退化为静态最终值。这里用 script 伪造一个 TTY，
    # 既让用户在终端看到动态进度，又把原始输出记录下来，随后清洗成干净文本保存。
    if command -v script >/dev/null 2>&1; then
        rawfile="$HISTORY_DIR/.raw_${ts}.$$"
        script -qec "speedtest --accept-license --accept-gdpr" "$rawfile"
        # 过滤 script 自带的开始/结束行；去 ANSI；先去掉行尾 CR(CRLF 残留)，
        # 再处理行中间的回车覆盖，保证最终结果不被误删。
        if command -v perl >/dev/null 2>&1; then
            grep -v -E '^Script (started|done) ' "$rawfile" \
              | perl -pe 's/\e\[[0-9]*G/\r/g; s/\e\[[0-9;?]*[A-Za-z]//g; s/\e\][^\a]*\a//g; s/\e[()][0-9A-B]//g; s/\r$//; s/.*\r//g' \
              | sed '/^[[:space:]]*$/d' >> "$outfile"
        else
            grep -v -E '^Script (started|done) ' "$rawfile" \
              | sed -e 's/\x1b\[[0-9;?]*[a-zA-Z]//g' -e 's/\x1b[()][0-9A-B]//g' \
              | tr -d '\r' | sed '/^[[:space:]]*$/d' >> "$outfile"
        fi
        rm -f "$rawfile"
    else
        speedtest --accept-license --accept-gdpr 2>/dev/null | tee -a "$outfile"
    fi

    if [ "$(wc -l < "$outfile" 2>/dev/null)" -le 1 ]; then
        rm -f "$outfile"
        return 1
    fi
    return 0
}

# ---------- 确保 speedtest 已安装 ----------
ensure_speedtest() {
    command -v speedtest >/dev/null 2>&1 && return 0
    info "未检测到 speedtest，尝试自动安装..."
    # 方式一：apt 安装（Debian/Ubuntu）
    if command -v apt-get >/dev/null 2>&1; then
        curl -s https://packagecloud.io/install/repositories/ookla/speedtest-cli/script.deb.sh | bash >/dev/null 2>&1
        apt-get install -y speedtest >/dev/null 2>&1
    fi
    # 方式二：二进制安装（备用，含 Alpine 等无 apt 的发行版）
    if ! command -v speedtest >/dev/null 2>&1; then
        # Alpine 是 musl，Ookla 二进制是 glibc 的，要装兼容层
        if command -v apk >/dev/null 2>&1; then
            apk add --no-cache gcompat curl tar >/dev/null 2>&1 || apk add --no-cache libc6-compat curl tar >/dev/null 2>&1
        fi
        local arch url
        arch=$(uname -m)
        case "$arch" in
            x86_64|amd64)  url="https://install.speedtest.net/app/cli/ookla-speedtest-1.2.0-linux-x86_64.tgz" ;;
            aarch64|arm64) url="https://install.speedtest.net/app/cli/ookla-speedtest-1.2.0-linux-aarch64.tgz" ;;
            armv7l|armhf)  url="https://install.speedtest.net/app/cli/ookla-speedtest-1.2.0-linux-armhf.tgz" ;;
            i386|i686)     url="https://install.speedtest.net/app/cli/ookla-speedtest-1.2.0-linux-i386.tgz" ;;
            *) error "不支持的架构：$arch"; return 1 ;;
        esac
        info "改用二进制安装..."
        curl -Ls "$url" -o /tmp/speedtest.tgz 2>/dev/null
        tar zxf /tmp/speedtest.tgz -C /tmp/ 2>/dev/null
        mv -f /tmp/speedtest /usr/local/bin/speedtest 2>/dev/null
        chmod +x /usr/local/bin/speedtest 2>/dev/null
        rm -f /tmp/speedtest.tgz
    fi
    command -v speedtest >/dev/null 2>&1
}

if ! ensure_speedtest; then
    error "speedtest 安装失败，请手动安装后重试。"
    exit 1
fi
run_speedtest || { error "测速失败，请检查网络。"; exit 1; }
info "测速完成，结果已保存到 $HISTORY_DIR"
