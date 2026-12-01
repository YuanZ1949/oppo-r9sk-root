#!/system/bin/sh
# 32-predexopt.sh — 给大 APK 预生成 oat，防止开机 dex2oat OOM 死循环
#
# 背景（docs/15 §5.5）：
#   本 ROM 装完大 App 不落 oat；PMS 下次开机会同步调 dex2oat 用默认 speed 过滤器
#   （全量 AOT）+ 512MB 堆 + 8 线程去编，394MB 的 QQ 直接 GC 空转把开机拖死，
#   system_server 被看门狗杀掉 → 重启 → 再卡，形成循环。
#   这里提前给大包编一份 oat，PMS 看到 oat 合法就不再开机编译。
#
# 过滤器（--filter，默认 interpret-only）：
#   interpret-only  只校验不编译，最省内存（~1.5min/400MB），App 走解释执行/JIT。
#                   注意：ART 6.0.1 的 DoCall 里 `new String` 改写缓存是无锁 map
#                   （runtime/interpreter/interpreter_common.cc:664），多线程同时
#                   首次执行会并发改红黑树 → SIGSEGV（tombstone_07，QQ:MSF）。
#   speed           全量 AOT，编译期就把 String.<init> 换成 StringFactory，绕开
#                   上述竞争路径，冷启动也快；代价是编译重（~10-30min/400MB）且
#                   oat 大，务必 -j2 + 1GB 堆，并先腾出内存，否则会被 OOM killer 打断。
#
# 用法：
#   sh 32-predexopt.sh --pkg com.tencent.mobileqq     # 单个包（已有效则跳过）
#   sh 32-predexopt.sh --pkg <pkg> --force            # 强制重编（会先截断旧 oat）
#   sh 32-predexopt.sh --pkg <pkg> --force --filter speed   # 用 speed 重编
#   sh 32-predexopt.sh --pkg <pkg> --force --filter speed --backend Quick  # 省内存后端
#   sh 32-predexopt.sh --scan --min-mb 80             # 扫全部：APK >= 80MB 且缺 oat 的编
#   sh 32-predexopt.sh --list --min-mb 80             # 只列候选，不编
#   sh 32-predexopt.sh --daemon 900                   # 常驻：启动扫一次，之后每 900s
#
# 实测（本机 3.68GB RAM）：
#   * 微信 271MB：speed + Quick 后端 4 分钟成功，oat 609MB。
#   * QQ 394MB：speed/space/Quick、1024m/2048m 全失败（std::bad_alloc / SIGSEGV），
#     是这个 ROM 的 ART 6.0.1 编不动这么大的包，只能保留 interpret-only。
#   * 编译前先 `am force-stop` 大 App 腾内存；编到临时文件，失败不动线上 oat。
#
# 约束（都是实机踩出来的）：
#   * 只处理 /data/app/ 下的包；/system/app 的 oat 在 /data/dalvik-cache，
#     magisk 域写不进去（SELinux），系统包不归本脚本管。
#   * split APK（pm path 多行）跳过：一份 oat 覆盖不了多个 apk，交给系统。
#   * oat 目录里 root 能建文件，但 rm/chmod 会被 SELinux 拦；所以失败时用 `: > file`
#     截断，不要 rm。chown 是放行的。
#   * Android 6 没有 --compiler-filter=verify（Android 7 才有）；合法值只有
#     interpret-only / space / speed / everything / time 之类。
#   * 换过滤器重编必须带 --force：oat 存在即视为“已有效”，与过滤器无关。

BB=/data/adb/magisk/busybox
LOG=/data/local/tmp/predexopt.log
PIDF=/data/local/tmp/predexopt.pid
DEX2OAT=/system/bin/dex2oat

MODE=""
PKG=""
MIN_MB=80
FORCE=0
INTERVAL=900
FILTER=interpret-only
BACKEND=""
RC_ALL=0

log() {
  echo "[$($BB date '+%Y-%m-%d %H:%M:%S')] $*" >> "$LOG"
  SZ=$($BB stat -c %s "$LOG" 2>/dev/null)
  case "$SZ" in
    ''|*[!0-9]*) : ;;
    *) [ "$SZ" -gt 65536 ] && mv "$LOG" "$LOG.1" ;;
  esac
}

usage() {
  $BB awk 'NR>1 && /^#/ {sub(/^# ?/,""); print; next} NR>1 {exit}' "$0"
  exit 2
}

# ---- 参数 ----
while [ $# -gt 0 ]; do
  case "$1" in
    --pkg)      MODE=pkg;  PKG="$2"; shift 2 ;;
    --scan)     MODE=scan; shift ;;
    --list)     MODE=list; shift ;;
    --daemon)   MODE=daemon; INTERVAL="${2:-900}"; shift 2 ;;
    --min-mb)   MIN_MB="$2"; shift 2 ;;
    --filter)   FILTER="$2"; shift 2 ;;
    --backend)  BACKEND="$2"; shift 2 ;;
    --force)    FORCE=1; shift ;;
    -h|--help)  usage ;;
    *) echo "unknown arg: $1"; usage ;;
  esac
done
[ -n "$MODE" ] || usage
[ -x "$DEX2OAT" ] || { echo "missing $DEX2OAT"; exit 1; }
# 必须 root：要读 /data/app 下的 apk、写 oat、改 owner；用 shell 跑会得到一堆
# "busybox: not found / Permission denied"，容易误判成脚本坏了。
if [ "$(id -u)" != "0" ]; then
  echo "需要 root：adb shell su -c 'sh $0 $*'"
  exit 1
fi
[ -x "$BB" ] || { echo "missing $BB"; exit 1; }

# 单实例（daemon 模式）：核对 cmdline，别被复用的 pid 骗了
is_me() {
  [ -n "$1" ] && [ -d "/proc/$1" ] || return 1
  $BB tr '\0' ' ' < "/proc/$1/cmdline" 2>/dev/null | $BB grep -q '32-predexopt' || return 1
  return 0
}

isa_of_pkg() { # $1=pkg -> arm64 / arm
  A=$(dumpsys package "$1" 2>/dev/null | $BB grep -m1 'primaryCpuAbi=' | $BB cut -d= -f2)
  case "$A" in
    arm64*) echo arm64 ;;
    arm*)   echo arm ;;
    *)      # 纯 Java 包没有 native lib，按设备主 ABI
            P=$(getprop ro.product.cpu.abi)
            case "$P" in arm64*) echo arm64 ;; *) echo arm ;; esac ;;
  esac
}

oat_of_apk() { # $1=apk $2=isa -> oat 路径
  D=${1%/*}
  echo "$D/oat/$2/base.odex"
}

oat_ok() { # $1=oat $2=apk
  [ -f "$1" ] || return 1
  S=$($BB stat -c %s "$1" 2>/dev/null)
  case "$S" in ''|*[!0-9]*) return 1 ;; esac
  [ "$S" -gt 0 ] || return 1
  # oat 必须比 APK 新（APK 更新后旧 oat 失效）
  [ "$1" -nt "$2" ] 2>/dev/null && return 0
  return 1
}

compile_one() { # $1=pkg $2=apk $3=isa $4=oat
  PKG=$1; APK=$2; ISA=$3; OAT=$4
  SZ=$($BB stat -c %s "$APK" 2>/dev/null)
  log "compile: $PKG isa=$ISA apk=${SZ}B filter=$FILTER backend=${BACKEND:-default} oat=$OAT"

  OD=${OAT%/*}
  [ -d "$OD" ] || { $BB mkdir -p "$OD" 2>/dev/null && log "mkdir $OD"; }
  $BB chown system:install "$OD" 2>/dev/null
  $BB chmod 771 "$OD" 2>/dev/null

  # 先编到 /data/local/tmp，成功才覆盖线上 oat。
  # 直接在 oat 路径上截断再编，一旦被 LMK 杀/编译崩溃就留下 0 字节 oat，
  # PMS 会认为无效 → 下次开机用 speed+512m+8 线程重编 → 又 OOM 循环。
  TMP=/data/local/tmp/predexopt-$PKG.odex
  $BB rm -f "$TMP" 2>/dev/null

  # oom_score_adj=-1000：dex2oat 编大包时 RSS 会到 1.5GB+，不加保护会被 LMK 杀掉。
  # 只在本函数内生效，编完恢复，避免守护进程自己变成不可杀。
  OLD_ADJ=$($BB cat /proc/$$/oom_score_adj 2>/dev/null)
  echo -1000 > /proc/$$/oom_score_adj 2>/dev/null

  BE=""
  [ -n "$BACKEND" ] && BE="--compiler-backend=$BACKEND"
  "$DEX2OAT" \
    --dex-file="$APK" --dex-location="$APK" \
    --oat-file="$TMP" \
    --instruction-set="$ISA" \
    --instruction-set-variant=generic --instruction-set-features=default \
    $BE \
    --runtime-arg -Xms64m --runtime-arg -Xmx1024m \
    -j2 --compiler-filter="$FILTER" >> "$LOG" 2>&1
  RC=$?

  case "$OLD_ADJ" in ''|*[!0-9-]*) : ;; *) echo "$OLD_ADJ" > /proc/$$/oom_score_adj 2>/dev/null ;; esac

  SZ2=$($BB stat -c %s "$TMP" 2>/dev/null)
  if [ $RC -ne 0 ] || [ -z "$SZ2" ] || [ "$SZ2" -lt 1024 ] 2>/dev/null; then
    log "FAIL: dex2oat rc=$RC $PKG tmp=${SZ2:-0}B（线上 oat 未动，开机仍安全）"
    $BB rm -f "$TMP" 2>/dev/null
    RC_ALL=1
    return 1
  fi
  # 覆盖而不是 rm：保持 inode，SELinux 上下文（dalvikcache_data_file）不变
  $BB cat "$TMP" > "$OAT" 2>/dev/null || { log "FAIL: cannot write $OAT"; RC_ALL=1; return 1; }
  $BB chown system:install "$OAT" 2>/dev/null
  $BB chmod 644 "$OAT" 2>/dev/null
  $BB rm -f "$TMP" 2>/dev/null
  SZ2=$($BB stat -c %s "$OAT" 2>/dev/null)
  log "OK: $PKG oat=${SZ2}B filter=$FILTER"
  return 0
}

handle_pkg() { # $1=pkg, $2=1 只列
  P=$1; LIST_ONLY=$2
  PATHS=$(pm path "$P" 2>/dev/null | $BB sed -n 's/^package://p')
  N=$(echo "$PATHS" | $BB grep -c . )
  [ "$N" -ge 1 ] || { log "skip $P: no apk path"; return 0; }
  if [ "$N" -gt 1 ]; then
    log "skip $P: split apk ($N paths)，交给系统"
    return 0
  fi
  APK=$PATHS
  case "$APK" in /data/app/*) : ;; *) return 0 ;; esac   # 系统包不管

  SZ=$($BB stat -c %s "$APK" 2>/dev/null)
  case "$SZ" in ''|*[!0-9]*) return 0 ;; esac
  [ "$SZ" -ge $((MIN_MB * 1024 * 1024)) ] || return 0

  ISA=$(isa_of_pkg "$P")
  OAT=$(oat_of_apk "$APK" "$ISA")

  if [ "$FORCE" -eq 0 ] && oat_ok "$OAT" "$APK"; then
    [ "$LIST_ONLY" = 1 ] && echo "OK   $P ${SZ}B oat=$OAT"
    return 0
  fi

  if [ "$LIST_ONLY" = 1 ]; then
    echo "MISS $P ${SZ}B isa=$ISA oat=$OAT"
    return 0
  fi

  compile_one "$P" "$APK" "$ISA" "$OAT"
}

scan_all() { # $1=1 只列
  LIST_ONLY=$1
  LISTF=/data/local/tmp/predexopt.list
  pm list packages -f 2>/dev/null \
    | $BB sed -n 's/^package:\(.*\.apk\)=\(.*\)$/\2 \1/p' > "$LISTF"
  # 用重定向而不是管道：管道会让 while 在子壳里跑，compile 的失败码传不回来
  while read P APK; do
    case "$APK" in /data/app/*) : ;; *) continue ;; esac
    SZ=$($BB stat -c %s "$APK" 2>/dev/null)
    case "$SZ" in ''|*[!0-9]*) continue ;; esac
    [ "$SZ" -ge $((MIN_MB * 1024 * 1024)) ] || continue
    handle_pkg "$P" "$LIST_ONLY"
  done < "$LISTF"
}

case "$MODE" in
  pkg)
    [ -n "$PKG" ] || usage
    handle_pkg "$PKG" 0
    ;;
  list)
    scan_all 1
    ;;
  scan)
    log "=== scan start (min ${MIN_MB}MB) ==="
    scan_all 0
    log "=== scan done ==="
    ;;
  daemon)
    if [ -f "$PIDF" ]; then
      OLD=$($BB cat "$PIDF" 2>/dev/null)
      is_me "$OLD" && { echo "already running pid=$OLD"; exit 0; }
    fi
    echo $$ > "$PIDF"
    log "daemon start pid=$$ interval=${INTERVAL}s min=${MIN_MB}MB"
    while :; do
      if ps 2>/dev/null | $BB grep -q '[d]ex2oat'; then
        log "skip round: dex2oat already running"
      else
        scan_all 0
      fi
      sleep "$INTERVAL"
    done
    ;;
esac

exit $RC_ALL
