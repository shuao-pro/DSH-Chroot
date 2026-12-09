# deploy —— 部署入口与运维脚本

两种情况进这个目录：

- **从零装一台** → `install.sh`（一体化离线部署，给最终用户的一键入口）
- **已经在跑、要查/要救/要保活** → `check.sh` / `login.sh` / `relaunch.sh` / `keepalive.sh`

## 一、install.sh：一体化离线部署

把模块、rootfs、两层 payload 全部串起来，从"刚刷完 root 的手机"走到"浏览器里能打开 DSH Web"，
全程不需要联网。

它不进模块包（[ADR-024](../docs/decisions.md)：模块包只装引导器，< 1 MB），
而是随 `dsh-deploy-<version>.zip` 一起发到 Release —— 那个包里带齐了下面这些同目录文件：

| 文件 | 作用 |
|---|---|
| `install.sh` | 本目录这一份，唯一要手动跑的脚本 |
| `DSH-Chroot-<version>.zip` | 模块包，由 `tools/build-module.py` 产出 |
| `ubuntu-base-24.04.3-base-arm64.tar.gz` | 容器 rootfs（约 29 MB） |
| `node-<ver>.tar.gz` / `dsh-<ver>.tar.gz` | payload 两层，各带 `<layer>.json` 清单（含 sha256） |
| `SHA256SUMS` | 上面几个文件的校验值 |

## 用法

```sh
# root shell，整个 dsh-deploy/ 目录放到 /sdcard/Download/
su -c "sh /sdcard/Download/dsh-deploy/install.sh"
```

脚本可以反复执行：已就绪的步骤自动跳过。退出码见 `install.sh` 头部注释。

## 两个必须知道的点

**1. `DSH_RUNTIME` 过去必须显式设成 `real`，现在只是保险。**
1.0.6.2 之前 `service.sh` 写的是 `DSH_RUNTIME=${DSH_RUNTIME:-fake}`，`fake` 是留给
`tools/test-service.sh` 的测试缝：只起一个占位进程，不写 `run/dsh.json`、不建容器 `/dev`。
忘了带这个变量就会静默走 fake，然后 `diag` 把缺少 `/dev` 误报成 `SIG-NOT-ROOTFS` —— 那是后果，不是根因。
**1.0.6.2 起默认值改成 `real`**；`install.sh` 仍然显式 `export`，作为"将来再改默认值"时的保险。

**2. `dsh-ctl` 的返回码不是"0 成功 / 非 0 失败"。**
`do_bootstrap` 在已经 ready 时返回 **10**，`do_start` 在已经运行时也返回 **10**。
按常规 `[ $? = 0 ]` 判断会把"本来就没事"误报成失败，所以这里用 `case` 分支，
把 10 认成"已就绪 / 已在运行"。

## 二、运维脚本（已在跑的机器）

四个脚本都是"下载到手机、拿完整路径执行一次"的形态，不需要安装、不改任何配置。
共同前提：`$DSH_ROOT`（默认 `/data/local/dsh`），root 权限；都支持 `DSH_ROOT=` 覆盖。

| 脚本 | 什么时候用 | 会不会动 dsh |
|---|---|---|
| `check.sh` | 打不开控制台，先判"活着/死了/端口对不对" | **只读**（`-r` 才重启） |
| `login.sh` | 401 `authentication required`：cookie 过期（30 天）或换了浏览器 | 只在 json 里的 pid 已死时重启 |
| `relaunch.sh` | 要把服务切到固定端口、并立刻拿到带 token 的地址 | 会重启（先确认挂载再杀进程，失败不杀） |
| `keepalive.sh` | 希望它别被 LMK 杀、死了能自己回来 | 只负责"活着"，不碰端口/token/挂载 |

```sh
su -c 'sh /path/to/deploy/check.sh'          # 体检
su -c 'sh /path/to/deploy/login.sh'          # 换票
su -c 'sh /path/to/deploy/relaunch.sh'       # 固定端口重启（默认 41055）
su -c 'sh /path/to/deploy/keepalive.sh'      # 启动保活
```

### keepalive.sh 的三条约束

1. **见到 `$DSH_ROOT/PANIC.lock` 绝不拉起。** 否则急停按下去 30 秒内 agent 就被拉回来了，
   急停等于失效。这条优先于一切。
2. **手动停 dsh 之前先 `pause`**，否则 `dsh-ctl stop` 之后保活会把它重新拉起来，看起来像"停不掉"。
3. **开机常驻**：把脚本复制到 `/data/adb/service.d/`（普通文件，模块升级不覆盖它）。
   挂在那里时它只读 `$DSH_ROOT`，不依赖仓库。

判读输出时看这一行：

```
oom_score_adj : -1000（-1000 = LMK 最后才碰它）
```

显示 `?` 或别的数字，说明写 `/proc/<pid>/oom_score_adj` 被 SELinux 拦了 —— 那时保活的"抗 LMK"
这一半失效，只剩"巡检拉起"这一半。

运维脚本与 `panic/` 的分工：这里管**可用性**（别停、停了救回来），`panic/` 管**刹车**（必须停的时候一定停）。
两者共用 `PANIC.lock` 作为唯一的"谁说了算"信号。
