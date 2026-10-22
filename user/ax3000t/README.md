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
