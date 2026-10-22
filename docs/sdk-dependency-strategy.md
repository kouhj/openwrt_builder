# SDK 依赖库与官方预编译包的关系

## 结论

**不能**把官方发布的预编译包（如 `libreadline`、`readline`）下载到 SDK 目录里，用来替代 SDK 本地编译这个依赖。

原因不是脚本没写，而是 SDK 的构建模型决定的：

| 阶段 | 需要什么 | 官方 release 包里有吗 |
|---|---|---|
| SDK 编译依赖包（`libreadline` 等 target 库） | `InstallDev` 产物：头文件 `usr/include/...`、`lib*.so`/`.a`、`.pc`、`stamp/.<pkg>_installed` | **没有**。release 的 `.apk` 只装运行期文件（`.so`、配置），OpenWrt 也不发布 `-dev` 包 |
| SDK 编译 host 依赖（`readline/host`、`ksoftethervpn/host`） | host 工具链产物 | **没有**，host 工具只在构建时生成，不对外发布 |
| SDK 自身 | 只有 `staging_dir/host`（host 工具）和空的 `staging_dir/target-*` | SDK tarball 里 target staging 基本是空目录，不含预编译库 |

所以即便把官方 `libreadline` 包塞进 SDK，`ksoftethervpn` 链接时依然找不到 `readline/readline.h`，SDK 也不会认得 `stamp/.libreadline_installed`，最终还是会从源码编译。

## 官方包真正被“下载”的地方是镜像阶段

`local_compile.sh` 的 SDK 和 ImageBuilder 是两套东西：

- **SDK**：只负责编译“本地 feed 里的包 + 它们的依赖闭包”（`kouhj_src`、`openappfilter` 等）。
- **ImageBuilder**：组装镜像时，`user/current/ib/...` 之外的所有官方包（base、luci、kmods……）都是 `apk` 从 `downloads.openwrt.org` 下载的官方预编译包。

也就是说：**镜像里的官方包本来就不编译**，只有 SDK 侧的自定义包及其依赖会编译。

## 依赖库如何避免“每次都重编”

SDK 的构建状态保存在：

```
.cache/kbuilder/<target>/sdk/openwrt-sdk-.../
  .config                 配置
  build_dir/              各包的编译目录（AUTOREMOVE 已关闭，会保留）
  staging_dir/target-*/   依赖库的头文件/库/stamp
  dl/                     源码缓存
```

只要这个目录保留，`libreadline`、`openssl`、`ncurses` 等依赖只会编译一次，后续 build（包括改了自定义包代码后）直接复用。

对 CI（每次全新 runner）有两种做法：

1. 缓存 `.cache/kbuilder/<target>`（`actions/cache`，key 用目标 + SDK 版本 + kouhj_src revision）；
2. 或只缓存 `staging_dir/target-*` + `build_dir`（体积小一些，但恢复后仍需校验）。

## 关于“只编本地包”的 selective build

理论上可以让 SDK 不跑 `world`，只对本地 feed 的包执行 `make package/<pkg>/compile`，依赖闭包由 make 自动构建，其余官方包完全不编。实测有两个坑：

- SDK 的 `.config` 继承 IB 的“全选”配置（`CONFIG_ALL*`），`make defconfig` 会再次全选，无法靠改 config 缩小；
- `kmod-oaf` 依赖 `package/kernel/linux`，而 SDK 的内核是预编译的，`kernel/linux` 的 `clean-build` 一旦被触发就会删掉预编译内核目录，SDK 无法重建（需要重新解压 SDK tarball）。

因此 selective build 需要额外处理内核与配置问题，当前版本未启用；本仓库仍使用 `world` 构建（依赖已缓存，增量构建通常 5~15 分钟）。
