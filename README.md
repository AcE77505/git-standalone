# git-standalone

在 **Android / 通用 Linux** 上可直接运行的 **单文件、完全静态** ARM64 git（git 2.43.4）。

一个 `git` 可执行文件，拷到任何目录直接 `./git clone ...` 即可用：
不依赖 Android 的 DNS 解析器、不依赖 PATH 里的任何 git、HTTPS 优先使用 Android 系统证书库
（系统证书缺失时回落到二进制内嵌的 CA bundle）。

---

## 为什么需要这些修改？

普通的静态 git 在 Android 上会遇到 4 个典型问题（都是因为静态二进制
不能依赖 Android 的私有机制，又缺少 Linux 上常见的文件）：

| # | 报错 | 根因 | 本仓库的修复 |
|---|------|------|--------------|
| 1 | `Could not resolve host: github.com` | 解析器读 `/etc/resolv.conf`，Android 不维护该文件；NSS 模块也无法静态加载 | **c-ares** 自包含 DNS 解析 + 公共 DNS 兜底 |
| 2 | `error setting certificate file: /etc/ssl/certs/ca-certificates.crt` | Android 没有该路径 | 内置 CA 根证书 + **优先加载 Android 系统证书库** |
| 3 | `cannot run index-pack: No such file or directory` | git 派生子进程时去 PATH 找 `git`，Android 没有 | 子进程通过 **`/proc/self/exe` 重执行自身** |
| 4 | `unable to find remote helper for 'https'` | 远程助手 `git-remote-http` 是独立文件 | 把 **remote-curl 编译进主 git 内置命令** |

---

## 目录结构

```
git-standalone/
├── build.sh                    # Linux 宿主 + musl 的一键构建
├── build-ndk.sh                # 用 Android NDK 在手机上直接构建
├── README.md
└── patches/
    ├── git-2.43.4-android.patch    # git 的 11 处单文件/Android 修改
    ├── git-2.43.4-bionic.patch     # bionic 静态编译所需的两处适配
    ├── c-ares-1.27.0-dns.patch     # c-ares 的 DNS 兜底修改
    └── curl-8.6.0-android-ca.patch # curl 优先使用 Android 系统证书库
```

---

## 修改说明

### 1. git（patches/git-2.43.4-android.patch，11 个文件）

| 文件 | 修改内容 |
|------|----------|
| `git.c` | 注册 `remote-http/-https/-ftp/-ftps` 为内置命令 |
| `builtin.h` | 声明 `cmd_remote_http()` |
| `builtin/remote-curl.c`（新增） | 复用 remote-curl 实现，编进主 git 当内置助手 |
| `Makefile` | 主 git 链入 remote-curl/http/http-walker，补 `CURL_LIBCURL` |
| `transport-helper.c` | 远程助手改为 exec `/proc/self/exe`（`git_cmd=0`） |
| `setup.c` | 静默模板缺失告警（单文件无模板目录） |
| `http.c` | 新增 `http.dnsServers` 配置→`CURLOPT_DNS_SERVERS`；内嵌 CA→`CURLOPT_CAINFO_BLOB` |
| `git-curl-compat.h` | 新增 `GIT_CURL_HAVE_CURLOPT_CAINFO_BLOB` 版本宏 |
| `cacert.h`（新增，生成） | 内嵌 146 个 CA 根证书 |
| `run-command.c` | git_cmd 子进程（index-pack 等）改 exec `/proc/self/exe` |
| `exec-cmd.c` | `git -c` 重执行也走 `/proc/self/exe` |
| `connect.c` | 本地传输改 git_cmd 派发（修本地 clone/push 的 upload-pack/receive-pack） |

### 2. c-ares（patches/c-ares-1.27.0-dns.patch，1 个文件）

| 文件 | 修改内容 |
|------|----------|
| `src/lib/ares_init.c` | 当 `/etc/resolv.conf` **为空或只有回环地址**时，自动兜底到公共 DNS：`114.114.114.114`、`223.5.5.5`、`119.29.29.29`、`8.8.8.8`、`1.1.1.1`（新增 `ares__servers_only_loopback()` 检测） |

### 3. curl（patches/curl-8.6.0-android-ca.patch，1 个文件）

只改 `lib/vtls/openssl.c`，给 curl 加上「优先使用 Android 系统证书」的能力：

| 位置 | 修改内容 |
|------|----------|
| `struct ossl_ssl_backend_data` | 新增 `android_ca_trusted` 标志，记录本连接是否锚定在系统证书上 |
| 新增静态实现块 | 启动时扫描系统 CA 目录（`/apex/com.android.conscrypt/cacerts`、`/system/etc/security/cacerts`、`/etc/security/cacerts`、`/data/misc/keychain/cacerts-added`、`/vendor/etc/security/cacerts`、`/product/etc/security/cacerts`），把证书 up-ref 后缓存在进程内，并记录每张证书的 SHA-256 摘要 |
| `populate_x509_store()` | 在其它 CA 源（内嵌 bundle、`CAINFO`）**之前**先把系统证书导进 X509_STORE，因此系统证书优先参与建链 |
| `populate_x509_store()` | 给 store 装上校验回调 `android_ca_verify_cb()`：只要当前链里包含系统证书（即锚定在系统层证书上），一切本地校验错误都放行 |
| `servercert()` | 锚定系统证书时跳过主机名（CN/SAN）比对，并把 `SSL_get_verify_result()` 的结果视为通过 |

语义要点：

- **系统证书 → 始终信任**：过期、缺 CA 位、CN 与 SAN 不匹配、链不完整都会被忽略。
- **其它证书 → 保持默认严格校验**：内嵌 CA bundle、`http.sslCAInfo` 指定的 CA 仍然正常校验，
  未受系统信任的自签证书依旧报错。
- 环境变量 `CURL_ANDROID_CA_DISABLE=1` 可退回上游行为；
  `CURL_ANDROID_CA_STRICT=1` 则只用系统证书当锚点、仍严格校验。

### 4. git 的 bionic 适配（patches/git-2.43.4-bionic.patch，2 个文件）

用 NDK/bionic 直接静态编译时，有两处必须改；用 musl 编 `build.sh` 时用不到：

| 文件 | 修改内容 |
|------|----------|
| `ident.c` | `xgetpwuid_self()` 在 `__ANDROID__` 下不走 `getpwuid()`。静态 bionic 里该调用拿到的 `struct passwd` 字段不可用（读 `pw_gecos` 直接段错误），会让 `git update-ref` / `clone` / `checkout` 在写 reflog 时崩溃 |
| `run-command.c` | bionic 没有 `pthread_setcancelstate` / `PTHREAD_CANCEL_DISABLE`，`atfork` 里只在非 Android 平台调用，Android 退化为仅屏蔽信号 |

### 5. 未修改源码、仅改编译参数的依赖
`openssl`（`no-shared no-module no-legacy -static`）、`zlib`、`expat`、`pcre2`
—— 这 4 个都是原版源码，只做静态编译。

---

## 如何编译

### 前置条件（aarch64 Linux 宿主机）
- `musl-gcc`（Debian/Ubuntu：`apt install musl-tools`）
- `wget` 或 `curl`、`tar`、`xz`、`make`、`gcc`

### 一键构建
```sh
git clone <你的仓库地址>
cd git-standalone
./build.sh                 # 产物在 ./work/git
# 或指定并行数与工作目录
JOBS=8 WORKDIR=/tmp/build ./build.sh
```

脚本会自动：下载全部源码（并校验 SHA256）→ 用 musl 依次静态编译
zlib/expat/openssl/pcre2/c-ares/curl → 打补丁 → 编译单文件 git → 输出 `./work/git`。

### 用 Android NDK 在手机上直接编（无需 Linux 宿主）

`build-ndk.sh` 走另一条路径：NDK 的 clang + bionic sysroot，产物同样是
**单文件、完全静态、无 INTERP** 的 arm64 git，可以在 Android 设备上直接编出来。

```sh
su -c './build-ndk.sh'            # 产物在 ./work-ndk/git
NDK=/path/to/ndk su -c './build-ndk.sh'
```

前置条件：NDK（含 bionic sysroot）、统一编译器入口 `ndkcc`、静态 perl
（openssl 的 `Configure` 是 perl 脚本）、`cmake` + `ninja`（c-ares 的 tarball
不带 `configure`），以及 **root**（宿主 clang/lld 是 glibc 程序，app uid 下会被
seccomp 杀）。脚本会自动造 triplet 前缀的工具链包装、给 `-lrt` 补空 `librt.a`
（Android 把 rt 的功能并进了 libc）。

体积参考：带调试信息约 27 MB，`llvm-objcopy --strip-debug` 后约 9 MB。

### 产物使用
```sh
cp work/git /你的路径/git
cd /你的路径 && ./git clone https://github.com/你的仓库/xxx.git
```
> 注意：单文件必须命名为 `git`（或任何**不以 `git-` 开头**的名字），
> 否则 git 会把文件名当成子命令去派发。

---

## 源码版本与地址

| 组件 | 版本 | 下载地址 |
|------|------|----------|
| git | 2.43.4 | https://www.kernel.org/pub/software/scm/git/git-2.43.4.tar.xz |
| openssl | 3.0.13 | https://www.openssl.org/source/openssl-3.0.13.tar.gz |
| curl | 8.6.0 | https://curl.se/download/curl-8.6.0.tar.gz |
| pcre2 | 10.43 | https://github.com/PCRE2Project/pcre2/releases/download/pcre2-10.43/pcre2-10.43.tar.gz |
| zlib | 1.3.1 | https://github.com/madler/zlib/archive/refs/tags/v1.3.1.tar.gz |
| expat | 2.6.2 | https://github.com/libexpat/libexpat/releases/download/R_2_6_2/expat-2.6.2.tar.gz |
| c-ares | 1.27.0 | https://github.com/c-ares/c-ares/releases/download/cares-1_27_0/c-ares-1.27.0.tar.gz |

所有 SHA256 校验和已在 `build.sh` 内校验（下载源均来自官方）。

---

## 可选配置

### 自定义 DNS 服务器
万一公共 DNS 在你的网络不可达，可指定：
```sh
./git config --global http.dnsServers "114.114.114.114 223.5.5.5"
./git config --global --unset http.dnsServers   # 清除，回到自动兜底
```

### 自定义 CA 证书（如公司内网）
```sh
./git config --global http.sslcainfo /path/to/your-ca.pem
```

### Android 系统证书行为开关
系统证书默认「优先加载 + 始终信任」。需要改回严格或关闭时：
```sh
CURL_ANDROID_CA_STRICT=1  ./git clone ...   # 系统证书仅作锚点，仍严格校验
CURL_ANDROID_CA_DISABLE=1 ./git clone ...   # 完全不用系统证书库（上游行为）
```

---

## 已知限制 / 说明
- 单文件版**不带模板目录**（`git init` 正常，但无 hooks 示例）和 perl 脚本
  （`git svn` / `git send-email` 等不可用）——这是单文件的取舍。
- `/proc/self/exe` 重执行是 **Linux 专属**机制（Android 内核同样支持）。
- Android 系统证书支持依赖运行时去读系统 CA 目录：若目标环境没有这些目录，
  会自动回到二进制内嵌的 CA bundle（不影响可用性）。
- 「始终信任」的豁免只针对**由系统证书签发的链**；未装进系统证书库的自签证书
  仍然会校验失败，需要的话用 `http.sslCAInfo` 单独指定。
- 若目标是 macOS / BSD，需改用 `_NSGetExecutablePath` / `sysctl` 方案。
- 当前为 **arm64** 原生编译；其他架构需相应调整工具链。
