# deploy —— 一体化离线部署入口

`install.sh` 是给**最终用户**的一键入口：把模块、rootfs、两层 payload 全部串起来，
从"刚刷完 root 的手机"走到"浏览器里能打开 DSH Web"，全程不需要联网。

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

**1. `DSH_RUNTIME` 必须显式设为 `real`。**
`service.sh` 里写的是 `DSH_RUNTIME=${DSH_RUNTIME:-fake}`，`fake` 是留给
`tools/test-service.sh` 的测试缝：只起一个占位进程，不写 `run/dsh.json`、不建容器 `/dev`。
手动调 `dsh-ctl start` 忘了带这个变量就会静默走 fake，然后 `diag` 把缺少 `/dev`
误报成 `SIG-NOT-ROOTFS` —— 那是后果，不是根因。本脚本在文件头强制 `real` 并 `export`。

**2. `dsh-ctl` 的返回码不是"0 成功 / 非 0 失败"。**
`do_bootstrap` 在已经 ready 时返回 **10**，`do_start` 在已经运行时也返回 **10**。
按常规 `[ $? = 0 ]` 判断会把"本来就没事"误报成失败，所以这里用 `case` 分支，
把 10 认成"已就绪 / 已在运行"。
