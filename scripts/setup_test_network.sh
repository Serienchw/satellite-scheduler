#!/usr/bin/env bash
set -Eeuo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
COMPOSE_FILE="$PROJECT_DIR/config/docker-compose.test.yml"

# 必须使用 root 权限
if [[ $EUID -ne 0 ]]; then
    echo "ERROR: 请使用 sudo 执行此脚本"
    exit 1
fi

# 检查必要命令
for cmd in docker ip nsenter readlink; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "ERROR: 缺少命令 $cmd"
        exit 1
    fi
done

# 检查 Docker Compose
docker compose version >/dev/null

echo "===== 1. 启动 Docker 卫星容器 ====="

docker compose -f "$COMPOSE_FILE" up -d

# 检查容器状态及网络模式
for NODE in sat1 sat2; do
    STATUS=$(docker inspect -f '{{.State.Status}}' "$NODE")
    MODE=$(docker inspect -f '{{.HostConfig.NetworkMode}}' "$NODE")

    if [[ "$STATUS" != "running" ]]; then
        echo "ERROR: $NODE 未正常运行"
        exit 1
    fi

    if [[ "$MODE" != "none" ]]; then
        echo "ERROR: $NODE 网络模式不是 none"
        exit 1
    fi
done

# 获取容器 PID
PID1=$(docker inspect -f '{{.State.Pid}}' sat1)
PID2=$(docker inspect -f '{{.State.Pid}}' sat2)

if [[ ! "$PID1" =~ ^[1-9][0-9]*$ ]] ||
   [[ ! "$PID2" =~ ^[1-9][0-9]*$ ]]; then
    echo "ERROR: 容器 PID 无效"
    exit 1
fi

echo "sat1 PID: $PID1"
echo "sat2 PID: $PID2"

# 检查网络命名空间是否独立
NS1=$(readlink "/proc/$PID1/ns/net")
NS2=$(readlink "/proc/$PID2/ns/net")

echo "sat1 Namespace: $NS1"
echo "sat2 Namespace: $NS2"

if [[ "$NS1" == "$NS2" ]]; then
    echo "ERROR: 两个容器网络命名空间相同"
    exit 1
fi

echo "===== 2. 清理旧虚拟链路 ====="

# 删除容器内旧的 eth0
for PID in "$PID1" "$PID2"; do
    if nsenter -t "$PID" -n ip link show dev eth0 >/dev/null 2>&1; then
        nsenter -t "$PID" -n ip link del dev eth0
    fi
done

# 清理可能残留在宿主机中的 veth
ip link del dev veth-sat1 2>/dev/null || true
ip link del dev veth-sat2 2>/dev/null || true

echo "===== 3. 创建 veth pair ====="

ip link add veth-sat1 type veth peer name veth-sat2

echo "===== 4. 移动接口到容器网络命名空间 ====="

ip link set dev veth-sat1 netns "$PID1"
ip link set dev veth-sat2 netns "$PID2"

echo "===== 5. 配置接口名称 ====="

nsenter -t "$PID1" -n ip link set dev veth-sat1 name eth0
nsenter -t "$PID2" -n ip link set dev veth-sat2 name eth0

echo "===== 6. 配置 IP 地址 ====="

nsenter -t "$PID1" -n ip addr replace 10.10.1.1/30 dev eth0
nsenter -t "$PID2" -n ip addr replace 10.10.1.2/30 dev eth0

echo "===== 7. 启动网络接口 ====="

nsenter -t "$PID1" -n ip link set lo up
nsenter -t "$PID2" -n ip link set lo up

nsenter -t "$PID1" -n ip link set eth0 up
nsenter -t "$PID2" -n ip link set eth0 up

sleep 1

echo "===== 8. 检查网络接口 ====="

echo "--- sat1 ---"
nsenter -t "$PID1" -n ip -br addr

echo "--- sat2 ---"
nsenter -t "$PID2" -n ip -br addr

echo "===== 9. 验证双向通信 ====="

echo "--- sat1 -> sat2 ---"
docker exec sat1 ping -c 3 10.10.1.2

echo "--- sat2 -> sat1 ---"
docker exec sat2 ping -c 3 10.10.1.1

echo "===== PASS: 两节点虚拟网络创建成功 ====="
