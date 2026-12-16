#!/usr/bin/env bash
set -Eeuo pipefail

if [[ $EUID -ne 0 ]]; then
    echo "ERROR: 请使用 sudo 执行此脚本" >&2
    exit 1
fi

usage() {
    cat <<'USAGE'
用法：

  tc_control.sh status [sat1|sat2|both]
  tc_control.sh bandwidth RATE [sat1|sat2|both]
  tc_control.sh delay TIME [sat1|sat2|both]
  tc_control.sh configure RATE TIME [sat1|sat2|both]
  tc_control.sh clear [sat1|sat2|both]
  tc_control.sh down [sat1|sat2|both]
  tc_control.sh up [sat1|sat2|both]

说明：
  bandwidth：设置带宽，并将时延设为 0ms。
  delay：设置时延，带宽使用 1gbit 高带宽上限。
  configure：同时设置带宽和时延。
  clear：清除接口上的 TC 根队列。
  down/up：关闭/恢复网络接口。

示例：
  sudo ./scripts/tc_control.sh status both
  sudo ./scripts/tc_control.sh bandwidth 1mbit sat1
  sudo ./scripts/tc_control.sh delay 100ms sat1
  sudo ./scripts/tc_control.sh configure 1mbit 100ms sat1
  sudo ./scripts/tc_control.sh configure 1mbit 100ms both
  sudo ./scripts/tc_control.sh clear sat1
USAGE
}

ACTION="${1:-}"
if [[ -z "$ACTION" ]]; then
    usage
    exit 1
fi

RATE=""
DELAY=""
TARGET=""

case "$ACTION" in
    status)
        TARGET="${2:-both}"
        ;;
    bandwidth)
        RATE="${2:-}"
        TARGET="${3:-sat1}"
        [[ -n "$RATE" ]] || { usage; exit 1; }
        ;;
    delay)
        DELAY="${2:-}"
        TARGET="${3:-sat1}"
        [[ -n "$DELAY" ]] || { usage; exit 1; }
        ;;
    configure)
        RATE="${2:-}"
        DELAY="${3:-}"
        TARGET="${4:-sat1}"
        [[ -n "$RATE" && -n "$DELAY" ]] || { usage; exit 1; }
        ;;
    clear|down|up)
        TARGET="${2:-sat1}"
        ;;
    *)
        usage
        exit 1
        ;;
esac

is_valid_rate() {
    [[ "$1" =~ ^[0-9]+([.][0-9]+)?(bit|kbit|mbit|gbit)$ ]]
}

is_valid_delay() {
    [[ "$1" =~ ^[0-9]+([.][0-9]+)?(us|ms|s)$ ]]
}

if [[ "$ACTION" == "bandwidth" || "$ACTION" == "configure" ]]; then
    if ! is_valid_rate "$RATE"; then
        echo "ERROR: 带宽格式无效，例如 1mbit、512kbit、1gbit" >&2
        exit 1
    fi
fi

if [[ "$ACTION" == "delay" || "$ACTION" == "configure" ]]; then
    if ! is_valid_delay "$DELAY"; then
        echo "ERROR: 时延格式无效，例如 100ms、500us、1s" >&2
        exit 1
    fi
fi

case "$TARGET" in
    sat1) NODES=(sat1) ;;
    sat2) NODES=(sat2) ;;
    both) NODES=(sat1 sat2) ;;
    *)
        echo "ERROR: 不支持的节点 $TARGET，可选 sat1、sat2、both" >&2
        exit 1
        ;;
esac

for CMD in docker nsenter tc ip awk; do
    if ! command -v "$CMD" >/dev/null 2>&1; then
        echo "ERROR: 缺少命令 $CMD" >&2
        exit 1
    fi
done

get_pid() {
    local NODE="$1"
    local PID

    if ! PID=$(docker inspect -f '{{.State.Pid}}' "$NODE" 2>/dev/null); then
        echo "ERROR: 无法获取 $NODE 的容器信息，请确认容器存在" >&2
        return 1
    fi

    if [[ ! "$PID" =~ ^[1-9][0-9]*$ ]]; then
        echo "ERROR: $NODE 未运行" >&2
        return 1
    fi

    printf '%s\n' "$PID"
}

rate_to_bps() {
    local VALUE MULTIPLIER

    case "$1" in
        *gbit) VALUE="${1%gbit}"; MULTIPLIER=1000000000 ;;
        *mbit) VALUE="${1%mbit}"; MULTIPLIER=1000000 ;;
        *kbit) VALUE="${1%kbit}"; MULTIPLIER=1000 ;;
        *bit)  VALUE="${1%bit}";  MULTIPLIER=1 ;;
        *) return 1 ;;
    esac

    awk -v value="$VALUE" -v multiplier="$MULTIPLIER" 'BEGIN {
        bps = value * multiplier
        if (bps <= 0) exit 1
        printf "%.0f\n", bps
    }'
}

delay_to_seconds() {
    local VALUE MULTIPLIER

    case "$1" in
        *us) VALUE="${1%us}"; MULTIPLIER=0.000001 ;;
        *ms) VALUE="${1%ms}"; MULTIPLIER=0.001 ;;
        *s)  VALUE="${1%s}";  MULTIPLIER=1 ;;
        *) return 1 ;;
    esac

    awk -v value="$VALUE" -v multiplier="$MULTIPLIER" 'BEGIN {
        seconds = value * multiplier
        if (seconds < 0) exit 1
        printf "%.9f\n", seconds
    }'
}

apply_profile() {
    local PID="$1"
    local RATE_VALUE="$2"
    local DELAY_VALUE="$3"
    local RATE_BPS BURST_BYTES DELAY_SECONDS PACKET_LIMIT

    RATE_BPS=$(rate_to_bps "$RATE_VALUE") || {
        echo "ERROR: 无法解析带宽 $RATE_VALUE" >&2
        return 1
    }

    DELAY_SECONDS=$(delay_to_seconds "$DELAY_VALUE") || {
        echo "ERROR: 无法解析时延 $DELAY_VALUE" >&2
        return 1
    }

    # 令牌桶容量约等于 10ms 流量，再额外容纳一个 MTU。
    BURST_BYTES=$(awk -v bps="$RATE_BPS" 'BEGIN {
        bytes = bps * 0.01 / 8 + 1500
        printf "%.0f\n", bytes
    }')

    # 根据带宽时延积估算 NetEm 队列长度。
    PACKET_LIMIT=$(awk -v bps="$RATE_BPS" -v seconds="$DELAY_SECONDS" 'BEGIN {
        packets = bps * seconds / (8 * 1500)
        limit = int(packets + 0.999999) + 100
        if (limit < 1000) limit = 1000
        if (limit > 100000) limit = 100000
        printf "%.0f\n", limit
    }')

    echo "应用链路配置：带宽=$RATE_VALUE，时延=$DELAY_VALUE，burst=${BURST_BYTES}B，NetEm limit=${PACKET_LIMIT} packets"

    # 删除已有根队列，避免对已有 HTB 执行不支持的 change 操作。
    nsenter -t "$PID" -n tc qdisc del dev eth0 root \
        >/dev/null 2>&1 || true

    # 创建 HTB 根队列。
    if ! nsenter -t "$PID" -n \
        tc qdisc add dev eth0 root handle 1: htb default 10; then
        echo "ERROR: 创建 HTB 根队列失败" >&2
        return 1
    fi

    # 创建 HTB 流量控制类别。
    if ! nsenter -t "$PID" -n \
        tc class add dev eth0 parent 1: classid 1:10 htb \
        rate "$RATE_VALUE" ceil "$RATE_VALUE" \
        burst "$BURST_BYTES" cburst "$BURST_BYTES" quantum 1514; then

        echo "ERROR: 创建 HTB 流量类别失败，正在清理" >&2
        nsenter -t "$PID" -n tc qdisc del dev eth0 root \
            >/dev/null 2>&1 || true
        return 1
    fi

    # 创建 NetEm 子队列。
    if ! nsenter -t "$PID" -n \
        tc qdisc add dev eth0 parent 1:10 handle 10: netem \
        limit "$PACKET_LIMIT" delay "$DELAY_VALUE"; then

        echo "ERROR: 创建 NetEm 子队列失败，正在清理" >&2
        nsenter -t "$PID" -n tc qdisc del dev eth0 root \
            >/dev/null 2>&1 || true
        return 1
    fi

    echo "PASS: HTB 根队列、流量类别和 NetEm 子队列创建成功"

    echo "===== 实际队列配置 ====="
    nsenter -t "$PID" -n tc qdisc show dev eth0
    nsenter -t "$PID" -n tc class show dev eth0
}
for NODE in "${NODES[@]}"; do
    PID=$(get_pid "$NODE")

    if ! nsenter -t "$PID" -n ip link show dev eth0 >/dev/null 2>&1; then
        echo "ERROR: $NODE 不存在 eth0，请先运行网络初始化脚本" >&2
        exit 1
    fi

    echo "===== $NODE (PID=$PID) ====="

    case "$ACTION" in
        status)
            echo "--- 网络接口 ---"
            nsenter -t "$PID" -n ip -br link show dev eth0
            echo "--- IP 地址 ---"
            nsenter -t "$PID" -n ip -br addr show dev eth0
            echo "--- TC 队列 ---"
            nsenter -t "$PID" -n tc -s qdisc show dev eth0
            echo "--- TC 类别 ---"
            nsenter -t "$PID" -n tc -s class show dev eth0
            ;;
        bandwidth)
            apply_profile "$PID" "$RATE" "0ms"
            ;;
        delay)
            # 1gbit 高带宽上限高于此前约 283Mbit/s 的基准吞吐，不作为当前测试的主要瓶颈。
            apply_profile "$PID" "1gbit" "$DELAY"
            ;;
        configure)
            apply_profile "$PID" "$RATE" "$DELAY"
            ;;
        clear)
            echo "清除 TC 根队列"
            nsenter -t "$PID" -n tc qdisc del dev eth0 root 2>/dev/null || true
            ;;
        down)
            echo "关闭网络接口"
            nsenter -t "$PID" -n ip link set dev eth0 down
            ;;
        up)
            echo "恢复网络接口"
            nsenter -t "$PID" -n ip link set dev eth0 up
            ;;
    esac
done

echo "===== 操作完成 ====="
