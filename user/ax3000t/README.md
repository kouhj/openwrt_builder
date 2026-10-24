# Xiaomi AX3000T (RD03v2, Qualcomm IPQ5018) — community build target

这个目标对应的硬件是 **AX3000T 的 RD03v2 版本**：Qualcomm IPQ5018 + QCN6122 5GHz 射频、
256MB RAM、128MB NAND。它和主线的 `mediatek/filogic` 目标里 `xiaomi_mi-router-ax3000t`
（MediaTek MT7981，型号 RD03/RD23）不是同一块板子，固件互不兼容。

## 为什么不能用 SDK + ImageBuilder 流程

- OpenWrt 25.12.x 的 `qualcommax/ipq50xx` 没有 AX3000T RD03v2 的 profile（该 target 里
  Xiaomi 只有 AX6000），`mediatek/filogic` 只有 MT7981 版；官方 SDK/IB 的产物里没有
  这个设备定义，因此无法用 SDK+IB 组装出可启动的镜像。
- 目前可用的支持来自社区移植：
  <https://github.com/ADCDS/openwrt-xiaomi-ax3000t-rd03v2>
  （基于 kuncy7/openwrt-nss-edma，kernel 6.18、Qualcomm NSS，包含 AN8855 2.5G 交换机、
  QCN6122 Wi-Fi、NAND 安装等适配）。

## 构建

```sh
# 从仓库根目录执行；首次构建会下载数 GB，耗时较长
bash scripts/local/local_compile.sh -t ax3000t

# 只准备构建树（快速预检，不执行 make）
RD03V2_PREPARE_ONLY=1 bash scripts/local/local_compile.sh -t ax3000t

# 可选参数
RD03V2_TAG=DEV-mytest RD03V2_JOBS=16 bash scripts/local/local_compile.sh -t ax3000t
```

脚本行为：

1. 在 `.cache/rd03v2/` 下克隆社区移植仓库（`port/`）；
2. 生成一套**本地**签名密钥（`.cache/rd03v2/keys/v2/`），因为移植版的 `build.sh`
   要求仓库内 `keys/public-key.pem` 与签名私钥匹配；上游的私钥不公开。生成的镜像会用
   这个本地密钥签名；
3. 在 `kouhj/openwrt-buildenv` 容器内运行社区 `build.sh`（构建日志
   `.cache/rd03v2/build.log`）；
4. 构建产物复制到 `openwrt_firmware/rd03v2/`。

缓存/工作目录：`.cache/rd03v2/{port,mirrors,dl-v2,ccache-v2,v2-tmp}`，删除后即完全重来。

## 注意

- 产物是社区移植固件，不是官方 OpenWrt；内核版本、包仓库地址由社区移植版决定。
- 刷机请按社区仓库文档操作（`install.py` / RAM installer），不要和 MT7981 版镜像混用。
- 社区构建要求仓库内 `keys/public-key.pem` 与私钥匹配；本脚本会在本地覆盖该文件。

## 额外软件包

社区构建默认只带 201 个包。通过 `RD03V2_EXTRA_PACKAGES` 可以在准备阶段把其他
target 常用的官方 feed 软件包加入 `.config`，再进行 `finish-build-v2`：

```bash
# 默认列表（约 30 个常用工具：bash、vim、tmux、htop、nmap、tcpdump、python3-pip 等）
RD03V2_RESUME=1 RD03V2_TAG=DEV-... bash scripts/local/local_compile.sh -t ax3000t

# 只加指定包
RD03V2_EXTRA_PACKAGES="vim tmux htop" RD03V2_RESUME=1 ... -t ax3000t

# 不加任何额外包（回到社区原始镜像）
RD03V2_NO_EXTRA=1 RD03V2_RESUME=1 ... -t ax3000t
```

限制：

- 只能使用社区树已有的 feeds（packages/luci/routing/telephony/video），
  kouhj/openappfilter 的自定义包（ksoftethervpn、vlmcsd、oaf 等）不在其中；
- 第一次加包会改动 `.config`，触发 host tools/内核/包的全量重建（约 1 小时），
  之后再用同一配置构建就是增量；
- 默认列表包含 `python3-pip` 和 `ack`（会拉入 python3/perl），镜像会从
  ~16.8 MB 增到 ~37.8 MB；不需要可自行缩小 `RD03V2_EXTRA_PACKAGES`。

### 本地 feed（ksoftethervpn / vlmcsd 等）

社区树本身没有这些包。构建容器会把仓库里的 `kouhj_src` 以只读方式挂到
`/workspace/kouhj_src`，注入阶段在树的 `feeds.conf` 里加入：

```
src-link kouhj /workspace/kouhj_src
```

然后用 `scripts/feeds install` 安装并启用：

- ksoftethervpn-base / -client / -server
- vlmcsd、luci-app-vlmcsd
- chnroutes、luci-app-chnroutes
- config-script、dnspod-script、wireguard-script、smartdns-list-update

注意：

- `ksoftethervpn` 依赖 `kmod-tun`，而社区 `config/image-must-have.txt` 要求
  基础镜像*不含* `kmod-tun`；注入阶段会删除这一条否定断言（其它 must/must-not
  规则保持不变），否则 verify-v2 会报 `FAIL image has kmod-tun`。
- `vlmcsd` 上游 GNUmakefile 把 `$(notdir $(CC))` 写进 `-D` 参数，ccache 前缀
  （`ccache aarch64-...`）里的空格会导致 GCC 把第二个 token 当成源文件而失败；
  `kouhj_src/vlmcsd/Makefile` 已改为用 `$(TARGET_CROSS)gcc` 编译。
- 默认镜像约 42.7 MB / 357 个包（含 python3、perl、ksoftethervpn 等）。
