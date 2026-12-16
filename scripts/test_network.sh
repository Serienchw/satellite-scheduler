#!/usr/bin/env bash
set -Eeuo pipefail

if [[ $EUID -ne 0 ]]; then
    echo "ERROR: 请使用 sudo 执行此脚本"
    exit 1
fi

echo "===== 1. 检查 Docker 容器 ====="

for NODE in sat1 sat2; do

    STATUS=$(docker inspect -f '{{.State.Status}}' "$NODE")

    PID=$(docker inspect -f '{{.State.Pid}}' "$NODE")

    MODE=$(docker inspect -f '{{.HostConfig.NetworkMode}}' "$NODE")

    echo "$NODE: Status=$STATUS PID=$PID NetworkMode=$MODE"

    if [[ "$STATUS" != "running" ]]; then
        echo "FAIL: $NODE 未运行"
        exit 1
    fi

    if [[ "$MODE" != "none" ]]; then
        echo "FAIL: $NODE 网络模式错误"
        exit 1
    fi

done

PID1=$(docker inspect -f '{{.State.Pid}}' sat1)
PID2=$(docker inspect -f '{{.State.Pid}}' sat2)

echo "===== 2. 检查网络命名空间 ====="

NS1=$(readlink "/proc/$PID1/ns/net")
NS2=$(readlink "/proc/$PID2/ns/net")

echo "sat1: $NS1"
echo "sat2: $NS2"

if [[ "$NS1" == "$NS2" ]]; then
    echo "FAIL: 网络命名空间相同"
    exit 1
fi

echo "PASS: 网络命名空间独立"

echo "===== 3. 检查 IP 地址 ====="

echo "--- sat1 ---"
nsenter -t "$PID1" -n ip -br addr show dev eth0

echo "--- sat2 ---"
nsenter -t "$PID2" -n ip -br addr show dev eth0

nsenter -t "$PID1" -n ip -4 -o addr show dev eth0 |
    grep -Fq '10.10.1.1/30' || {
        echo "FAIL: sat1 IP 地址错误"
        exit 1
    }

nsenter -t "$PID2" -n ip -4 -o addr show dev eth0 |
    grep -Fq '10.10.1.2/30' || {
        echo "FAIL: sat2 IP 地址错误"
        exit 1
    }

echo "PASS: IP 地址配置正确"

echo "===== 4. sat1 -> sat2 通信测试 ====="

docker exec sat1 ping -c 3 10.10.1.2

echo "===== 5. sat2 -> sat1 通信测试 ====="

docker exec sat2 ping -c 3 10.10.1.1

echo "===== 6. 检查 TC 配置 ====="

echo "--- sat1 ---"
nsenter -t "$PID1" -n tc -s qdisc show dev eth0

echo "--- sat2 ---"
nsenter -t "$PID2" -n tc -s qdisc show dev eth0

echo "===== PASS: 两节点网络测试通过 ====="
