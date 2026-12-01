#!/system/bin/sh
# 41-opencode-daily-restart.sh — 每天 05:00 之后重启 chroot 里的 opencode serve
#
# 为什么需要：serve 是长驻 Node 进程，V8 堆和会话状态只增不减（实测 350 → 387 MB / 12 h）。
# 40-opencode-web.sh 已用 NODE_OPTIONS=--max-old-space-size=384 封顶，但老生代碎片、mmap、
# 会话缓存仍会累积；每天凌晨没人用时重启一次，RSS 回到 280–330 MB，且能顶住峰值。
#
# 部署：/data/adb/service.d/41-opencode-daily-restart.sh（必须 755，否则 Magisk 不执行）
# 日志：/data/local/tmp/opencode-restart.log（64 KB 轮转 .1）
# 幂等：/data/local/tmp/opencode-restart.last 记录「今天已经处理过」，一天只重启一次。
#
# 调度为什么不是「05:00–05:04 窗口」：
#   夜间设备会进 doze，`sleep` 在深睡里被挂起，醒来可能已经是 06:xx——
#   固定 5 分钟窗口会整天错过。改成「当天第一次轮询到 hour >= RUN_HOUR 就干」，
#   深睡醒来晚几个小时也只会晚点重启，不会漏。
#   守护启动当天会先写 flag（进程才刚被 40 拉起，没必要再重启一次），
#   所以部署当天不触发，第二天 05:00 起生效。
#
# 环境变量（默认值即生产值，仅用于本地模拟测试）：
#   PORT / RUN_HOUR / LOG / FLAG / START / PATTERN / CHROOT_PROC / SLEEP_FAST / SLEEP_SLOW

BB=/data/adb/magisk/busybox
LOG=${LOG:-/data/local/tmp/opencode-restart.log}
FLAG=${FLAG:-/data/local/tmp/opencode-restart.last}
PORT=${PORT:-4300}
RUN_HOUR=${RUN_HOUR:-5}
START=${START:-/data/adb/service.d/40-opencode-web.sh}
PATTERN=${PATTERN:-"opencode serve --hostname 0.0.0.0 --port $PORT"}
CHROOT_PROC=${CHROOT_PROC:-/data/debian/proc/1}
SLEEP_FAST=${SLEEP_FAST:-20}
SLEEP_SLOW=${SLEEP_SLOW:-300}

log() { echo "[$($BB date '+%F %T')] $*" >> "$LOG"; }

trim() {
  S=$($BB stat -c %s "$LOG" 2>/dev/null)
  case "$S" in ''|*[!0-9]*) : ;; *) [ "$S" -gt 65536 ] && $BB mv "$LOG" "$LOG.1" ;; esac
}

pids() { $BB pgrep -f "$PATTERN" 2>/dev/null; }

restart() {
  log "restart begin (mem: $(grep MemAvailable /proc/meminfo 2>/dev/null | tr -s ' '))"
  OLD=$(pids)
  if [ -n "$OLD" ]; then
    for p in $OLD; do kill -TERM "$p" 2>/dev/null; done
    i=0
    while [ $i -lt 30 ]; do
      [ -n "$(pids)" ] || break
      sleep 1
      i=$((i + 1))
    done
    for p in $(pids); do kill -KILL "$p" 2>/dev/null; done
    log "stopped: $(echo $OLD)"
  else
    log "no running instance"
  fi
  sleep 2
  sh "$START"
  NEW=$(pids | $BB head -1)
  if [ -n "$NEW" ]; then
    log "restart done, pid=$NEW ($(grep VmRSS /proc/$NEW/status 2>/dev/null | tr -s ' '))"
  else
    log "restart FAILED: process not found（下次开机 40 会重新拉起）"
  fi
}

log "daily-restart daemon start pid=$$ (run_hour=$RUN_HOUR port=$PORT)"

# 等 chroot 就绪，别在 40 的启动竞争里动手
i=0
while [ ! -e "$CHROOT_PROC" ] && [ $i -lt 120 ]; do
  sleep 2
  i=$((i + 1))
done

# 当天已处理：守护启动时进程刚被拉起，不重复重启
$BB date +%F > "$FLAG"
log "chroot ready, today marked done, waiting for >= ${RUN_HOUR}:00"

while :; do
  H=$($BB date +%H)
  D=$($BB date +%F)
  H=${H#0}; [ -n "$H" ] || H=0
  if [ "$H" -ge "$RUN_HOUR" ] && [ "$($BB cat "$FLAG" 2>/dev/null)" != "$D" ]; then
    echo "$D" > "$FLAG"
    restart
    trim
  fi

  # 窗口前密集轮询（保证整点附近及时），其余时间 5 分钟一醒，省电
  if [ "$H" -ge "$RUN_HOUR" ] && [ "$H" -lt $((RUN_HOUR + 2)) ] || [ "$H" = $((RUN_HOUR - 1)) ]; then
    sleep "$SLEEP_FAST"
  else
    sleep "$SLEEP_SLOW"
  fi
done
