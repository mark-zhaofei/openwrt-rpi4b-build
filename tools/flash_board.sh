#!/bin/sh
# 刷板流程（按 docs/PARTITION.md 第 1~6 步）
#
# 为什么要有这个脚本：sysupgrade 在 104MB -> 512MB 时走的是
# 「dd 重写盘头 + partx -d / -a」这条路（/lib/upgrade/platform.sh），
# partx -d 之后、-a 之前那一刻分区表是空的，此时断电 = 卡废。
# 所以每一步都要先记录下来，失败了能知道停在哪。
#
# 用法:
#   sh tools/flash_board.sh <img.gz>            # 板子地址自动解析
#   BOARD=192.168.137.60 sh tools/flash_board.sh <img.gz>
set -e

IMG="$1"
[ -f "$IMG" ] || { echo "用法: sh tools/flash_board.sh <img.gz>"; exit 1; }

BOARD="${BOARD:-$(ssh -G rpi4b 2>/dev/null | awk '/^hostname /{print $2}')}"
echo "board = $BOARD"
echo "img   = $IMG ($(du -h "$IMG" | awk '{print $1}'))"

echo ""
echo "=== 1. 刷前基线（存档，用于对比） ==="
ssh -o BatchMode=yes "root@$BOARD" '
  echo "p2_seconds=$(cat /sys/class/block/mmcblk0p2/size)"
  echo "p2_bytes=$(( $(cat /sys/class/block/mmcblk0p2/size) * 512 ))"
  echo "overlay=$(df -h /overlay | awk "NR==2{print \$2}")"
  echo "kernel=$(uname -r)"
  echo "fwver=$(cat /etc/firmware-version 2>/dev/null || echo NONE)"
  echo "uptime=$(cut -d. -f1 /proc/uptime)s"
'

echo ""
echo "=== 2. 备份配置并拉回本地 ==="
ssh -o BatchMode=yes "root@$BOARD" 'sysupgrade -b /tmp/backup.tar.gz && ls -l /tmp/backup.tar.gz'
BK="backup-$(date +%Y%m%d-%H%M%S).tar.gz"
scp -q "root@$BOARD:/tmp/backup.tar.gz" "$BK"
echo "  备份存到 $BK ($(du -h "$BK" | awk '{print $1}'))"

echo ""
echo "=== 3. 传固件 ==="
scp "$IMG" "root@$BOARD:/tmp/fw.img.gz"
ssh -o BatchMode=yes "root@$BOARD" 'ls -l /tmp/fw.img.gz'

echo ""
echo "=== 4. 板上校验 sha256 ==="
LOCAL_SHA=$(sha256sum "$IMG" | awk '{print $1}')
REMOTE_SHA=$(ssh -o BatchMode=yes "root@$BOARD" 'sha256sum /tmp/fw.img.gz' | awk '{print $1}')
echo "  local =$LOCAL_SHA"
echo "  remote=$REMOTE_SHA"
[ "$LOCAL_SHA" = "$REMOTE_SHA" ] || { echo "!!! sha256 不一致，停止"; exit 2; }
echo "  一致"

echo ""
echo "=== 5. sysupgrade -T 干跑（不写盘） ==="
ssh -o BatchMode=yes "root@$BOARD" 'sysupgrade -T /tmp/fw.img.gz' 2>&1 | tail -20

echo ""
echo "=== 6. 正式升级（SSH 会自断，这是正常的） ==="
echo "    纪律：不要断电、不要拔卡，等它重启完"
ssh -o BatchMode=yes "root@$BOARD" 'sysupgrade -v /tmp/fw.img.gz' 2>&1 || true

echo ""
echo "=== 7. 等板子回来（地址很可能变了，不能死等旧 IP） ==="
# 实测：.60 刷完变成 .135。原因是分区表被重写，板子重新入网拿新租约。
# 所以先试旧地址，太久不回就交给 verify-remote.sh 重新解析。
OLD="$BOARD"
NEW=""
i=0
while [ $i -lt 45 ]; do
  i=$((i+1))
  if ssh -o BatchMode=yes -o ConnectTimeout=3 "root@$OLD" 'echo up' 2>/dev/null | grep -q up; then
    NEW="$OLD"
    echo "  旧地址 $OLD 已回应"
    break
  fi
  printf '.'
  sleep 4
done

if [ -z "$NEW" ]; then
  echo ""
  echo "  旧地址 $OLD 未回应，重新解析地址（扫 ARP + 网段）..."
  # verify-remote.sh 的第一行就是 "board: <ip>   (resolved via ...)"
  for k in 1 2 3 4 5; do
    NEW=$(sh "$(dirname "$0")/../scripts/verify-remote.sh" 2>/dev/null \
          | sed -n 's/^board: \(\S*\).*/\1/p')
    [ -n "$NEW" ] && break
    echo "  第 $k 次解析失败，稍后重试..."
    sleep 10
  done
fi

if [ -z "$NEW" ]; then
  echo "!!! 板子没回来。救援路径：串口 GPIO14/15 (ttyS0) 115200 8N1" >&2
  exit 3
fi
echo "  板子现在在 $NEW"
if [ "$NEW" != "$OLD" ]; then
  echo "  注意：地址从 $OLD 变成了 $NEW，记得同步 ~/.ssh/config 里的 rpi4b 别名"
fi

echo ""
echo "=== 8. 刷后核对 ==="
ssh -o BatchMode=yes "root@$NEW" '
  echo "p2_seconds=$(cat /sys/class/block/mmcblk0p2/size)"
  echo "p2_bytes=$(( $(cat /sys/class/block/mmcblk0p2/size) * 512 ))"
  echo "overlay=$(df -h /overlay | awk "NR==2{print \$2}")"
  echo "kernel=$(uname -r)"
  echo "fwver=$(cat /etc/firmware-version 2>/dev/null || echo NONE)"
  echo "uptime=$(cut -d. -f1 /proc/uptime)s"
'
echo ""
echo "硬证据：p2_bytes 从 109051904(104MiB) 变成 536870912(512MiB) 才算 PARTSIZE 生效"
echo ""
echo "=== 9. 完整验证 ==="
sh "$(dirname "$0")/../scripts/verify-remote.sh"

