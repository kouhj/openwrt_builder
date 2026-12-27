# Xiaomi AX3000T (RD03v2, Qualcomm IPQ5018) — 本地镜像构建目标

这个目标对应的硬件是 **AX3000T 的 RD03v2 版本**：Qualcomm IPQ5018 + QCN6122 5GHz 射频、
256MB RAM、128MB NAND。它和主线的 `mediatek/filogic` 目标里 `xiaomi_mi-router-ax3000t`
（MediaTek MT7981，型号 RD03/RD23）不是同一块板子，固件互不兼容。

支持来自社区移植：
<https://github.com/ADCDS/openwrt-xiaomi-ax3000t-rd03v2>
（基于 kuncy7/openwrt-nss-edma，kernel 6.18、Qualcomm NSS，包含 AN8855 2.5G 交换机、
QCN6122 Wi-Fi、NAND 安装等适配）。

## 两种构建方式

| 方式 | 入口 | 说明 |
| --- | --- | --- |
| **SDK_PREBUILT（默认，推荐）** | `settings.ini` + 标准 SDK/IB 流程 | 从本地 HTTP 包服务器取 ImageBuilder 和 apk 包组装镜像，不编译 SDK，约 10 分钟 |
| 社区完整构建 | `user/ax3000t/community-build.sh` | 在原社区树里编译内核/全部包，数小时；用于生成新版包仓库/镜像 |

标准流程与 ax6s/x64 等目标一致：

```sh
bash scripts/local/local_compile.sh -t ax3000t            # 从 01 开始
bash scripts/local/local_compile.sh -t ax3000t --from-step 09  # 只重跑配置+镜像
```

产物：
- 仓库内 `openwrt_firmware/`（标准流程的 14 步输出）；
- 已发布的副本 `/mnt/vfs/openwrt/ax3000t/firmware/<release>/`（见下文“发布”）。

## 本地 HTTP 包服务器

本目标是“离线镜像”模式：ImageBuilder 和所有 apk 包都由本地 HTTP 服务器提供，
布局模仿 `https://downloads.openwrt.org/`：

```
/mnt/vfs/openwrt/
├── ax3000t/
│   ├── releases/r0-6578bcd/
│   │   ├── targets/qualcommax/ipq50xx/    # ImageBuilder、manifest、metadata、镜像
│   │   └── packages/aarch64_cortex-a53/   # base/luci/packages/nss/amneziawg/kouhj
│   └── firmware/r0-6578bcd/               # 构建产物副本
└── git/                                   # 可选的源码镜像
```

服务器脚本（systemd 服务 `openwrt-local-pkg`，默认 8080 端口）：

```sh
bash scripts/local/local_pkg_server.sh start|stop|restart|status|url
# 默认根目录 /mnt/vfs/openwrt，端口 8080，可用环境变量覆盖：
# OPENWRT_LOCAL_MIRROR_ROOT、OPENWRT_LOCAL_PKG_PORT、OPENWRT_LOCAL_PKG_BIND
```

`settings.ini` 里的地址必须用**宿主机 IP**，不能用 `127.0.0.1`（构建容器使用 bridge 网络）：

```sh
PRE_BUILT_PACKAGES_SITE_URL="http://172.16.20.206:8080/ax3000t"
```

换机器/换网段时改这一行即可；容器内可达性可用下面的命令验证：

```sh
sudo -n docker exec openwrt-builder-ax3000t wget -qO- \
  http://172.16.20.206:8080/ax3000t/releases/r0-6578bcd/targets/qualcommax/ipq50xx/version.buildinfo
```

### 发布/更新镜像内容

社区树完整构建完成后（`community-build.sh`），把 IB/包/元数据发布到镜像目录：

```sh
bash scripts/local/publish_ax3000t_mirror.sh            # 默认从 .cache/rd03v2/port/openwrt-v2 发布
# 或指定源树/根目录/版本：
MIRROR_SRC_TREE=... MIRROR_ROOT=/mnt/vfs/openwrt MIRROR_RELEASE=r0-xxxxxxx \
  bash scripts/local/publish_ax3000t_mirror.sh
```

脚本会复制 ImageBuilder/SDK 压缩包、manifest、`*.buildinfo`、`profiles.json`、镜像、
target `packages/`，以及 `bin/packages/aarch64_cortex-a53` 下的各 feed（没有
`packages.adb` 的空 feed 会跳过），并重新生成 `sha256sums`。

镜像内容的来源是社区树按“默认配置 + 明确追加的包”构建的结果：`RD03V2_EXTRA_PACKAGES`
里的软件包在社区构建时已经编译进 `bin/packages` 和 manifest，因此发布后的本地仓库既
是镜像的来源，也是 `opkg`/`apk` 的安装源。需要扩充仓库时，在社区树 `.config` 里启用
更多包、重新完整构建，再执行上面的发布脚本即可。

当前镜像（`r0-6578bcd`）已按“默认配置 + 全部可选包”扩充过一次：`base` 100、`packages`
105、`luci` 294、`nss` 3、`amneziawg` 3、`kouhj` 11，共 516 个 apk；target `packages/`
182 个。扩充时的做法是在社区树里临时打开 `CONFIG_ALL=y`（关闭
`CONFIG_ALL_NONSHARED`）后 `make defconfig`，执行
`make -j40 -k package/compile package/install`，完成后恢复 `.config`，再运行发布脚本。

发布脚本会自动补齐 target `packages.adb` 中列出、但 target 目录里缺失的 apk（从
`bin/packages/<arch>/<feed>/` 复制过来），避免 apk 从 target 索引解析到 404 而报
`unexpected end of file`。

## settings.ini 关键项

`user/ax3000t/settings.ini`：

```sh
REPO_URL="file:///home/builder/kbuilder/ax3000t/src.git"  # 本地裸仓库，仅作源码戳
REPO_BRANCH="ax3000t-r0"
REPO_VERSION="r0-6578bcd"                 # 非 x.y 形式 → 不尝试 checkout release tag
CONFIG_TARGET_BOARD="qualcommax"
CONFIG_TARGET_SUBTARGET="ipq50xx"
CONFIG_TARGET_ARCH_PACKAGES="aarch64_cortex-a53"
PRE_BUILT_PACKAGES_SITE_URL="http://172.16.20.206:8080/ax3000t"
SDK_PREBUILT="1"                          # 跳过 SDK 编译，只下载/使用 IB
IB_MANIFEST_ONLY="1"                      # 包列表以官方 manifest 为准
IB_EXTRA_PACKAGES=""                      # 在 manifest 基础上显式追加的包
```

`IB_MANIFEST_ONLY=1` 时 `ib/packages.ssv` 不再参与列表，基础包列表完全由社区 manifest
决定（当前 357 个包，含 ksoftethervpn、vlmcsd、smartdns、pbr 等）。这也是 SDK_PREBUILT
模式能保证“镜像 == 社区构建产物”的原因。

需要额外安装某个已发布的包时，把它写进 `IB_EXTRA_PACKAGES`（空格分隔），例如：

```sh
IB_EXTRA_PACKAGES="kmod-fs-exfat tcpdump"
```

已用 `luci-app-sqm` 验证过：镜像 manifest 中出现该包，且镜像从本地仓库安装成功。

这些包必须已经存在于本地镜像的包仓库中（target `packages/` 或
`packages/<arch>/<feed>/`），否则 IB 会报 `unable to select packages`。若镜像里没有，
需要先在社区树里启用该包、重新完整构建并发布。

`user/ax3000t/ib/profile.ssv` = `xiaomi_mi-router-ax3000t-v2`；`ib/config.diff` 关闭
`CONFIG_SIGNATURE_CHECK`（本地包签名密钥不在 IB 内）。

## SDK_PREBUILT 流程做了什么

1. 07 步只下载 ImageBuilder + manifest + `sha256sums`/`*.buildinfo`，SDK 目录用占位；
2. 09 步用 `update_ib_repositories_conf_from_mirror()` 把 IB 的 `repositories`
   指向本地服务器的 target `packages/` 和各 feed，缺 `packages.adb` 的 feed 跳过；
3. 11 步跳过 SDK 编译，直接 `make image PROFILE=... PACKAGES="<manifest 列表>"`；
   构建前把 IB `target/linux/qualcommax/Makefile` 默认的 `wpad-basic-mbedtls`
   改成 manifest 使用的 `wpad-mbedtls`（apk 不允许两者共存）。

## 社区完整构建（生成新镜像内容时用）

```sh
# 首次或更换配置后；耗时数小时
RD03V2_TAG=DEV-mytest RD03V2_JOBS=32 bash user/ax3000t/community-build.sh

# 只准备树，不执行 make
RD03V2_PREPARE_ONLY=1 bash user/ax3000t/community-build.sh

# 续跑
RD03V2_RESUME=1 RD03V2_TAG=DEV-... bash user/ax3000t/community-build.sh
```

脚本行为：

1. 在 `.cache/rd03v2/` 下克隆社区移植仓库（`port/`），并按 `upstream.lock` 准备 nss 镜像；
2. 生成**本地**签名密钥（`.cache/rd03v2/keys/v2/`），替换树内 `keys/public-key.pem`；
3. 在 `rd03v2-builder` 容器里运行社区 `tools/finish-build-v2.sh`，再 `mkrelease-v2`；
4. 产物复制到 `openwrt_firmware/rd03v2/`。

额外软件包通过 `RD03V2_EXTRA_PACKAGES`（默认约 30 个）或 `RD03V2_NO_EXTRA=1` 控制；
社区树通过 `src-link kouhj /workspace/kouhj_src` 挂载本仓库的 `kouhj_src` 本地 feed。
构建日志：`.cache/rd03v2/build.log`。

缓存/工作目录：`.cache/rd03v2/{port,mirrors,dl-v2,ccache-v2,v2-tmp}`，删除后完全重来。

## GitHub Actions

`ax3000t` 使用本地局域网镜像（`PRE_BUILT_PACKAGES_SITE_URL=http://172.16.20.206:8080/ax3000t`）
且源码为本地裸仓库，GitHub 托管的 runner 无法访问，因此`.github/workflows/build-openwrt.yml`
的云端矩阵只构建`x64`、`ax6s`、`cr6609`；`ax3000t` 在本机用`scripts/local/local_compile.sh`构建。

## 注意

- 产物是社区移植固件，不是官方 OpenWrt；内核版本、包仓库地址由社区移植版决定。
- 刷机请按社区仓库文档操作（`install.py` / RAM installer），不要和 MT7981 版镜像混用。
- 镜像使用本地签名密钥；`ib/config.diff` 已关闭包签名检查，否则 IB 无法安装本地包。
- SDK_PREBUILT 只组装镜像，不重新编译包；新增/更新包必须先跑社区完整构建并重新发布镜像。

## 当前镜像状态（2026-12-03）

- 本地镜像发布仓库：`/mnt/vfs/openwrt/ax3000t/releases/r0-6578bcd/`，HTTP 服务由
  `scripts/local/local_pkg_server.sh` 管理（systemd `openwrt-local-pkg.service`，端口 8080）。
- 包仓库已扩到默认配置 + 显式追加包：`bin/packages/aarch64_cortex-a53` 的
  base/包集/luci/openappfilter/nss/kouhj/amneziawg 共约 600 个 apk，目标包 ~184 个。
- `IB_EXTRA_PACKAGES` 当前预置 OpenAppFilter（`luci-app-oaf kmod-oaf appfilter`）以及
  `luci-ssl px5g-mbedtls byobu procps-ng-{pkill,watch,ps,w} acme-acmesh-dnsapi
  luci-app-acme strongswan-default strongswan-mod-{ctr,dhcp,kdf,openssl} xfrm
  kmod-xfrm-interface kmod-nft-xfrm bird2 bird2c keepalived monit`，镜像共 466 个包。
- 新增包需在社区树里启用后重新 `make world` + 重新发布；只改 `IB_EXTRA_PACKAGES`
  只能安装镜像里已经存在的包。
