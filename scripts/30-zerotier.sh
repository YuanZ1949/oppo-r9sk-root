#!/system/bin/sh
# 可选 · 开机启动 chroot 内的 ZeroTier One（root 身份，需要 /dev/net/tun）
# 部署位置：/data/adb/service.d/30-zerotier.sh ；日志：/data/local/tmp/server.log
#
# 关键点：
#  1) Android 只有 /dev/tun（char 10:200），而 ZeroTier 找 /dev/net/tun → 必须建软链
#     /dev 是 tmpfs，**重启就没了**，所以每次开机都要重建
#  2) zerotier-one -d 会 daemonize，但仍继承调用者的 stdout；
#     用 adb 手动执行时若不定向输出，会把 adb 会话一直挂住
#  3) 网络成员信息存在 /data/debian/var/lib/zerotier-one/networks.d，join 一次即可
#  4) ★ Android 的 netd 策略路由只查 per-network 表（wlan0 表里只有默认路由），
#     没有额外规则时，本机进程发往 zt 子网（192.168.193.0/24）的包会从 wlan0 出去被丢掉。
#     结果是：ZeroTier 自己 online，但手机 ping 不通任何 zt 对端，也不会和对端建立 peer，
#     对端同样看不到手机。补一条「按目的地址查 main 表」的规则即可（main 里才有 zt 路由）。
#  5) ★ 解析路由必须用 $BB awk：Android 7.1 的 toybox 没有 awk（/system/bin/awk 不存在），
#     用裸 awk 时命令替换恒为空 → 规则永远加不上，日志只会出现 "zt route not found"。

R=/data/debian
BB=/data/adb/magisk/busybox
LOG=/data/local/tmp/server.log

log() { echo "[$($BB date '+%Y-%m-%d %H:%M:%S')] zerotier: $*" >> "$LOG"; }

[ -x "$R/usr/sbin/zerotier-one" ] || { log "not installed, skip"; exit 0; }

mkdir -p /dev/net
[ -e /dev/net/tun ] || ln -s /dev/tun /dev/net/tun

# 等 10-server.sh 挂完 /proc
i=0
while [ ! -e "$R/proc/1" ] && [ $i -lt 60 ]; do sleep 1; i=$((i + 1)); done

# 等 Wi-Fi 拿到 IPv4（最长 120s）。注意 main 表里没有 default 路由
# （default 在 netd 的 per-network 表里），所以只能看 wlan0 的地址
i=0
while [ $i -lt 60 ]; do
  ip -4 addr show wlan0 2>/dev/null | grep -q 'inet ' && break
  sleep 2
  i=$((i + 1))
done

if $BB netstat -tln 2>/dev/null | grep -q ':9993 '; then
  log "already listening on 9993"
else
  LD_PRELOAD= /system/bin/chroot "$R" /usr/bin/env -i \
    PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    HOME=/root /usr/sbin/zerotier-one -d >> "$LOG" 2>&1
  log "start rc=$?"
fi

# ---- 4) 补 Android 策略路由（独立守护进程）----
# 规则本身：`ip rule add to <zt 子网> lookup main priority 21000`
# 为什么不能"开机加一次就完事"：切网 / 移动数据上线 / netd 重启都会重建规则链，
# 自定义规则会被清掉；2026-11-29 实测 11-24 加的规则 5 天后已消失，ZT 全不通。
# 旧实现是这里的 `( ... ) &` 子壳，跟随开机脚本父进程，父进程退出后它就死了 →
# 改为启动独立守护：setsid 脱离（ppid=1），无限复核，永不退出。
# 守护脚本：/data/local/tmp/31-zerotier-rule.sh（单实例由它自己的 pid 文件保证）
#
# 先同步补一条（用上次缓存到的子网），不等守护——守护起不来时 ZT 也不至于全断；
# 这条规则加在 zt 接口出现之前是合法的，接口一 UP 立刻生效。
DET=/data/local/tmp/zt-subnet.txt
CACHED=$(cat "$DET" 2>/dev/null)
if [ -n "$CACHED" ]; then
  if ip rule show 2>/dev/null | grep -q "to $CACHED lookup main"; then
    log "policy rule already present (cached): to $CACHED"
  elif ip rule add to "$CACHED" lookup main priority 21000 2>>"$LOG"; then
    log "policy rule added (cached, sync): to $CACHED lookup main"
  else
    log "WARN: sync policy rule add failed (cached): to $CACHED"
  fi
fi

W=/data/local/tmp/31-zerotier-rule.sh
if [ -f "$W" ]; then
  setsid /system/bin/sh "$W" >/dev/null 2>&1 &
  log "policy-rule daemon requested (setsid, log=/data/local/tmp/zt-watch.log)"
else
  log "missing $W, policy-rule daemon skipped (ZT 子网将不可达)"
fi
