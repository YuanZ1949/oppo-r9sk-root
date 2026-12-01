# 15 · ZeroTier 远程接入 + OpenCode 2（arm64）装进 chroot（含 web 服务自启）

> 采集：`evidence/2026-11-24-zerotier-opencode.txt`、`evidence/2026-11-24-opencode-web-zt.txt`
> 脚本：`scripts/30-zerotier.sh`（ZeroTier + 策略路由）、`scripts/40-opencode-web.sh`（web 服务）、`scripts/41-opencode-daily-restart.sh`（每日重启）
> 采集：`evidence/2026-12-01-opencode-heap-restart.txt`（§5.6）
> 时间：2026-11-24 · 实机实测（Debian 12.15 arm64 chroot / 内核 3.18.24）
> 2026-11-29 修订：策略路由规则会被 netd 清掉（实测 5 天后消失），改为独立守护进程 `31-zerotier-rule.sh`
> 2026-12-01 修订：opencode 常驻进程加 V8 老生代上限 + 每日 05:00 重启（§5.6）

---

## 1. 结论速览

| 项 | 结果 |
| --- | --- |
| ZeroTier | `zerotier-one 1.16.2` arm64，已 `join 8bd5124fd6ff23d9`，节点地址 **`23697636b0`** |
| 网络状态 | **OK**，托管 IP **`192.168.193.5/24`**；与 PC(`192.168.2.161`) 走 **DIRECT 局域网路径**（14 ms） |
| 开机自启 | `30-zerotier.sh`（含策略路由）/ `40-opencode-web.sh`，重启后 9993 + 4300 均在听 |
| OpenCode | **v2.2.5** arm64 单文件二进制（248 MB）装到 `/usr/local/bin/opencode`，**不需要 Node** |
| 插件 | 与本机一致：本地 `plugins/yzopencode` + npm `@herjarsa/oh-my-openagent-v2@0.4.2`（两者都已实际生效） |
| web 服务 | `opencode serve --hostname 0.0.0.0 --port 4300 --service`，以 uid 2000 常驻；**PC 与 ZT 两侧均 200** |
| web 口令 | 与 PC 同一份 `service.json`（Basic 认证，用户名 `opencode`）；**文件不入库** |
| 端到端 | `opencode run --model opencode/deepseek-v4.1-flash-free "…"` → **`CHROOT_OK`，23 s** |

重启计时（`adb reboot` 起算，最后一次）：SSH **26.1 s**、web 4300 **26.1 s**、
ZT 策略规则 21000 **26.1 s**、PC 经 ZT 访问 web **26.1 s**。

---

## 2. ZeroTier

### 2.1 装（root，chroot 内）

```sh
adb shell 'su -c "LD_PRELOAD= /system/bin/chroot /data/debian /usr/bin/env -i \
  PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin HOME=/root \
  /bin/sh -c \"apt-get install -y -qq curl ca-certificates; curl -sS https://install.zerotier.com | bash\""'
```

- 官方脚本加 ZeroTier 源 → 装上 `zerotier-one 1.16.2`（arm64）。
- chroot 里**没有 systemd**，所以脚本末尾会报 `cannot start service`，属正常；用下面的方式手动/开机启动。

### 2.2 `/dev/net/tun`：这一步不做就起不来

内核/Android 侧只有 **`/dev/tun`（char `10:200`，属主 `system:vpn`）**，而 ZeroTier 找的是 `/dev/net/tun`：

```sh
mkdir -p /dev/net && ln -s /dev/tun /dev/net/tun
```

> `/dev` 是 **tmpfs**，**重启就丢**，所以 `30-zerotier.sh` 每次开机都会重建这条软链。
> chroot 里的 `/dev` 是 bind 自 Android 的 `/dev`，所以这个软链在 chroot 内也可见。

### 2.3 启动 / 加入网络

```sh
adb shell 'su -c "LD_PRELOAD= /system/bin/chroot /data/debian /usr/bin/env -i \
  PATH=/usr/sbin:/usr/bin:/sbin:/bin /usr/sbin/zerotier-one -d"'
adb shell 'su -c "LD_PRELOAD= /system/bin/chroot /data/debian /usr/bin/env -i \
  PATH=/usr/sbin:/usr/bin:/sbin:/bin /bin/sh -c \"zerotier-cli info; zerotier-cli join 8bd5124fd6ff23d9\""'
```

- `zerotier-one -d` 会 daemonize，但**仍然继承调用者的 stdout**。用 `adb shell` 手动执行时若不定向输出，adb 会一直挂住（第一次就踩了，命令超时 180 s）。脚本里已 `>> "$LOG" 2>&1`。
- 网络成员信息存放在 `/data/debian/var/lib/zerotier-one/networks.d`，**join 一次就持久**。

### 2.4 授权（已完成）

1. https://my.zerotier.com → 网络 `8bd5124fd6ff23d9` → Members；
2. 勾选 **`23697636b0`** 的 Auth（已由用户完成）。

授权前 `ACCESS_DENIED`，授权后：

```
200 info 23697636b0 1.16.2 ONLINE
200 listnetworks 8bd5124fd6ff23d9 My da:00:96:a0:79:a2 OK PRIVATE ztyqb623ap 192.168.193.5/24
```

### 2.5 ★ 策略路由：不做这一步，ZT「online 但谁也通不了」

这是本项目最隐蔽的一个坑，现象非常有迷惑性：

- `zerotier-cli info` → `ONLINE`，`listnetworks` → `OK`，`zt*` 接口 UP，IP 也对；
- 但手机 ping 不通任何 zt 地址，PC 也访问不了手机 zt IP；
- `tcpdump -i wlan0 'udp port 9993'` 只看到手机在跟 **planet 服务器**（如 `185.152.67.145`、`103.195.103.66`）打洞，
  **从不**与同局域网的 PC（`192.168.2.161`）直接通信。

真因不是 ZT，而是 **Android 的策略路由**：netd 给进程只留了 per-network 表
（`ip rule … oif wlan0 lookup wlan0` 等），而 wlan0 表里只有默认路由；
`192.168.193.0/24 dev ztyqb623ap` 这条路由只在 **main 表**里。
于是发往 zt 子网的包被 wlan0 默认路由带走，到 LAN 上被丢弃。

```sh
ip rule add to 192.168.193.0/24 lookup main priority 21000
```

加完立刻生效：`zerotier-cli peers` 里出现 `8c9fe6aa1c … 192.168.2.161/47197  DIRECT  14ms`，
PC 访问 `http://192.168.193.5:4300/` → **200 / 89 ms**。

两个配套细节（脚本里都已处理）：

| 细节 | 原因 |
| --- | --- |
| 必须用 `$BB awk` 解析路由 | Android 7.1 的 toybox **没有 awk**（`/system/bin/awk` 不存在），裸 `awk` 恒为空 → 规则永远加不上，日志只有 `zt route not found` |
| 开机等网络不能看 main 表的 default 路由 | main 表里**没有** default（在 netd per-network 表），要等 `ip -4 addr show wlan0` 出现 `inet` |
| 补规则放后台 + 子网缓存 | ZT 接口出现时间不可控（网络就绪前启动要 2 min+）；`/data/local/tmp/zt-subnet.txt` 让下次开机**先加规则**，接口一出现即通 |

#### 2.5.1 规则会消失（2026-11-29 实测）

**加一次不等于永久有效。** 11-24 加的 `21000` 规则，到 11-29 已经不在 `ip rule show` 里了——
切网、移动数据上线、netd 重启都会重建规则链，自定义规则被一并清掉。表现和 2.5 的
“ZT online 但全不通”一模一样：ZT 侧 `192.168.193.5` 的 2222/4300 全部超时，LAN 侧正常。

修法是**独立守护进程**（`scripts/31-zerotier-rule.sh`）：

| 设计点 | 原因 |
| --- | --- |
| `setsid` 脱离（`PPid=1`） | 旧实现是 `30-zerotier.sh` 里的 `( … ) &` 子壳，随开机脚本父进程退出而死，日志永远停在 `zt route not found after 15min` |
| 单实例 pid 文件 `/data/local/tmp/zt-rule.pid` | 重启/重复拉起不会叠出多个循环。**必须核对 `/proc/<pid>/cmdline`**，不能只看 `/proc/<pid>` 在不在——实测重启后旧 pid 被系统进程复用，守护误判“已在运行”直接退出，规则从此没人维护（2026-11-29 23:56 踩到） |
| `30-zerotier.sh` 先用缓存子网**同步**加一条 | 守护起不来时 ZT 也不至于全断；这条规则在 zt 接口出现前加是合法的，接口一 UP 立刻生效 |
| 前 30 次 10 s 复核，之后 60 s | 开机阶段网络还没稳定，要密一点；稳定后低频，几乎零开销 |
| 先读 `/data/local/tmp/zt-subnet.txt` | 开机时 zt 接口可能还没出现，先按缓存子网加规则，接口一出现立刻通 |
| 日志 `/data/local/tmp/zt-watch.log`（>64 KB 自动轮转 `.1`） | 只在「加了规则 / 检测到子网」时写，平时静默 |

**验证方法（真删真恢复，别只看进程在不在）**：

```sh
adb shell su -c 'ip rule del to 192.168.193.0/24 lookup main priority 21000'   # 删掉
sleep 70                                                                       # 等守护复核
adb shell su -c 'ip rule show | grep 21000'                                    # 应重新出现
ssh -p 2222 yuan@192.168.193.5 'echo ZT_OK'                                    # ZT 侧 SSH 恢复
```

2026-11-29 实测：23:24 删除 → 23:25:39 守护自动加回 → ZT SSH 立即恢复。

### 2.6 两个已知告警（可忽略）

| 告警 | 原因 |
| --- | --- |
| `failed to drop privileges (kernel may not support required prctl features), running as root` | 3.18 老内核缺 ZeroTier 用来降权的 `prctl` 特性，守护进程只能以 root 跑。它只应监听 9993/UDP + 建 TUN，风险面小；但要清楚这是「网络守护进程在 root」 |
| `zerotier-cli: authtoken.secret not found or readable … (try again as root)` | `authtoken.secret` 是 600 root，普通用户 `yahoo`/`yuan` 不能读。查状态请从 Android 侧 `su` 进 chroot 执行 |

---

## 3. OpenCode 2（arm64）

### 3.1 为什么用二进制而不是 npm 装

`@opencode/cli@2.2.5` 的 arm64 平台包是**编译好的单文件二进制**（Bun 打包，248 MB），
直接拿 `@opencode/cli-linux-arm64` 的 tarball 解出来即可，**不需要在手机装 Node 24**：

```sh
# PC 上下载（npmmirror 国内快）
# https://registry.npmmirror.com/@opencode/cli-linux-arm64/-/cli-linux-arm64-2.2.5.tgz
adb push oc.tgz /data/local/tmp/oc.tgz
adb shell 'su -c "cp /data/local/tmp/oc.tgz /data/debian/tmp/ && \
  LD_PRELOAD= /system/bin/chroot /data/debian /usr/bin/env -i PATH=/usr/bin:/bin \
  /bin/sh -c \"mkdir -p /tmp/ocpkg && tar -xzf /tmp/oc.tgz -C /tmp/ocpkg && \
  install -m 755 /tmp/ocpkg/package/bin/opencode /usr/local/bin/opencode && \
  rm -rf /tmp/ocpkg /tmp/oc.tgz\""'
```

验证：`opencode --version` → `2.2.5`。二进制依赖 glibc ≥ 2.28（bookworm 是 2.36），内核 3.18 不影响。

### 3.2 配置移植（本机 → 手机）

复制 `~/.config/opencode` 到 `/home/yuan/.config/opencode`，只改三处：

| 改动 | 原因 |
| --- | --- |
| `"shell": "pwsh"` → `"bash"` | 手机没有 PowerShell |
| `plugins` 里的 `C:/Users/yuan/.config/opencode/plugins/yzopencode` → `/home/yuan/.config/opencode/plugins/yzopencode` | Windows 绝对路径在 Linux 不存在 |
| `mcp.servers.codegraph.disabled = true` | codegraph 没有 arm64 二进制（PC 上是 x64 npm 包） |

**没有复制**：`auth.json`、`provider.lm.options.apiKey`（手机端要登录就在手机上 `opencode auth login`）。
**后来按用户要求补了** `service.json`（只有 web 口令，与 PC 一致，600 权限、不入库），见 4.3。
`context7` / `websearch` 两个远程 MCP 不需要凭据，已实测 `mcp connected`（各 2 tools）。

### 3.3 本地插件必须带 `node_modules`

第一次只拷了 `plugins/yzopencode/index.js` + `tui.js`，结果是：

```
opencode auth list → "Location plugins did not finish activating"（约 13 s 后放弃）
```

因为这个插件是**外部依赖式**打包（`import { Plugin } from "@opencode/plugin/effect"`、`effect`、`zod` …），
没有 `node_modules` 时模块解析卡住、激活永远不完成。补上 PC 的同版本依赖后正常：

```sh
tar -czf oc-nm.tgz -C ~/.config/opencode --exclude node_modules/.bin node_modules package.json
# 解到 /home/yuan/.config/opencode → 64 MB
```

> `msgpackr-extract` 的 native 包只有 win32 版，Linux 上缺失会在 `try/catch` 里回退到纯 JS，不影响功能。

### 3.4 验证

```sh
opencode --version                     # 2.2.5
opencode run --model opencode/deepseek-v4.1-flash-free "reply with exactly: CHROOT_OK"
# → CHROOT_OK（首次 23 s，含插件激活 + MCP 连接）
```

插件确实生效的旁证：`~/.config/opencode/auto-quota-recover.log`、`fetch-diag.log` 被创建（这正是 `yzopencode` 干的事）。

> `opencode auth list` 这类**短命令**仍可能打印 `Location plugins did not finish activating`：
> CLI 只等约 5–13 s，而两个插件 + 两个 MCP 在 4 核 A53 上启动要更久。**不影响 `run`/TUI**，属噪声。

---

## 4. OpenCode web 服务（`40-opencode-web.sh`）

### 4.1 为什么要用 `serve` 而不是 `service start`

chroot 里没有 systemd，`opencode service start` 只会在 `127.0.0.1` 上起本地服务；
要对局域网/ZeroTier 提供服务，直接跑 **与 PC 完全同一条命令行**：

```sh
opencode serve --hostname 0.0.0.0 --port 4300 --service
```

### 4.2 ★ 必须 `setsid`，否则进程活不过调用者

第一次用 `… opencode serve … &` 放在 `adb shell` 里，日志已经打印
`server listening on http://0.0.0.0:4300`，几秒后进程消失、端口消失。
原因：`serve` 是前台进程，没有脱离调用者的会话/进程组，调用者退出时被一起收掉。

```sh
LD_PRELOAD= /system/bin/chroot /data/debian /usr/bin/env -i \
  PATH=/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin \
  HOME=/home/yuan USER=yuan LOGNAME=yuan TMPDIR=/tmp LANG=C.UTF-8 \
  /usr/bin/setsid /usr/bin/setpriv --reuid=2000 --regid=2000 --groups=1015,1023,3003,3004 \
  /usr/local/bin/opencode serve --hostname 0.0.0.0 --port 4300 --service \
  >> /data/local/tmp/server.log 2>&1 < /dev/null &
```

启动后 `ps` 里能看到 `ppid=1`、`user=shell`(uid 2000)，这才是「真常驻」。

> `setpriv` 保留 `3003/3004` 组是必须的：内核 `CONFIG_ANDROID_PARANOID_NETWORK` 下缺 `aid_inet`
> 连 `socket(AF_INET)` 都会被拒（见 `docs/14` 坑 11）。

### 4.3 口令（与 PC 一致，但不入库）

| 项 | 值 |
| --- | --- |
| 文件 | `/home/yuan/.config/opencode/service.json`（600，属主 2000） |
| 内容 | `{"password": "…"}`，**与 PC 的 `service.json` 同一口令** |
| 认证方式 | HTTP Basic，`WWW-Authenticate: Basic realm="Secure Area"` |
| 用户名 | 固定 **`opencode`**（密码来自 `service.json`） |
| 免认证路径 | `/health`、`/global/health`；`/api/*` 其余都要认证 |

```sh
curl -s -o /dev/null -w '%{http_code}\n' http://192.168.2.205:4300/api/config                    # 401
curl -s -o /dev/null -w '%{http_code}\n' -u 'opencode:<口令>' http://192.168.2.205:4300/api/config # 200
```

浏览器打开 `http://192.168.2.205:4300/`（或 `http://192.168.193.5:4300/`）时弹的就是这个 Basic 登录框。

### 4.4 实测

```
LAN  4300 web      200  0.219 s      LAN  4300 api(ok)  200  0.032 s
ZT   4300 web      200  0.089 s      ZT   4300 api(ok)  200
LAN  8080 nginx    200               ZT   8080 nginx    200
```

> 单个 `serve` 常驻 RSS 从 110 MB 涨到 350 MB+（插件 + MCP + 会话缓存）。
> 手机上**只允许一个实例**：脚本先查端口、再查 `pgrep -f "opencode serve …"`，两者都幂等。

---

## 5. 开机自启脚本

### 5.1 `30-zerotier.sh`

```sh
R=/data/debian
mkdir -p /dev/net; [ -e /dev/net/tun ] || ln -s /dev/tun /dev/net/tun   # tmpfs，每次开机重建
# 等 10-server.sh 挂好 /proc
while [ ! -e "$R/proc/1" ]; do sleep 1; done
# 等 wlan0 拿到 IPv4（main 表里没有 default，不能等 default 路由）
ip -4 addr show wlan0 | grep -q 'inet ' && …
# 幂等：9993 已在听就不重复起
LD_PRELOAD= /system/bin/chroot "$R" /usr/bin/env -i PATH=… /usr/sbin/zerotier-one -d >> "$LOG" 2>&1
# 拉起策略路由守护（独立进程，不再用子壳；见 2.5.1）
setsid /system/bin/sh /data/local/tmp/31-zerotier-rule.sh >/dev/null 2>&1 &
```

### 5.2 `40-opencode-web.sh`

见 4.2：等 `/proc` → 端口/进程幂等检查 → `setsid + setpriv` 起 `opencode serve` → 写 pid 文件。

### 5.3 实测开机日志

```
[2026-11-24 12:18:14] sshd start rc=0
[2026-11-24 12:18:14] nginx: start rc=0
[2026-11-24 12:18:14] zerotier: start rc=0
[2026-11-24 12:18:14] zerotier: policy rule added (cached): to 192.168.193.0/24 lookup main
[2026-11-24 12:18:16] zerotier: diag: route=[… 192.168.193.0/24 dev ztyqb623ap …]
[2026-11-24 12:18:14] opencode: started pid=1322 (uid 2000, 0.0.0.0:4300)
server listening on http://0.0.0.0:4300
```

2026-11-29 重启（守护进程版）：

```
[2026-11-29 23:17:34] === boot: start ===
[2026-11-29 23:17:35] sshd start rc=0
[2026-11-29 23:17:35] nginx: start rc=0
[2026-11-29 23:19:36] zerotier: start rc=0
[2026-11-29 23:19:36] zerotier: policy-rule daemon requested (setsid, log=/data/local/tmp/zt-watch.log)
# zt-watch.log
[2026-11-29 23:19:36] start pid=3750 subnet=[192.168.193.0/24]
[2026-11-29 23:19:36] rule added: to 192.168.193.0/24 lookup main priority 21000
```

2026-11-29 23:58 重启（修复 pid 复用 + 同步兜底后）：

```
[2026-11-29 23:58:13] zerotier: start rc=0
[2026-11-29 23:58:13] zerotier: policy rule added (cached, sync): to 192.168.193.0/24 lookup main
[2026-11-29 23:58:13] zerotier: policy-rule daemon requested (setsid, log=/data/local/tmp/zt-watch.log)
# zt-watch.log
[2026-11-29 23:58:13] start pid=3783 subnet=[192.168.193.0/24]
[2026-11-29 23:58:43] rule added: to 192.168.193.0/24 lookup main priority 21000
# 23:58:43 是 zt 接口 UP 后 netd 重建规则链、守护补回；boot_completed 28.3 s
```

### 5.4 三个部署/验证的坑

| 坑 | 现象 | 处理 |
| --- | --- | --- |
| 手动 `adb shell su -c 'setsid … &'` 起的守护会死 | 日志里 `start` 后没有任何后续，`/proc/<pid>` 消失，规则还在所以当场看不出来；adb 会话一断，su 会话里的进程被一起收走 | 守护只信**开机路径**（`service.d` → init 上下文，`PPid=1`）；手动部署后必须 `adb reboot` 验证，别在 adb 会话里“看着它跑起来了”就下结论 |
| pid 复用导致守护“误判已在运行” | 重启后 `zt-rule.pid` 里的旧 pid 被别的系统进程占走，`[ -d /proc/$pid ]` 为真 → 脚本直接 `exit 0`，`ip rule` 里没有 21000，ZT 全断 | 单实例判断必须核对 `/proc/<pid>/cmdline` 是否含 `31-zerotier-rule`（脚本已改）；兜底是 `30-zerotier.sh` 先用缓存子网同步加一条 |
| 重启卡在 dex2oat（OOM 死循环） | `sys.boot_completed` 长时间为 0、bootanimation 一直转；logcat `dex2oat … Failed to allocate … 0% free, 511MB/512MB`，`-Xmx512m` + 8 线程编译 394 MB 的 QQ，6 分钟没完；system_server 被拖住 → 看门狗重启 → 循环 | `kill -9` 只是止血（没产出 oat，下次开机继续重编）。正解是**预生成一份 interpret-only 的 oat**：`dex2oat --dex-file=<apk> --dex-location=<apk> --oat-file=<oat> --instruction-set=arm64 --runtime-arg -Xmx1024m -j4 --compiler-filter=interpret-only`（Android 6 没有 `verify` 这个过滤器值；`--zip-file`/`--zip-fd` 传 fd 不被继承，用 `--dex-file`）。生成后 `chown system:install`，重启 28 s 完成、无 dex2oat 残留 |

### 5.5 大 APK 预编译防护（`32-predexopt.sh` / `35-predexopt.sh`）

**为什么需要**：本 ROM 装完大 App **不落 oat**（实测 `pm install` 成功后 `oat/arm64/` 仍为空）。
PMS 下次开机会同步补编译，默认 `speed` 过滤器 + `-Xmx512m` + 8 线程；QQ（394 MB）直接
GC 空转，把 `boot_completed` 拖住，system_server 被看门狗杀掉 → 重启 → 再卡。

| 脚本 | 作用 |
| --- | --- |
| `32-predexopt.sh` | 工具：给指定包/全部大包预生成 oat（默认 `interpret-only`，可 `--filter speed --backend Quick`）；`--list` 只看不编；`--daemon` 常驻轮询 |
| `35-predexopt.sh` | service.d 包装：`setsid` 起 `32 --daemon 900`（开机先扫一次，之后每 15 分钟） |

```sh
# 单个包（已有效则跳过；--force 强制重编）
sh /data/local/tmp/32-predexopt.sh --pkg com.tencent.mobileqq
# 看哪些大包缺 oat（默认 >=80MB）
sh /data/local/tmp/32-predexopt.sh --list --min-mb 80
# 全量补一遍
sh /data/local/tmp/32-predexopt.sh --scan --min-mb 80
# 用 speed 过滤器重编（更安全的做法见下）
sh /data/local/tmp/32-predexopt.sh --pkg com.tencent.mm --force --filter speed --backend Quick
```

判据很简单：**PMS 只要看到 oat 合法（存在、非空、比 APK 新）就不会开机重编**。
`interpret-only` 只校验不生成机器码，内存最省，是兜底；`speed` 会真正 AOT 编译。

**过滤器怎么选**：`interpret-only` 的代价是 App 全程解释执行，而 ART 6.0.1 解释器的
`DoCall` 里有个无锁的 `string_init_map`（`runtime/interpreter/interpreter_common.cc:664`，
`Runtime::GetStringInitMap()` 直接返回可变引用），多线程同时首次执行同一方法的
`new String(...)` 会并发改红黑树 → `SIGSEGV`（实测 QQ:MSF 崩在
`__tree_balance_after_insert` ← `SafeMap::Overwrite` ← `DoCall`，tombstone_07）。
`speed` 在编译期就把 `String.<init>` 换成 `StringFactory`，编译后的代码不进这段，
所以能用 `speed` 就别用 `interpret-only`。

实测（本机 3.68 GB RAM）：

| 包 | APK | 结果 | 耗时 |
| --- | --- | --- | --- |
| `com.tencent.mm` | 271,283,248 B | `--filter speed --backend Quick` 成功，oat 609,436,328 B | ~4 min |
| `com.tencent.mobileqq` | 394,238,266 B | `speed`/`space`/`Quick`、`-Xmx1024m`/`2048m` **全部失败**（`std::bad_alloc` / `SIGSEGV`），保留 `interpret-only` 425,788,072 B | — |

QQ 编不动是这个 ROM 的 ART 6.0.1 的限制（包太大），不是参数问题：四次尝试分别跑 6~8 分钟后
在 dex2oat 内部崩掉，`dmesg` 里没有 LMK 记录（不是系统 OOM）。所以 QQ 只能解释执行，
`MSF` 那个竞争崩溃仍有极低概率复发（崩了进程会自动重启，无数据损失）。

重启验收（speed 的微信 + interpret-only 的 QQ 同时生效）：

```
BOOT_COMPLETED 27.9 s / 32 s   dex2oat 残留 0
oat mtime 开机后不变            → PMS 认可，没有重编
tombstones 无新增               → 连续两次开机 MSF 都没崩
```

坑（都踩过）：

| 坑 | 处理 |
| --- | --- |
| 只能救「下次开机」 | 装完大包**立刻重启**这次仍会卡；先手工 `--pkg <包名>` 再重启 |
| split APK | `pm path` 多行 → 跳过（一份 oat 覆盖不了多个 apk），交给系统 |
| `/system/app` 的系统包 | oat 在 `/data/dalvik-cache`，magisk 域写不进（SELinux）→ 脚本只处理 `/data/app` |
| oat 目录里 `rm`/`chmod` 被 SELinux 拦 | 覆盖用 `cat tmp > oat`（保持 inode 与 `dalvikcache_data_file` 上下文），不要 `rm`；`chown system:install` 是放行的 |
| service.d 新脚本必须 755 | `chmod` 在 `/data/adb` 被拦；先在 `/data/local/tmp` `chmod 755`，再 `cp` 过去（`cp` 会保留源权限，644 的脚本**不会**被执行） |
| **先截断线上 oat 再编** | dex2oat 编大包 RSS 会到 1.5 GB+，被 `lowmemorykiller` 杀掉后留下 **0 字节 oat** → PMS 认为无效 → 下次开机用 speed+512m+8 线程重编 → 又回 OOM 循环。脚本已改成**编到 `/data/local/tmp` 临时文件，成功才 `cat` 覆盖**，并在编译期间把 `oom_score_adj` 设成 `-1000` |
| **Magisk `su` 退出会收掉后台子进程** | `setsid … &` / `nohup … &` 都活不过 `su` 会话（实测 tick 脚本 0 行输出），所以长任务只能在**存活的前台 adb shell** 里跑；要真脱离只能走 `service.d` 开机路径 |
| 编译前不腾内存 | 微信/QQ 常驻时 `MemAvailable` 只剩 ~300 MB，dex2oat 必被 LMK 杀；先 `am force-stop` 大 App，`MemAvailable` 回到 2.4 GB 再编 |

### 5.6 opencode 的内存刹车：V8 堆上限 + 每日重启（`41-opencode-daily-restart.sh`）

> 采集：`evidence/2026-12-01-opencode-heap-restart.txt`

**问题**：`serve` 是长驻 Node 进程，V8 老生代默认不设限，会话/模板缓存只增不减——实测 12 h 从 350 MB 涨到 387 MB，历史峰值 `VmHWM` 到过 555 MB。chroot 本身就占 532 MB（§ 内存评估），opencode 又是其中最大一户，在 3.68 GB 的机器上没有余量给它无限涨。

**两处改动**：

| 位置 | 改动 | 作用 |
| --- | --- | --- |
| `40-opencode-web.sh` | `NODE_OPTIONS=--max-old-space-size=384` | 老生代封顶 384 MB；超了先 GC，GC 不回来就 OOM 退出（好过拖着整机进 LMK） |
| `41-opencode-daily-restart.sh` | service.d 守护，每天 05:00 后重启一次 | 清掉碎片、mmap、会话缓存，RSS 回到 110–120 MB（冷启）/ 300 MB 左右（多会话） |

384 这个数的依据：384 MB 老生代 + 年轻代/external ≈ RSS 300–350 MB，给 system_server 和前台 App 留出 200 MB+ 缓冲（LMK 后台阈值 315 MB），不至于因为一个 opencode 把微信/QQ 挤进回收。

**调度为什么不是「05:00–05:04 窗口」**：夜间设备会进 doze，`sleep` 在深睡里被挂起，05:00 的轮询可能到 07:xx 才跑，固定 5 分钟窗口会整天漏掉。现在改成：

```
当天第一次轮询到 hour >= 5 且 flag != 今天 → 重启，并写 flag
```

深睡醒来晚几个小时只会晚点重启，不会漏；一天最多一次。守护启动时**先写 flag=今天**（此时进程刚被 40 拉起，没必要再重启一次），所以部署当天不触发，第二天 05:00 起生效。

**验证（2026-12-01 19:53 重启后）**：

```
41:    pid=925  PPid=1   "chroot ready, today marked done, waiting for >= 5:00"
serve: pid=1277 NODE_OPTIONS=--max-old-space-size=384  VmRSS 114 MB
4300:  LISTEN 0.0.0.0 / HTTP 200（冷启动首请求 1.6 s）
MemAvailable 2.0 GB（开机 70 s）
```

调度路径用**离线模拟**验（4399 端口假进程，不碰生产 4300）：冷启动拉起 ✅；同一天第二轮不重复重启 ✅；删 flag 模拟跨天后 `stopped: 13531` → `restart done pid=13673` ✅。脚本里 `PORT/RUN_HOUR/LOG/FLAG/START/PATTERN/CHROOT_PROC/SLEEP_FAST/SLEEP_SLOW` 都可用环境变量覆盖，就是为了这种测试。

| 坑 | 处理 |
| --- | --- |
| 只验证「开机起来了」，没验到点行为 | 到点重启靠模拟：换端口 + 假 START + `SLEEP_FAST=2`，10 秒内能跑完三条路径 |
| 手动在 `adb shell su` 里起守护 | 会话一断就被收掉（同 §5.5），必须走 service.d + `adb reboot`；`PPid=1` 才算真常驻 |
| `pgrep` 匹配不到 | 真实 cmdline 是 `/usr/local/bin/opencode serve --hostname 0.0.0.0 --port 4300 --service`，pattern 用子串即可，但**端口必须一致**，改端口要同步改 pattern |
| 重启时进程不响应 TERM | 等 30 s 后 `kill -KILL`；再调 40 拉起，40 自己会等 pid（最多 120 s） |
| 部署完想当天立刻生效 | 守护 seed 了当天不会动手；直接手工 `kill` serve 也不会自动拉起（40 只在开机/41 调用时执行），等第二天 05:00 或手动 `sh 40-opencode-web.sh` |


---

## 6. 边界与提醒

| 项 | 说明 |
| --- | --- |
| 内存 | 整机 3.68 GB；opencode `serve` 常驻 110→350 MB 且随会话增长，已用 `--max-old-space-size=384` 封顶 + `41` 每日 05:00 重启；模型请求是远端，本地不做推理 |
| 磁盘 | opencode 二进制 248 MB + `node_modules` 64 MB + ZeroTier ~20 MB，`/data` 仍余 50 GB+ |
| Basic 认证是明文 | HTTP 上密码可被同网段抓包；ZeroTier 通道本身加密。**不要**在路由器上把 4300 映射到公网 |
| 不要在路由器上映射 2222 | 远程走 ZeroTier；ZeroTier 的 `zt` 接口属于加密虚拟网，不暴露公网端口 |
| 手机端登录 provider | `opencode auth login`（凭据只落手机）；或用本地/局域网 provider（`lm` 指向 `192.168.2.214:1234`） |
| `ninfer` provider | 配置里 `127.0.0.1:8080` 是 PC 的本地模型服务，在手机上指向的是 nginx，需要时改成 PC 的局域网 IP |
| 老内核降权告警 | ZeroTier 以 root 运行（见 2.6），这是这台机器无法规避的 |
