#!/system/bin/sh
# ZeroTier 策略路由守护进程（由 scripts/30-zerotier.sh 在开机时用 setsid 拉起）
#
# 部署：adb push scripts/31-zerotier-rule.sh /data/local/tmp/31-zerotier-rule.sh
#       （30-zerotier.sh 会 `setsid sh /data/local/tmp/31-zerotier-rule.sh &`）
# 日志：/data/local/tmp/zt-watch.log（超过 64 KB 自动截断并留 .1）
# 状态：/data/local/tmp/zt-rule.pid
#
# 为什么需要这个守护（不是加一次就完事）：
#   1) Android 的 netd 只给进程查 per-network 表，`192.168.193.0/24 dev ztXXXX` 只在 main 表里；
#      没有 `ip rule ... lookup main` 时，本机发往 zt 子网的包会从 wlan0 出去被丢掉
#      （ZT 显示 online，但对端完全不可达）。
#   2) 这条自定义规则**会被清掉**：切网、移动数据上线、netd 重启都会重建规则链。
#      2026-11-29 实测：11-24 加的规则在 5 天后已经消失，ZT 2222/4300 全不通。
#   3) 之前的实现是 30-zerotier.sh 里的 `( ... ) &` 子壳：跟随开机脚本父进程，
#      父进程退出/被回收后就死了（日志停在 "zt route not found after 15min"），
#      从此再没有任何东西补规则。
#
# 本脚本的设计：
#   * setsid 脱离父进程（ppid=1），不会随开机脚本退出而收掉
#   * 无限循环，60 s 复核一次：接口没出现就等，规则没了就补 —— 永不主动退出
#   * 先用 /data/local/tmp/zt-subnet.txt 缓存里的子网立刻补规则，接口一出现即通
#   * 单实例（pid 文件），重复启动直接退出

BB=/data/adb/magisk/busybox
LOG=/data/local/tmp/zt-watch.log
DET=/data/local/tmp/zt-subnet.txt
PIDF=/data/local/tmp/zt-rule.pid
PRIO=21000

# ---- 单实例 ----
# 注意：不能只看 /proc/<pid> 在不在。pid 会被系统复用（实测重启后旧 pid 被别的
# 进程占走，守护误判"已在运行"直接退出，规则从此没人维护）。必须核对 cmdline。
is_me() {
  [ -n "$1" ] && [ -d "/proc/$1" ] || return 1
  $BB tr '\0' ' ' < "/proc/$1/cmdline" 2>/dev/null | $BB grep -q '31-zerotier-rule' || return 1
  return 0
}
if [ -f "$PIDF" ]; then
  OLD=$(cat "$PIDF" 2>/dev/null)
  case "$OLD" in
    ''|*[!0-9]*) : ;;
    *) is_me "$OLD" && { echo "already running pid=$OLD"; exit 0; } ;;
  esac
fi
echo $$ > "$PIDF"

log() {
  echo "[$($BB date '+%Y-%m-%d %H:%M:%S')] $*" >> "$LOG"
  # 简单轮转：> 64 KB 就把当前日志挪成 .1，新文件重新开始
  SZ=$($BB stat -c %s "$LOG" 2>/dev/null)
  case "$SZ" in
    ''|*[!0-9]*) : ;;
    *) [ "$SZ" -gt 65536 ] && mv "$LOG" "$LOG.1" ;;
  esac
}

ensure_rule() {
  ip rule show 2>/dev/null | $BB grep -q "to $1 lookup main" && return 0
  if ip rule add to "$1" lookup main priority $PRIO 2>>"$LOG"; then
    log "rule added: to $1 lookup main priority $PRIO"
    return 0
  fi
  log "FAILED to add rule for $1"
  return 1
}

SUBNET=""
[ -s "$DET" ] && SUBNET=$(cat "$DET" 2>/dev/null)
log "start pid=$$ subnet=[$SUBNET]"

i=0
while :; do
  if [ -z "$SUBNET" ]; then
    SUBNET=$(ip -4 route show 2>/dev/null | $BB awk '/ dev zt/ && /proto kernel/ {print $1; exit}')
    if [ -n "$SUBNET" ]; then
      echo "$SUBNET" > "$DET"
      log "detected subnet: $SUBNET (cached)"
    fi
  fi

  [ -n "$SUBNET" ] && ensure_rule "$SUBNET"

  # 前 5 分钟每 10 s 一次（等 ZT 接口出现/规则就位），之后每分钟一次
  if [ $i -lt 30 ]; then sleep 10; else sleep 60; fi
  i=$((i + 1))
done
