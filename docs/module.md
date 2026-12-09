# 模块包规范（引导器包）

> 模块 zip **只装引导器**（[ADR-024](./decisions.md)）：壳 + manifest + 安装钩子，**< 1 MB**。
> payload（Node 层 + DSH 层，~1 GB）永远不进 zip，首启由 `service.sh bootstrap` 负责（[payload.md](./payload.md)）。

---

## 1. 包内布局

| 包内路径 | 作用 | 权限 |
|---|---|---|
| `module.prop` | 模块身份（生成物） | 644 |
| `manifest.json` | 版本闸门数据（生成物） | 644 |
| `service.sh` | **开机钩子**（3 行）：转交 `/data/local/dsh/service.sh boot` | 755 |
| `customize.sh` | 管理器安装钩子（被安装器 source，安装逻辑全在这里） | 755 |
| `uninstall.sh` | 卸载钩子（ADR-017） | 755 |
| `META-INF/com/google/android/update-binary` | 恢复模式安装入口（管理器不走这里） | 755 |
| `META-INF/com/google/android/updater-script` | 标准占位 | 644 |
| `bin/service.sh` | 壳的唯一执行者（ADR-013），安装时落到 `DSH_ROOT` | 755 |
| `bin/dsh-ctl` | 唯一公开入口（ADR-019） | 755 |
| `bin/chroot-distro` | 内置的 chroot-distro 引擎（GPLv3，原样，见 vendor/） | 755 |
| `lib/semver-gate.sh` | 版本闸门的 POSIX sh 实现 | 644 |
| `lib/errors.sh` | **报错表**（由 `spec/errors.json` 生成，`dsh-ctl diag` 判读用） | 644 |
| `licenses/chroot-distro/LICENSE` | GPLv3 全文（内置组件合规） | 644 |
| `licenses/chroot-distro/SOURCE.json` | 版本 / 来源 / sha256 | 644 |

**为什么壳放在 `bin/` 而不是包根**：模块根目录会被管理器整体替换（更新），而 `/data/local/dsh/`
是跨版本的运行域（state 在里面）。包根只留"安装期/开机期"的钩子，运行期文件由 `install.sh` 落盘。

## 2. 安装流程（管理器）

KernelSU / Magisk 的安装器实际做的事：

1. 解包到 `modules_update/<id>/`（**不是** `modules/`）；
2. 校验 `module.prop`（id / version / versionCode）；
3. 如果存在 `customize.sh` → **source** 它（此时 `MODPATH` 已指向解包目录）；
4. 重启后接管：`modules_update/<id>` → `modules/<id>`。

所以我们的分工是：

```
customize.sh（被安装器 source）
   ├─ 补可执行位：模块根 service.sh / uninstall.sh（安装器解包后统一设 0644）
   ├─ 拒绝降级（ADR-018：versionCode 严格小于已装 → abort）
   ├─ 复制 bin/service.sh · bin/dsh-ctl · bin/chroot-distro · lib/{semver-gate,errors}.sh · manifest.json → DSH_ROOT
   ├─ 复制 licenses/chroot-distro/{LICENSE,SOURCE.json} → DSH_ROOT/licenses/
   ├─ chmod 0755 / 0644
   └─ 只建空目录 state/ base/ inbox/ run/ log（不碰已有数据，ADR-017 红线）
```

> ⛔ **包根绝不能有 `install.sh`**：Magisk / KernelSU 用「zip 里有没有 install.sh」判断 **legacy 模块**
> （KernelSU `installer.sh` 的 `is_legacy_script`）。命中后它只解压 `module.prop` / `install.sh` /
> `uninstall.sh` / `common/*`，**不会解 `bin/` 与 `lib/`** —— 安装钩子在空 `MODPATH` 里必然失败。
> 这就是第一次打包装不上的原因，记在 [pitfalls A23](./pitfalls.md)。

## 3. 开机路径

```
init → KernelSU/Magisk → /data/adb/modules/<id>/service.sh（钩子）
                              └─ exec /data/local/dsh/service.sh boot
                                   ├─ bootstrap（缺 payload → exit 30；有 payload → 解包/校验/切指针）
                                   ├─ version_gate（ADR-026：decide 判定，低于 floor 回落 baked）
                                   └─ runtime_start（real：bind 两层 → chroot 起 dsh web → 写 run/dsh.json；ADR-029）
```

> 退出码：`30` = payload 缺失/校验失败（缺件）；`60` = 运行时未就绪（容器起不来、或 dsh 没在超时内报出端口）。
> 分开的理由：`status` 与 UI 要能一眼区分「还没投递」和「投递了但起不来」—— 混成一个码就只能猜。

### 启动行的三个细节（都是真机踩出来的）

1. **`DSH_RUNTIME` 默认 `real`**（1.0.6.2 起）。`fake` 现在只在测试里显式指定 —— 它只起占位进程、
   不写 `run/dsh.json`，很容易被误当成"起来了"。
2. **启动行不用 fifo**（1.0.6.2 起）。原来靠一个后台 reader 从 fifo 捞 `dsh web: <url>`，
   读者一死，node 下一次写 stdout 就收到 SIGPIPE，静默退出且不留堆栈。现在落普通文件
   （`run/.boot.out`），轮询读到端口行后立刻删掉 —— 保住 ADR-022「token 不落盘」。
3. **端口来自 `$DSH_ROOT/web-port`**（1.0.7.2 起），一行纯数字，缺省写 `41055`。
   开机时若该端口已被占用，退回随机端口并在 `log/service.log` 记「cookie 会失效」。
   为什么必须固定见 [release.md](./release.md) 与 README「免 token 是怎么成立的」。

## 4. 卸载

| | 现在 | 目标（ADR-017） |
|---|---|---|
| 在跑的实例 | 尽力 `stop` | 同 |
| `/data/local/dsh/`（模块域） | **保留**，只打印残留 | 卸载即清空 |
| `/sdcard/Download/dsh/`（用户空间） | 不碰 | 不碰 |

**为什么现在不删**：ADR-017 决定 C 第 4 条自己写着 `uninstall.sh` 的确切执行时机**尚待确认**，
"不确定时只写标记不删数据"。删错是**不可逆**的，所以第一版宁可把残留如实打出来（`DSH_CHROOT_UNINSTALL residual=…`），
等 `dsh-ctl purge` 与时机确认后再接上。

## 5. 构建

```bash
python3 tools/gen-version.py              # 先出 build/module.prop + build/manifest.json（发布模式）
python3 tools/build-module.py             # -> build/DSH-Chroot-<version>.zip
python3 tools/build-module.py --check     # 字节级漂移检查（CI 用）
python3 tools/build-module.py --selftest  # 25 条断言
```

**确定性**：条目按名字排序 · 固定 `mtime`（1980-01-01）· 固定权限 · 不写目录条目 · 不写平台元数据
→ 同样输入永远同一个 sha256。资产名不另立真源，从 `update.json` 的 `zipUrl` 反推。

**产物不进 git**：`build/` 由 `.gitignore` 排除 —— 它是可复现的派生物，`--check` 就是拿它和源码做字节比对。
刷机与发 Release 时直接从那里取；发布流程（tag / 附件 / `update.json` 三值一致）见 [release.md](./release.md)。

`--selftest` 覆盖：体积上限 · 文件名 · 必需条目 · 可执行位 · 无 `@@{...}` 残留 · 解包后权限 ·
**安装模拟**（`customize.sh` → `DSH_ROOT`）· 安装后 `status` 能跑 · 闸门识别空层 ·
`help` 不依赖测试缝 · **拒绝降级** · **两次构建字节相同**。

## 6. 包里没有什么（故意的）

- payload（Node 层 / DSH 层）—— ADR-024；
- 用户数据（`state/`）；
- 密钥 / token；
- 第二套安装逻辑（恢复模式与管理器共用 `install.sh`）。

## 7. 已知边界

1. `update-binary`（恢复模式路径）**未在真机验证**；管理器安装不经过它。它是为了让包保持标准模块格式。
2. payload 未投递时 `base/node` / `base/dsh-<baked>` 不存在 —— 模块能装、能 `status`，但 `start` 会因缺层报 `30`（**这是期望行为**）。
   `manifest.layers` 自 **1.0.1.1** 起已是真实 sha256；运行时的层哈希校验（`guards.verify_layer_hashes`）尚未接线。
3. 模块 `id` 发布后不可改（[versioning §8](./versioning.md)）。
4. 包根出现 `install.sh` 会被判成 legacy 模块（A23）—— `build-module.py` 与 `--selftest` 都会拦。
5. 包内 `bin/chroot-distro` 是 **GPLv3** 组件（许可证全文与来源随包携带）；本仓库其余代码是 MIT。
   分发含它的整包时，需按 GPLv3 履行该组件义务（见根目录 `NOTICE`）。
