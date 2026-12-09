# 发布：源码在 git，二进制在 Release

> 一句话：**仓库里看不见 zip，但每个 Release 都挂着一个能刷的 zip。**
> 依据 [ADR-015](./decisions.md)（唯一发布通道 = 模块仓库 + `updateJson`）
> 与 [ADR-024](./decisions.md)（模块包 < 1 MB，只装引导器）。

## 1. 布局

| 位置 | 放什么 | 进 git 吗 |
|---|---|---|
| 主分支 | 源码：`tools/` `lib/` `baseline/` `spec/` `vendor/` `docs/` `deploy/` `panic/` | 是 |
| `build/` | 构建产物：`DSH-Chroot-<version>.zip`、`module.prop`、`manifest.json`、`.sha256` | **否**（`.gitignore` 第 3 行） |
| GitHub Release（tag `v<version>`） | 附件：`DSH-Chroot-<version>.zip` + `.zip.sha256` | 不适用 |
| 同一个 Release | 附件：`dsh-deploy-<version>.zip` + `.zip.sha256`（约 243 MB 一体化部署包，见下） | 不适用 |
| 同一个 Release | 附件：`DSH-Panic-<version>.zip`（急停模块，独立版本号，见下） | 不适用 |
| — | payload（Node 层 + DSH 层，约 214 MiB） | 单独不发，只打进 `dsh-deploy` 包，见 [payload.md](./payload.md) |

### 两类附件的分工

同一个 Release 挂两样东西，别搞混：

| 附件 | 大小 | 谁要 |
|---|---|---|
| `DSH-Chroot-<version>.zip` | ~55 KB | 只想刷模块、payload 自己投（按 [payload.md](./payload.md)） |
| `dsh-deploy-<version>.zip` | ~243 MB | 想一次装到底、全程离线：模块 + rootfs + 两层 payload + 一键 `install.sh` |
| `DSH-Panic-<version>.zip` | ~23 KB | 要那根"控制台打不开也能拉闸"的绳子（[panic/README.md](../panic/README.md)） |

模块包由 CI 从源码构建（`build-module.py`，可复现）；`dsh-deploy` 包是**装配物**，不是从源码构建的 ——
它把 CI 刚产出的模块 zip 和三层二进制原样收进去，只是多了一份 `deploy/install.sh` 和 `SHA256SUMS`。
所以它无法在 CI 里重建（payload 不在仓库里），发版时手工装配上传：

```bash
# 目录结构见 deploy/README.md，打出来是 ZIP_STORED、dsh-deploy/ 前缀
sha256sum dsh-deploy-<version>.zip > dsh-deploy-<version>.zip.sha256
gh release upload v<version> dsh-deploy-<version>.zip dsh-deploy-<version>.zip.sha256 --clobber
```

`deploy/install.sh` 本身进 git，改它是正常提交，不需要发版；只有装配出新包才要重传附件。

装配时**安装器取主分支 HEAD 的那一份**（不是 tag 里的旧版）：`dsh-deploy` 包内的 `install.sh`
比模块包更容易过时，而它又恰好是用户唯一手动执行的文件。`install.sh` 现在按通配符找
`DSH-Chroot-*.zip`，所以换模块包不需要改脚本 —— 这条就是为了消灭"改了源码忘了改脚本"。

`DSH-Panic-<version>.zip` 是**另一个模块**，只是搭同一班 Release：它有独立的 `module.prop`
与 `versionCode`，不跟 DSH 的台中序号走（否则"急停改一行"会被迫重烘 214 MiB payload）。
所以它的包**不参与** tag 校验，靠手工构建并挂到当前最新 Release 上：

```bash
python3 tools/build-panic.py            # build/DSH-Panic-<version>.zip，确定性
python3 tools/build-panic.py --check    # 与磁盘上的包逐字节比对
gh release upload v<当前最新> build/DSH-Panic-<version>.zip --clobber
```

版本号只有一处：`panic/module.prop`。急停的行为规范见 [panic/README.md](../panic/README.md)。


`build/` 是**可复现的派生物**，不是源码：`tools/build-module.py --check` 就是拿它和当前源码做字节级比对的
（CI 里跑）。所以它不进版本库 —— 一旦提交，改一行源码就会出现"产物落后于源码"的假象，
而 git 又没法告诉你这是谁的责任。

需要 zip 的场合只有两个：**刷机**和**发 Release**。两者都直接拿 `build/` 里的文件。

## 2. 三个值必须一致（否则更新按钮指向不存在的包）

| 值 | 来源 |
|---|---|
| tag | `v<version>`，如 `v1.0.4.2` |
| 附件名 | `DSH-Chroot-<version>.zip` —— 不另立真源，从 `update.json` 的 `zipUrl` 反推 |
| `update.json` | `version` / `versionCode` / `zipUrl` 三处 |

`gen-version.py` 会校验 `update.json` 与真源同步；`.github/workflows/release.yml` 会硬校验
`tag == v<version>`，对不上直接红。**不靠人记。**

## 3. 发版三步

```bash
# 1) 抬版本：改 tools/version.env 的 V_PATCH / VERSION_CODE；
#    换 DSH 基线时还要在 baseline/bake-ledger.json 末尾追一条（seq +1）
#    同步 update.json 的 version / versionCode / zipUrl

# 2) 本地构建 + 校验（发布模式，任何占位都会 exit 2）
python3 tools/gen-version.py
python3 tools/gen-version.py --check
python3 tools/build-module.py
python3 tools/build-module.py --check
python3 tools/build-module.py --selftest

# 3) 打 tag 推送 —— 剩下的交给 CI
git add -A && git commit -m "1.0.4.2：<一句话>"
git tag v1.0.4.2
git push origin main --tags
```

推 tag 后 `.github/workflows/release.yml` 会：解析真源 → 校验 tag → 打包自测 →
生成 sha256 → 从 `CHANGELOG.md` 抽本篇说明 → 建 Release 并上传附件。

> 顺手提醒：`CHANGELOG.md` 里那一版的标题要写成 `## v<version>`，否则 Release 说明会退化成自动生成的 commit 列表。

## 4. 手工兜底（没 CI / 本地直接发）

```bash
VERSION=1.0.4.2
cd build && sha256sum "DSH-Chroot-$VERSION.zip" > "DSH-Chroot-$VERSION.zip.sha256" && cd ..

gh release create "v$VERSION" \
  --verify-tag \
  --title "DSH Chroot $VERSION" \
  --notes-file <(sed -n "/^## v$VERSION/,/^## v/p" CHANGELOG.md | head -n -1)

gh release upload "v$VERSION" \
  "build/DSH-Chroot-$VERSION.zip" \
  "build/DSH-Chroot-$VERSION.zip.sha256" \
  --clobber
```

## 5. 用户侧校验

```bash
sha256sum -c DSH-Chroot-<version>.zip.sha256
```

附件与 `build/` 里的文件逐字节相同（确定性构建：固定 mtime / 固定权限 / 条目名字排序）。
对不上就是传输损坏或被人改过，别刷。

## 6. 附件里**没有** payload（故意的）

装完模块 ≠ 能用。`start` 会因缺层报 `30`，这是**期望行为**。还要投递四个文件：

```
node-24.21.0.tar.gz · node.json · dsh-0.2.1-rc.4.tar.gz · dsh.json
→ /data/local/dsh/inbox/ → dsh-ctl bootstrap --offline
```

payload 压缩后约 214 MiB，不挂 Release 附件：它太大、且与模块版本并非一一绑定
（同一模块版本可能换过分发源）。来源与校验见 [payload.md](./payload.md)。

## 7. 重发与回滚

- **同一 tag 不能"重发"**：Release 已存在时工作流只**补传附件 + 改标题**，不新建。这是有意的 ——
  已发布的 tag 被覆盖，用户手里的校验和就失去意义。
- **要修正已发布的内容** → 抬 `V_PATCH`、`VERSION_CODE` +1，发新版本。管理器靠 `versionCode` 单调递增判断。
- **回滚 DSH 基线**（不是回滚模块）→ 在台账末尾追一条更旧的 `baked`，`seq` 继续 +1；生成器只告警不拒绝。见 [versioning §10](./versioning.md)。
