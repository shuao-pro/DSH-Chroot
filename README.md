# DSH Chroot

> 把 **DeepSeek Harness (DSH)** 装进 Android 的 root 模块 —— **真 chroot，不是 proot**。

**状态：真机上长期可用（1.0.7.2）** —— 有 Release 附件，`dsh web` 在 chroot 里起来并返回 200；
端口固定后**重启也不用再找 token**（cookie 管 30 天），并配了两件保险：
后台保活（[deploy/keepalive.sh](deploy/keepalive.sh)）与紧急停止模块（[panic/](panic/README.md)）。

| 已验证 | 值 |
|---|---|
| 容器 | Ubuntu **24.04.3 LTS (noble)**，干净体积 105 MB |
| 运行时 | Node **24.21.0** + pnpm **11.28.5**（payload 两层：60.43 MiB / 153.7 MiB） |
| DSH | **0.2.1-rc.4**（烘焙台账 `seq=2`）；`dsh web` 监听 `127.0.0.1:41055`（1.0.7.2 起端口由 `web-port` 钉死，不再是随机） |
| 端到端 | 无 token **401**；带 token **200 / 37,971 B / `<title>DeepSeek Harness</title>`** |
| 重启后 | 端口不变、签名密钥持久（`DSH_HOME` 的 credential record）⇒ 换过一次 cookie 即可直接开书签，**30 天免 token** |
| 自诊断 | `dsh-ctl diag` 六项证据全 ✓（`rc=0`） |

> 表格里的容器与 payload 数字来自一加 12 / Android 16 的实测；固定端口与保活/急停则是在
> Redmi K70 Pro（Android 16 / HyperOS 3，KernelSU LKM）上跑通的。换机型没有验证过。

---

## 这是什么

在手机上给 DSH 一套**真的 Linux 用户态**：Ubuntu 24.04 (glibc) + Node 24 + pnpm，跑在 root 模块托管的 chroot 里。
外面套一层"壳"，负责**版本闸门 + 生命周期 + 端口发现 + 受控的局域网访问 + 文件通道**。

设计原则只有一条：**只依赖窄接口，让下面每一层都可替换** —— DSH 换版本、容器运行时换实现、内核被 OTA 覆盖回退，壳都不用重写。

## 这**不是**什么（读之前先对齐预期）

| 看着像 | 实际是 | 原因 |
|---|---|---|
| 又一个 proot / Termux 方案 | **真 chroot，需要 root** | 不用 ptrace 拦系统调用，DSH 直接跑在真实 syscall 上 |
| 一个沙箱 / 安全边界 | ⛔ **不是隔离** | chroot 与宿主共享内核；容器里的服务就是宿主的 `127.0.0.1:PORT`。见 [威胁模型](docs/threat-model.md) §5「不设防声明」 |
| Docker / LXC | 没有命名空间隔离 | 只有 chroot + bind 挂载，没有 PID / net / mount namespace |

## 和同类项目的区别

安卓上的 DSH 方案（DSHA、deepseek-harness-mobile、Luwi、LittleWhale、dsh-pocket ……）**全部免 root**：proot、Termux 快照、或 WebView + 内置运行时。

**本项目是唯一要求 root 的那一类。** 只有 root 才拿得到真 chroot、开机自启、system 级挂载：

- 收益：没有 ptrace 开销、没有 proot 的兼容性坑、可以随开机自启
- 代价：必须刷 root，且**它不是安全边界**

## 要求

| 项 | 值 |
|---|---|
| 设备 | 一加 12（PJD110）/ Android 16（实测环境）；其他 arm64 + Android 14+ **未验证** |
| Root | KernelSU 系（本项目在 ReSukiSU/BakaSU LKM 上验证）或 Magisk |
| 容器运行时 | [chroot-distro](https://github.com/Magisk-Modules-Alt-Repo/chroot-distro) 模块 |
| 空间 | 约 2 GB（Ubuntu rootfs + Node + DSH 基线） |

## 安装

Release 上挂两种附件，**按你手里有没有 payload 选**（细节见 [docs/release.md](docs/release.md)）：

| 附件 | 大小 | 适合 |
|---|---|---|
| `dsh-deploy-<version>.zip` | ~243 MB | 想一次装到底、全程离线：模块 + rootfs + 两层 payload + 一键 `deploy/install.sh` |
| `DSH-Chroot-<version>.zip` | ~55 KB | 只想刷模块，payload 自己投（下面第 3 步） |

模块包这条路是**四步**（第 3 步不做，前两步等于白装）：

1. 从 [Releases](../../releases) 下 `DSH-Chroot-<version>.zip`，或自己打：`python3 tools/build-module.py`
   （二进制不进 git，流程见 [docs/release.md](docs/release.md)）
2. 在 Root 管理器里刷入 → 重启
3. **投递 payload**：把 `node-24.21.0.tar.gz`、`node.json`、`dsh-0.2.1-rc.4.tar.gz`、`dsh.json`
   这四个文件放进 `/data/local/dsh/inbox/`，然后跑 `dsh-ctl bootstrap --offline`
4. `dsh-ctl start` —— 端口与 token 写在 `run/dsh.json`（0600，token 不进日志）

payload 不进 Release（压缩后 214 MiB）。来源只有两个：自己烘（[docs/payload.md](docs/payload.md)）
或从别处拷这四个文件。**哈希要与 `manifest.json` 的 `layers` 对得上**——目前运行时还没强制校验
（`guards.verify_layer_hashes` 未接线），但真值与实物不符就是隐患，别把它当"反正能用"。

卡住了先跑一条命令，别猜是哪一层：

```sh
dsh-ctl diag        # 0=没发现已知问题 / 1=命中（给错误码 + 自证命令 + 一个结论） / 2=缺报错表
```

`dsh-ctl` 的动词：`boot` · `start` · `stop` · `restart` · `status` · `bootstrap [--offline]` ·
`install <file>` · `logs [--tail N]` · `diag` · `help`（`repair` / `rebuild` / `upgrade` / `purge` 尚未实现，会明确报错）。

## 让它长期活着（1.0.7.x）

三个坑、三个对策，都是真机上踩出来的，不是预想：

| 现象 | 根因 | 对策 |
|---|---|---|
| 刷完 / 重启后 `dsh web` 好像起来了，其实什么都没干 | `DSH_RUNTIME` 默认值曾是 `fake`（只 `setsid sleep 600`，不写 `run/dsh.json`） | 1.0.6.2 起默认 `real` |
| 跑几十分钟静默死掉，`dsh.log` 只有一行 | 启动行读的是 **fifo**，reader 先退出 → node 再写 stdout 撞 **EPIPE** → 无声退出 | 1.0.6.2 起改普通文件轮询，fifo 整个删掉 |
| 每次重启都 401，token 怎么抄都不对 | token 只在进程内存里（`randomBytes(32)`，不落盘、不进 environ）；`run/dsh.json` 的 `url` 字段**不含** token；而 `--port 0` 让端口每次随机 ⇒ cookie 的 authority 对不上 | 1.0.7.2 起端口读 `$DSH_ROOT/web-port`（缺省 `41055`），不再随机 |

### 免 token 是怎么成立的

不是"把 token 存起来"（那等于把凭证落盘），而是让 cookie 一直有效：

- cookie 名 = `dsh-auth-<sha256(authority)>`，`authority = 127.0.0.1:<port>`；
- 签名密钥是 `DSH_HOME` 里的**持久 credential record**，跨进程、跨重启不变；
- `cookieMaxAgeDays` 默认 **30 天**。

所以 **端口固定 + 换过一次 cookie ⇒ 之后（含重启后）直接开 `http://127.0.0.1:41055/`**。
30 天到期只过期"门票"、不过期密钥，跑一次 `deploy/login.sh` 再换一张，地址和书签都不用动。
换 `localhost:41055` 会失效 —— 对服务端来说那是另一个 authority。

端口配置就是一个文件，一行纯数字：

```sh
su -c 'cat /data/local/dsh/web-port'     # 41055
```

开机时端口若被别的程序占用，`service.sh` 会退回随机端口并在 `log/service.log` 写「cookie 会失效」；
那时改这个文件里的数字即可，不用动代码。

### 运维脚本（deploy/）

四个脚本，都是"拿完整路径执行一次"的形态，不用安装：

| 脚本 | 干什么 |
|---|---|
| [deploy/check.sh](deploy/check.sh) | 只读体检：`run/dsh.json` / 进程 / 监听 / `curl` 跟随 303 后的**真实** http 码 / 日志尾巴，最后打印**带 token** 的地址 |
| [deploy/login.sh](deploy/login.sh) | cookie 过期或换了浏览器时重新换票；先校验 json 里的 pid 还活着（否则拿的是上一次进程的死 token），死了自动重启 |
| [deploy/relaunch.sh](deploy/relaunch.sh) | 用固定端口重启 `dsh web`，抓住它自己打印的 URL 交给浏览器；**刻意不调 `dsh-ctl stop`**，那个会卸 bind 挂载 |
| [deploy/keepalive.sh](deploy/keepalive.sh) | 保活：`oom_score_adj=-1000` 抗 LMK + 每 30s 巡检、死了拉起（间隔节流 + 连败冷却） |

```sh
su -c 'sh /path/to/deploy/check.sh'
```

保活要开机自启，复制到 `/data/adb/service.d/` 即可（普通文件，模块升级不会覆盖它）。
它有一条硬约束：**见到 `$DSH_ROOT/PANIC.lock` 绝不拉起** —— 否则急停按下去 30 秒内 agent 就被拉回来了。
所以手动停 dsh 之前先 `keepalive.sh pause`，否则你会以为"停不掉"。

## 紧急停止（panic/）

agent 在容器里以 root 跑，和你在**同一信任域**：它能杀进程、能删文件，所以"点按钮式停止"不成立。
[panic/](panic/README.md) 是另一个独立模块（自己的 `module.prop` 与 `versionCode`，可单独刷、单独卸），
补的是 **控制台打不开时仍然能制止** 这个缺口：

- 三条触发通道，任意一条即可：放一个空文件 `/sdcard/DSH-PANIC`（文件管理器就能做，不需要 root）、
  `nc <手机IP> 4711`、`su -c '/data/local/dsh/panic-ctl fire'`
- 拉闸动作：TERM 全部 DSH 进程 → 3 秒后 KILL → 卸容器挂载 → 清运行态 → 写熔断锁
- 熔断锁存在期间 `service.sh` 不启动、保活不拉起 —— 否则急停会被自动恢复抵消
- 停止逻辑常驻内存（mksh 启动时已解析完函数），删脚本杀不死已加载的代码

刷入**不自启**，要显式武装：`su -c '/data/local/dsh/panic-ctl'` 输 `y`，或在管理器 WebUI 里点按钮
（武装过后重启会自动恢复；`stop` 撤防会删掉标记，语义是"彻底关掉"）。

打包：`python3 tools/build-panic.py`（确定性；版本号只从 `panic/module.prop` 读）。

## 模块身份

| 字段 | 值 |
|---|---|
| `id` | `Zodiac-Quill-Saga` |
| `name` | `DSH Chroot` |
| `version` | `1.0.7.2`（第 4 位 = 烘焙台账序号，`2` = 第 2 次烘焙 = DSH `0.2.1-rc.4`；见 [versioning §2](docs/versioning.md)） |

为什么 id 与仓库名不一样 → [docs/versioning.md §8](docs/versioning.md)（"越少人看见的字段，越可以讲风格"）。

## 文档

| 文档 | 内容 |
|---|---|
| [docs/guide.md](docs/guide.md) | **内部项目指引**：进度 / 决定速查 / 待办（想快速看懂全貌从这里进） |
| [docs/research.md](docs/research.md) | 架构与路线研究：目标、盘点、路线比较、端口与通信 |
| [docs/decisions.md](docs/decisions.md) | **ADR-001 ~ ADR-030**：30 条独立决策 + 代价 + 重审触发 |
| [docs/errors.md](docs/errors.md) | **报错与定位**：错误码分层 + 每条绑一条探针 + 组合签名（脚本生成，不手改） |
| [docs/threat-model.md](docs/threat-model.md) | 威胁模型，含 §5「不设防声明」 |
| [docs/baseline.md](docs/baseline.md) | 基线定义：Ubuntu 24.04 / Node 24 / pnpm 11.x / DSH 基线 |
| [docs/versioning.md](docs/versioning.md) | 版本号、`module.prop`、命名分工、semver 闸门 |
| [docs/module.md](docs/module.md) | 模块包布局（14 条目）、安装流程、为什么壳放在 `bin/` |
| [docs/payload.md](docs/payload.md) | payload 规范：两层 / 四个文件 / 确定性构建 / 五道校验链 |
| [docs/release.md](docs/release.md) | **发布规范**：源码在 git、二进制走 Release 附件；tag / 附件名 / `update.json` 三值一致 |
| [panic/README.md](panic/README.md) | **紧急停止模块**：威胁模型、三条拉闸通道、熔断与恢复、与 DSH 模块的单向依赖 |
| [deploy/README.md](deploy/README.md) | **部署与运维**：一体化包怎么装、四个运维脚本各管一段 |

## 开发

不需要任何依赖（只要 python3 与 node）：

```bash
python3 tools/check-gate.py             # 三份实现 × 一张向量表（版本比较写错是静默错误，这里不靠自觉）
python3 tools/test-versioning.py        # 版本真源契约：台账派生 / 拒绝类断言 / 漂移检测
python3 tools/gen-version.py            # 从三个真源生成 build/（发布模式；占位会直接报错）
python3 tools/build-module.py           # 打模块 zip（< 1 MB、确定性；见 docs/module.md）
python3 tools/build-panic.py            # 打急停模块 zip（版本只认 panic/module.prop）
python3 tools/gen-errors.py --check     # 报错文档与真源一致（docs/errors.md 由 spec/errors.json 生成）

dash tools/test-service.sh              # 壳的 49 条契约（退出码 / 挂载 / diag / 状态不许说谎）
dash tools/test-diag.sh                 # 报错判读 14 条（证据 → 命中码 → 组合签名）
dash tools/test-dsh-ctl.sh              # 公开入口 11 条（参数校验 / 审计 / 透传）
dash tools/test-sdk-protocol.sh         # sdk profile 的 stdio JSON-RPC 握手（假 dsh 驱动，不联网）
python3 tools/build-module.py --selftest # 打包 24 条（布局 / 权限 / 安装模拟 / 确定性）
```

需要说明的一点：版本比较是本项目**唯一写错会静默出错**的地方 —— `"0.2.1-rc.1" < "0.2.0-rc.2"` 在字典序上成立，
语义上恰好相反。所以它有三份实现（Python / POSIX sh / Node）、一张共同的向量表，改规则必须三处一起过。

`panic/` 刻意**不进** DSH 的版本真源（`tools/version.env` / `bake-ledger.json` 都不管它）：
它是能单独刷的模块，跟着 DSH 的台中序号走会逼出"急停修个 bug 也要重烘 payload"这种荒唐事。
它的版本只有一处：`panic/module.prop`。

## 许可

[MIT](LICENSE) © 2026 SunsetRNE

