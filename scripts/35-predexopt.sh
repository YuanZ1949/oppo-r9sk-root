#!/system/bin/sh
# Magisk service.d · 拉起「大 APK 预编译」守护（32-predexopt.sh --daemon）
# 部署位置：/data/adb/service.d/35-predexopt.sh
#
# 为什么需要它：本 ROM 装完大 App 不落 oat，PMS 下次开机会同步全量编译，
# 394MB 的 QQ 直接把开机拖死（详见 docs/15 §5.5）。守护每 15 分钟扫一次
# /data/app 下 >= 80MB 且缺 oat 的包，提前编一份 interpret-only 的 oat。
#
# 注意：它只能在「下次开机」前把账补上，救不了「装完立刻重启」这一次；
# 那种情况先手工 `sh /data/local/tmp/32-predexopt.sh --pkg <pkg>`。

R=/data/local/tmp
W=$R/32-predexopt.sh
LOG=/data/local/tmp/server.log
BB=/data/adb/magisk/busybox

log() { echo "[$($BB date '+%Y-%m-%d %H:%M:%S')] $*" >> "$LOG"; }

if [ -f "$W" ]; then
  setsid /system/bin/sh "$W" --daemon 900 >/dev/null 2>&1 &
  log "predexopt: daemon requested (min 80MB, interval 900s, log=/data/local/tmp/predexopt.log)"
else
  log "predexopt: missing $W, skipped (大包安装后开机会有 dex2oat OOM 风险)"
fi
