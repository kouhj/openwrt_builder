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

## 按包缓存（已实现，kouhj/openwrt_build_cache）

为了在**全新 SDK 目录 / CI** 上也不必重编依赖，本仓库实现了按包缓存：

```
.cache/kbuilder/pkg_cache_repo/<target>/<pkg-dir>/<pkg-dir>_<version>_cache.tar.xz
.cache/kbuilder/pkg_cache_repo/<target>/<pkg-dir>/<pkg-dir>_<version>_cache.tar.xz.partNNN
```

- **保存时机**：SDK 编译成功后（`scripts/compile_ib_sdk.sh` 里调用 `sdk_pkg_cache_save`），对每个已编译的 target 包打包：
  - `build_dir/target-*/<pkg>*`（含 `.prepared` / `.configured` / `.built` 等 stamp）
  - `staging_dir/target-*/packages/<pkg>.list` 及其列出的头文件/库
  - `staging_dir/target-*/stamp/.<pkg>_installed`、`pkginfo/<Package>.*`
  - `bin/packages/*/*/<Package>-*.apk`
- **恢复时机**：下次编译前（`sdk_pkg_cache_restore`）把这些 tar 解压回 SDK 目录，make 看到 stamp 后直接跳过编译和 configure。
- **拆分**：单个缓存 tar 超过 `SDK_PKG_CACHE_MAX_MB`（默认 90）时，用 `split` 切成 `.partNNN`（每片 `SDK_PKG_CACHE_PART_MB`，默认 64 MB），恢复时按序 `cat` 后解压。这是为了避开 GitHub 单文件 100 MB 限制（openssl 的 build tree 压缩后约 97 MB）。
- **GC**：每个 target 的每个包最多保留 `SDK_PKG_CACHE_KEEP_VERSIONS`（默认 3）个最新版本，按文件 mtime 排序，多出的版本连同分片一起删除。
- **仓库**：默认 `https://github.com/kouhj/openwrt_build_cache.git`，工作副本在 `.cache/kbuilder/pkg_cache_repo`；容器内自动 `git pull`，`SDK_PKG_CACHE_PUSH=1` 时由 host 端提交并 push（容器里没有 push 凭据）。

环境变量：

| 变量 | 默认 | 说明 |
|---|---|---|
| `SDK_PKG_CACHE` | `1` | 总开关 |
| `SDK_PKG_CACHE_REPO_URL` | `https://github.com/kouhj/openwrt_build_cache.git` | 缓存仓库 |
| `SDK_PKG_CACHE_PUSH` | `0` | `1` = host 端自动 commit+push |
| `SDK_PKG_CACHE_PACKAGES` | 空（全部） | 只缓存列出的 pkg-dir，空格分隔 |
| `SDK_PKG_CACHE_MAX_MB` | `90` | 超过该大小的缓存拆分为多个 part |
| `SDK_PKG_CACHE_PART_MB` | `64` | 每个 part 的大小 |
| `SDK_PKG_CACHE_KEEP_VERSIONS` | `3` | 每个 target 每个包保留的版本数 |

注意事项：

- 缓存与 SDK 版本/配置绑定。配置或依赖变化时 OpenWrt 的 hash 命名 stamp 不匹配，只会**重新编译该包**（缓存未命中，不会出错）。
- 本地 feed 的包（kouhj/openappfilter 等）默认不缓存，它们变得频繁且重编便宜。
- 目前只缓存 target 包；host 包没有文件清单，无法可靠重建。
- 仓库会随缓存包数量增长；GC 自动保留每包 3 个版本，旧的 target 目录仍需手动清理。

实测（ax6s，SDK 25.12.6）：`libmd` 缓存 24K、`readline` 192K、`ncurses` 500K；删除 libmd 的 build_dir/staging/apk 后从缓存恢复，`make package/libmd/compile` 7 秒完成且没有 configure/gcc 调用（原本约 30 秒）。

## 关于“只编本地包”的 selective build

理论上可以让 SDK 不跑 `world`，只对本地 feed 的包执行 `make package/<pkg>/compile`，依赖闭包由 make 自动构建，其余官方包完全不编。实测有两个坑：

- SDK 的 `.config` 继承 IB 的“全选”配置（`CONFIG_ALL*`），`make defconfig` 会再次全选，无法靠改 config 缩小；
- `kmod-oaf` 依赖 `package/kernel/linux`，而 SDK 的内核是预编译的，`kernel/linux` 的 `clean-build` 一旦被触发就会删掉预编译内核目录，SDK 无法重建（需要重新解压 SDK tarball）。

因此 selective build 需要额外处理内核与配置问题，当前版本未启用；本仓库仍使用 `world` 构建（依赖已缓存，增量构建通常 5~15 分钟）。
