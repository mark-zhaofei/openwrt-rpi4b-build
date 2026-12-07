#!/bin/sh
# 带断点续传的 artifact 下载器
#
# 为什么不用 tools/fetch_artifact.py 里的 curl --retry：
#   curl --retry 默认不带 -C -，每次重试都从 0 字节重来。481 MB 的产物
#   在跨国链路上断一次就白下十几分钟，断两次就可能永远下不完。
#   实测症状：zip 从 414 MB 掉回 237 MB —— 这就是重试从头开始。
#
# 做法：先用一次请求把 302 的 Location（Azure Blob 签名直链）拿到手，
#   之后所有重试都直接打这条直链，并带 -C - 续传。签名直链不需要
#   Authorization 头，也就不存在 curl 跨主机丢弃 Authorization 的问题。
#
# 用法:
#   GH_TOKEN=... sh tools/dl_artifact.sh <artifact_id> <输出zip> <期望字节数>
set -u

AID="$1"
OUT="$2"
EXPECT="$3"
API="https://api.github.com/repos/mark-zhaofei/openwrt-rpi4b-build/actions/artifacts/$AID/zip"

# 1. 拿签名直链（不跟随重定向，只读 Location）
URL=$(curl -sS --max-time 60 \
        -H "Authorization: Bearer $GH_TOKEN" \
        -H "Accept: application/vnd.github+json" \
        -o /dev/null -w '%{redirect_url}' "$API")
case "$URL" in
  https://*) : ;;
  *) echo "拿不到直链，返回: [$URL]"; exit 1 ;;
esac
# 只打印主机名，避免把带签名的直链整体打到日志里
echo "直链主机: $(echo "$URL" | cut -d/ -f3)"

# 2. 续传循环。每轮最多 3000 秒；下完就比字节数
i=0
while [ $i -lt 40 ]; do
  i=$((i+1))
  HAVE=$( [ -f "$OUT" ] && stat -c %s "$OUT" || echo 0 )
  if [ "$HAVE" -ge "$EXPECT" ]; then
    echo "已完成: $HAVE 字节 (期望 $EXPECT)"
    break
  fi
  echo "[$i] 已有 $HAVE / $EXPECT 字节，续传..."
  # -C -   从已有长度续传
  # --retry 3 --retry-delay 5  单轮内的抖动重试
  # 注意：不用 --retry-all-errors，否则 416 之类的也会重试
  curl -sS -L -C - --max-time 3000 --retry 3 --retry-delay 5 \
       -o "$OUT" "$URL" || echo "  本轮 curl 退出码 $?"
  HAVE=$( [ -f "$OUT" ] && stat -c %s "$OUT" || echo 0 )
  echo "  本轮结束: $HAVE / $EXPECT"
done

FINAL=$( [ -f "$OUT" ] && stat -c %s "$OUT" || echo 0 )
if [ "$FINAL" -ne "$EXPECT" ]; then
  echo "!!! 大小不符: $FINAL != $EXPECT"
  exit 2
fi
echo "OK: $OUT ($FINAL 字节)"
