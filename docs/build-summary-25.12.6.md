# OpenWrt 25.12.6 三目标本地构建总结

- 构建日期：2026-10-22
- 构建主机：UbuntuDev（Linux，x86_64，Docker 容器 `openwrt-builder-<target>`）
- 项目：`openwrt_builder`（本地流程 `scripts/local/local_compile.sh`）
- OpenWrt 源码：`https://github.com/openwrt/openwrt.git`，`master`，构建时 commit `93cf01b0b6fe`
- 运行时：`https://downloads.openwrt.org/releases/25.12.6/...`（SDK / ImageBuilder / 包仓库均为 25.12.6）
- 包管理：apk-tools 3.0.5

## 1. 概览

| 目标 | board/subtarget | 架构包 | 最终镜像数量 | 包数量（manifest） |
|---|---|---|---|---|
| x64 | x86/64 | x86_64 | 1 | 508 |
| ax6s | mediatek/mt7622 | aarch64_cortex-a53 | 3 | 432 |
| cr6609 | ramips/mt7621 | mipsel_24kc | 2 | 429 |

三个目标均在 `user/<target>/settings.ini` 中配置：

```ini
REPO_URL="https://github.com/openwrt/openwrt.git"
REPO_BRANCH="master"
REPO_VERSION='25.12.6'
```

## 2. 产物与校验（openwrt_firmware/）

| 目标 | 文件 | 大小 | SHA256 |
|---|---|---|---|
| x64 | `openwrt-25.12.6-x86-64-generic-squashfs-combined-efi.img.gz` | 50,786,206 | `fc5dc6d08757d283415d9c37331e1ed8ea356e39af9eca360b9374efd4851abf` |
| ax6s | `openwrt-25.12.6-mediatek-mt7622-xiaomi_redmi-router-ax6s-factory.bin` | 45,744,128 | `6d1ab28b27e2d51eb362159bf0039533e72a84805043bf6a8852210aa1f9413a` |
| ax6s | `openwrt-25.12.6-mediatek-mt7622-xiaomi_redmi-router-ax6s-squashfs-sysupgrade.itb` | 42,803,819 | `2628f12a567e1f0f008f5e29916dfdeee58ba32e142101d09c2ac57ba76a8b78` |
| ax6s | `openwrt-25.12.6-mediatek-mt7622-xiaomi_redmi-router-ax6s-ubi-loader.itb` | 251,404 | `44a4800fe3dc8f914902ce01b5ed949f537d3ae82d422ed3dda7d1de319faaf7` |
| cr6609 | `openwrt-25.12.6-ramips-mt7621-xiaomi_mi-router-cr6609-squashfs-firmware.bin` | 41,025,536 | `8fba5844603bc41f5b6b6befb874efff7cc679cecbd122c384ac26877c8564cf` |
| cr6609 | `openwrt-25.12.6-ramips-mt7621-xiaomi_mi-router-cr6609-squashfs-sysupgrade.bin` | 38,134,334 | `1f39abe30cf5932f4b6f70abe8af371294dbba12918cc831010e3aa8c8231aef` |

每个目标另有 `.manifest`、`.bom.cdx.json`；ImageBuilder 目录里还有 `profiles.json`、`sha256sums`（见第 6 节说明）。

| 目标 | 构建方式 | 说明 |
|---|---|---|
| ax6s | 修复后单命令 `COMPILE_THREADS=16 bash scripts/local/local_compile.sh -t ax6s`（01→14，2026-10-22 12:14） | 端到端验证通过 |
| x64 / cr6609 | 修复前产物（2026-10-22 02:59 / 10:03） | 包集合与 ax6s 相同，但含旧版 kouhj_src 脚本；建议用修复后代码重跑 |

## 3. 自定义包清单（三个目标完全一致）

以下包由 `feeds`（kouhj / openappfilter）提供并被携带进镜像：

| 包 | 版本 |
|---|---|
| vlmcsd | 1113-r1 |
| luci-app-vlmcsd | 1.0.2-r1 |
| ksoftethervpn-base / -client / -server | 4.38.9760-r2 |
| chnroutes | 1 |
| luci-app-chnroutes | 0.1-r1 |
| smartdns-list-update | 1 |
| config-script | 1 |
| dnspod-script | 1 |
| wireguard-script | 1 |
| appfilter | 6.1.7-r1 |
| kmod-oaf | 6.12.112-r1 |
| luci-app-oaf | 6.1.4-r1 |

## 4. 构建流程

本地流程按 GitHub Actions 步骤顺序执行：

```
01 init_env → 06 get_builder → 07-download_openwrt(update_ib_sdk/update_repo/update_feeds)
→ 08 customize → 09 prepare_config → 11 compile → 14 organize_files
```

推荐命令：

```bash
# 完整构建（三个目标各自执行）
COMPILE_THREADS=16 bash scripts/local/local_compile.sh -t x64
COMPILE_THREADS=16 bash scripts/local/local_compile.sh -t ax6s
COMPILE_THREADS=16 bash scripts/local/local_compile.sh -t cr6609

# 中断后从某一步继续
bash scripts/local/local_compile.sh -t <target> --from-step 11
```

- `COMPILE_THREADS` 为本次新增的可选环境变量，用于限制 SDK/IB 编译线程数（默认 `nproc + 4`）。
- 缓存目录：`.cache/kbuilder/<target>/{ib,sdk,download}`；构建容器：`openwrt-builder-<target>`。
- 构建日志：`/tmp/dsh-logs/local_compile_<target>*.log`（容器内 `BUILD_LOG=1` 时每个包另有 `logs/package/**/compile.txt`）。
- 产物位置：`openwrt_bin/targets/<board>/<subtarget>/`（打包前），`openwrt_firmware/`（步骤 14 整理后）。

## 5. 本次构建发现并修复的问题

| # | 现象 | 原因 | 修复 |
|---|---|---|---|
| 1 | SDK/IB 配置被跳过，`make` 进入 `menuconfig`（`Error opening terminal: unknown`） | `.customized`/`.configured` 标记存在但真实文件（`.config`、`feeds.conf`、`package/feeds`）缺失 | `scripts/config.sh`、`scripts/custom_ib_sdk.sh` 增加“标记 + 真实文件”双校验；`scripts/lib/builder.sh` 的 SDK 配置流程补 `./scripts/feeds install -a` |
| 2 | IB `repositories` 报 `unrecognized keyword: file:/...` | apk-tools 3 只接受 `file:///` 形式 | `add_feed_to_repositories_conf()` 归一化 `file:/` → `file:///`，并修正已生成文件 |
| 3 | `libnl-tiny` 报哈希不匹配 | 旧缓存里是错误哈希的 tarball | 删除 `.cache/kbuilder/<target>/download/sdk/libnl-tiny-*.tar.zst` 后重新下载 |
| 4 | vlmcsd 报 `package version is invalid` | apk 3 要求版本数字开头，`svn1113` 非法 | `kouhj_src/vlmcsd/Makefile`：`PKG_VERSION:=1113`，保留 `PKG_SOURCE:=svn1113.tar.gz` |
| 5 | ksoftethervpn 编译失败（`incompatible-pointer-types`） | GCC 14 将此类警告升级为错误（PKCS#11 `UINT*` vs `CK_ULONG*`） | host/target CFLAGS 加 `-fpermissive` |
| 6 | ksoftethervpn 打包报版本非法 | `4.38-9760` 含 `-` 被 apk 3 拒绝 | 版本改为 `4.38.9760`，用 `PKG_UPSTREAM_VERSION` 保持下载/构建目录 |
| 7 | IB 阶段自定义包全部 `no such package` | 本地 SDK 索引被 usign 密钥签名，而 IB 的 apk 3 按 PEM 校验，`UNTRUSTED signature` | `user/<target>/ib/config.diff` 关闭 `CONFIG_SIGNATURE_CHECK` |
| 8 | 镜像阶段 hook 失败（`sed: can't read .../etc/opkg/distfeeds.conf`） | 25.12 apk 的 feed 配置在 `/etc/apk/repositories.d/*.list` | `020_set_mirror_distfeeds.sh` 兼容 opkg、旧 apk、apk repositories.d 三种布局 |
| 9 | 切换目标后配置被上一目标污染 | `prepare_target()` 直接 `cp -r` 到已存在的 `user/current`，旧文件残留 | 合并前 `rm -rf user/current`（该目录为生成目录） |
| 10 | 反复重跑时出现 `config.status` 缺失、`mv: cannot move tmp/kmod-*.list`、`configure: cannot make gcc report undeclared builtins` | 直接原因见第 14 条（`CONFIG_STATUS` 泄漏）；另外 `CONFIG_AUTOREMOVE` 构建后立即清理 build_dir，使重跑变成全量重建 | `user/<target>/sdk/config.diff` 关闭 `CONFIG_AUTOREMOVE`；新增 `COMPILE_THREADS` 限制线程 |
| 11 | 步骤 14 报 `[: too many arguments` | 脚本假定 `openwrt_bin/targets/*/*` 只有单个目标 | 改为遍历所有 board/subtarget |
| 12 | cr6609 的 `-squashfs-firmware.bin` 未被发布 | 排除模式 `*firmware*` 误伤该文件名 | 只排除 TEST 模式的 `firmware.bin` |
| 13 | 多目标时 `profiles.json` / `sha256sums` 互相覆盖 | 文件名不含目标信息 | 冲突时改名为 `profiles-<board>-<subtarget>.json` / `sha256sums-<board>-<subtarget>` |
| 14 | autotools 包（libmd/libmnl/readline/ncurses）随机失败：`./config.status: No such file`，构建目录里出现名为 `success` 的可执行文件 | 脚本把步骤状态导出为环境变量 `CONFIG_STATUS="success"`；Autoconf 生成的 `configure` 用 `CONFIG_STATUS` 环境变量作为 config.status 的输出路径，于是写成了 `success` | 变量改名为 `CONFIG_STEP_STATUS`（`scripts/config.sh` + workflow），并在 `compile()` 中防御性 `unset CONFIG_STATUS` |
| 15 | host 工具构建失败：`staging_dir/host/bin/gcc: No such file or directory`、`lua/readline [host] failed` | 官方 25.12.6 mediatek SDK tarball 内 `staging_dir/host/bin/{gcc,g++,xxd,ldconfig}` 是指向 buildbot `/builder/...` 的绝对符号链接，解压后不可用 | 解压后自动修复：新增 `repair_broken_buildbot_symlinks()`，并在 `update_ib_sdk.sh` 解压 SDK/IB 后调用 |
| 16 | 缓存 IB 目录时新运行 `OPENWRT_IB_PROFILE` 为空，镜像按默认 profile（AsiaRF AP7622-WH1）构建 | `get_profiles_for_ib` 等函数只在生成 IB config 的 if 分支里执行，缓存命中时被跳过 | `scripts/config.sh` 每次运行都解析 IB package list / profile / disabled-services / rootfs 目录 |
| 17 | `prepare_rootfs` hook 报 `sed: can't read .../target-aarch64_cortex-a53_/root-mediatek/etc/shadow` | `CONFIG_TARGET_SUFFIX`（musl）只在生成 SDK config 时导出，缓存命中时为空，导致 rootfs 路径错误 | 每次运行都调用 `get_openwrt_sdk_config_options` 刷新 SDK 派生变量 |
| 18 | `make package_list` 在 IB 阶段失败（`Makefile:244`） | 本地 feed 中 packages/routing/telephony 无索引文件，apk 返回非零 | 非致命：`get_packages_for_ib` 会回退到 manifest/profile 清单；待后续只登记存在索引的本地 feed |

## 6. 注意事项

1. **单命令端到端验证已完成**：`COMPILE_THREADS=16 bash scripts/local/local_compile.sh -t ax6s` 从 01 到 14 一次成功（2026-10-22 12:14 产出镜像）。x64/cr6609 的当前产物是修复前生成的，建议用同一命令重跑一遍。
2. **多目标输出**：`openwrt_firmware/` 为多目标混合目录；本次三个目标共存。新的步骤 14 已按目标加后缀保存 `profiles.json`、`sha256sums`（历史产物中的同名文件仍被覆盖过）。
3. **kouhj_src 已推送**：`vlmcsd/Makefile`、`ksoftethervpn/Makefile` 的 apk-tools 3 修复已提交并推送到 `kouhj/kouhj_openwrt_packages`（commit `b7b0285`），本地 clone 已对齐 `origin/main`；本地旧的未提交改动已 stash 保留（`git -C kouhj_src stash list`）。
4. **缓存清理**：`.cache/kbuilder/<target>` 下文件属主可能是 root，清理需要 `sudo`；重新下载 SDK/IB 时注意同时清理 `cureent_ib_sdk.inf`，否则可能跳过解压。**不要删除 SDK 的 `build_dir/.../linux-*`**：SDK tarball 里的内核是预编译的，SDK 无法自行重建，误删后需要重新解压 SDK tarball 恢复。
5. **签名**：本地 SDK 自签包在 IB 阶段不再校签（`CONFIG_SIGNATURE_CHECK` 关闭），仅影响本地构建验证，不影响镜像运行。
6. **已知非致命告警**：`200_install_python3_rich.sh` 中 `pip install textual` 因代理 SSL 证书失败（不影响镜像）；`make package_list` 可能因本地 feed 索引缺失回退到 manifest 清单。

## 7. 待办

- [x] 提交本轮脚本改动（`scripts/*`、`user/*/…/config.diff`）：`a7cc340`、`6dbb41f`、`189c51f`、`6fe5ff0`、`6abe30f`、`40a5e3b`
- [x] 将 kouhj_src 两个包 Makefile 的修复整理为 patch 并推送上游仓库：patch 在 `patches/kouhj_openwrt_packages/`，已推送 `b7b0285`
- [x] 用 `COMPILE_THREADS=16 bash scripts/local/local_compile.sh -t ax6s`（从 01 开始）验证单命令端到端
- [ ] 可选：推 GitHub Actions 验证 CI 产物与本地一致（本地提交尚未 push 到 `openwrt_builder` 仓库）
- [ ] 可选：对已生成镜像执行 `15-generate_archive` 打包
