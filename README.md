# OriginSign Boot Lab 手动部署指南

本指南在 amd64 Debian/Ubuntu 宿主上从源码构建固件、Shim 和磁盘镜像，并在 QEMU 中启动 UEFI Secure Boot 系统。支持 RISC-V openEuler、x86_64 openEuler、x86_64 Ubuntu 三种目标。

镜像签名的两种信任模式：

| 模式 | GRUB/内核签名 | 启动依赖 | 可离线 |
| --- | --- | --- | --- |
| `withkey`（默认） | DB 私钥 / MokManager / VENDOR_CERT_FILE | 无，仅固件与镜像 | 是 |
| `withoutkey` | Sigstore Fulcio 短期证书 + Rekor 记录 | OriginSign Server 与 Sigstore 后端 | 否 |


## 1. 获取源码和准备环境

### 1.1 仓库与自模块

| 子模块 | 职责 | 
| --- | --- | 
| `firmware` | 构建 EDK II RISC-V + X86 双架构固件，生成并登记 Secure Boot 密钥与 HTTPS CA | 
| `shim` | 编译 `KeylessImprovedShim`、`MokManager`、`fallback` | 
| `client` | 构建 `originsign` CLI 与 HTTPS Server | 
| `runtime-service` | 部署 KinD/Knative/Sigstore，管理服务端点与 TUF 初始信任根 | 
| `image` | 签名入口 `sign-efi.sh`，构建`OpenEuler-RISCV`, `OpenEuler-X86`, `Ubuntu-X86` 磁盘镜像 | 

### 1.2 系统依赖

当前以 **amd64 Ubuntu** 为宿主机，通过 `apt` 安装交叉编译器与固件工具。

镜像构建需要 `sudo`、loop 设备与挂载权限。建议预留 16 GiB 内存和 40 GiB 可用磁盘。

```bash
sudo apt-get update
sudo apt-get install -y git curl ca-certificates build-essential perl pkg-config \
  python3 python3-venv ninja-build libglib2.0-dev libpixman-1-dev libslirp-dev libfdt-dev \
  jq dos2unix libelf-dev openssl sbsigntool pesign libnss3-tools bsdextrautils \
  qemu-utils qemu-system-x86 qemu-user-static \
  parted dosfstools e2fsprogs util-linux debootstrap protobuf-compiler docker.io
```

另外需要：

- *`OpenSSL 3:`* 脚本 `04-enroll-keys.sh`、`gen-https-cert.sh` 与 `05-enroll-https-ca.sh` 依赖 `openssl req -noenc`；OpenSSL 1.1 会报错
- *`Go ≥ 1.26.0:`* 构建 OriginSign Client 时需要
- *`Docker:`* Sigstore 部署与 openEuler 容器安装使用。部署前执行 `sudo systemctl enable --now docker`，并确认部署账号能运行 `docker info`（必要时 `sudo usermod -aG docker "$USER"` 后重新登录）
- *`KinD 0.31.0、kubectl 1.32.11、yq 4.53.4:`* 加入 `PATH`，供 Sigstore 部署使用。脚本固定 Kubernetes 1.32.8、Knative/Kourier v1.18.0 与 Sigstore scaffolding v0.7.33
- *`RISC-V 交叉工具链:`* 上面的 apt 列表**不含** `gcc-riscv64-linux-gnu`/`libc6-dev-riscv64-cross`；它们由第 2 节的 `01-prepare-env.sh` 用 apt 安装（见 §2.2 / §2.3，需 sudo）。只有跳过第 2 节、复用已有固件时才需手动安装（见 §3 RISC-V）

### 1.3 适配 RISC-V 的 QEMU Version

RISC-V 指定的 CPU 为 `rva23s64,sv39=on,zkr=true,zbb=on,zknh=on`，需要支持 `rva23s64`、Zbb、Zknh、Zkr 的 QEMU 与 user networking

Ubuntu 24.04 自带的 QEMU 8.2 不满足要求，检查命令：

```bash
qemu-system-riscv64 --version
qemu-system-riscv64 -cpu help | grep rva23s64
```

RISC-V 镜像构建还需要 `qemu-riscv64-static` 来执行 rootfs 内的 GRUB 工具，并用 `qemu-system-riscv64` 生成 DTB

通过源码构建 QEMU 10.2：

```bash
(
  set -e
  git clone --depth 1 --branch v10.2.0 https://github.com/qemu/qemu.git "$HOME/qemu-10.2.0"
  mkdir -p "$HOME/qemu-10.2.0/build"
  cd "$HOME/qemu-10.2.0/build"
  ../configure --prefix=/usr/local --target-list=riscv64-softmmu --enable-slirp
  ninja
  sudo ninja install
)
```


## 2. 设置制品目录并构建固件

### 2.1 设置目录与公共变量

所有步骤共用同一个绝对路径 `ORIGINSIGN_STORE`。每个新终端都要重新执行下面这组变量：

```bash
export ORIGINSIGN_STORE="$PWD/_store"   # 自定义的实验目录
export TONGSUO_HOME=/opt/tongsuo
export ORIGINSIGN_BIN="$ORIGINSIGN_STORE/bin/originsign"
mkdir -p "$ORIGINSIGN_STORE"/{logs,rootfs}
```

要求与注意：

- `00-build-all.sh` 只接受 `edk2/` 与 `ovmf/` 为空的制品目录，目录里已有固件产物时它会直接退出。重新构建请用新目录，不要复用旧实验目录。
- `_store/` 作为临时仓库，内有实验私钥及制品，请及时清理且无需上传

### 2.2 一键构建固件

```bash
bash firmware/00-build-all.sh 2>&1 | tee "$ORIGINSIGN_STORE/logs/firmware.log"
```

脚本依次执行：`01` 安装依赖 → `02` 检出固定提交的 EDK II 并应用补丁 → `03` 构建双架构固件 → `04` 生成并登记 PK/KEK/DB（两架构各一次，密钥只生成一次）→ `gen-https-cert.sh` 生成 HTTPS CA 与服务器证书 → `05` 把 CA 登记进两份 VARS（两架构各一次）。

最后校验文件尺寸、`TlsCaCertificate`/`SecureBootEnable` 变量与证书 SAN

RISC-V 固件使用 Zbb+Zknh；`boot.sh` 通过 `fw_cfg` 传入宿主机 UTC 时间，供 RISC-V 固件正确校验 TLS 证书有效期。详见 [固件构建说明](firmware/README.md)。

### 2.3 分阶段构建固件（可选）

需要逐阶段排查时，在干净目录中按顺序执行（两条 `04` 复用同一套密钥与 CA）：

```bash
bash firmware/01-prepare-env.sh
bash firmware/02-download-config-edk2.sh
bash firmware/03-compile-firmware.sh
bash firmware/04-enroll-keys.sh riscv64
bash firmware/04-enroll-keys.sh x86_64
bash firmware/gen-https-cert.sh
bash firmware/05-enroll-https-ca.sh \
  "$ORIGINSIGN_STORE/ovmf/rvvars.fd" "$ORIGINSIGN_STORE/keys/tls/ca.crt"
bash firmware/05-enroll-https-ca.sh \
  "$ORIGINSIGN_STORE/ovmf/x86vars.fd" "$ORIGINSIGN_STORE/keys/tls/ca.crt"
```

### 2.4 产物说明

| 文件 | 用途 |
| --- | --- |
| `ovmf/rvcode.fd`、`ovmf/x86code.fd` | QEMU 以只读方式加载的固件 CODE (`rvcode` 为 32 M) |
| `ovmf/{rv,x86}vars.template.fd` | 编译产生的未注入密钥的 VARS 模板 |
| `ovmf/{rv,x86}vars.fd` | 已登记 DB 与 HTTPS CA 的 VARS，`boot.sh` 使用 (`rvvars` 为 32 M) |
| `keys/{PK,KEK,DB}.key` / `.crt` / `.cer` | 私钥 / PEM 证书 / DER 证书。PEM 用于 EFI 签名；DER 用于登记 DB 和嵌入 Shim |
| `keys/tls/{ca.crt,server.crt,server.key}` | HTTPS 服务的公开 CA、证书与私钥；默认证书 SAN 为 `IP:10.0.2.2`，有效期 90 天 |


## 3. 部署 Sigstore（仅无密钥模式）

### 准备 OriginSign CLI

[部署 OriginSign](client/docs/integrate-with-Tongsuo.md#tongsuo-go-sdk) 所需的 Tongsuo 密码库并设置 `TONGSUO_HOME` 及 `ORIGINSIGN_BIN`

```bash
export TONGSUO_HOME=/opt/tongsuo
git clone https://github.com/Tongsuo-Project/Tongsuo.git "$HOME/tongsuo-src"
(
  set -e
  cd "$HOME/tongsuo-src"
  git checkout 8.3-stable
  ./config --prefix="$TONGSUO_HOME" --libdir=lib shared enable-ntls
  make -j"$(nproc)"
  sudo make install_sw
)
```

```bash
bash client/scripts/build-client.sh "$ORIGINSIGN_BIN"
```

构建脚本需要 `protoc`、`make`、`gcc`、`openssl` 与 Tongsuo 头文件/库；
它会在临时目录生成服务代码并编译一个 CLI/Server 共用的二进制。

### 部署并检查服务

```bash
bash runtime-service/deploy-env.sh 2>&1 | tee "$ORIGINSIGN_STORE/logs/sigstore.log"
```

部署完成后，脚本会在 `$ORIGINSIGN_STORE/keyless/sigstore/` 生成 `root.json` 与 `endpoints.env`，并启动一个到 Kourier 的端口转发（默认 `127.0.0.1:18080`）。

把下面的 `.svc` 主机名写入**访问 Sigstore 的机器**的 `/etc/hosts`（同机部署即本机；已有同名记录请更新）：

```text
127.0.0.1 tuf.tuf-system.svc 
127.0.0.1 fulcio.fulcio-system.svc 
127.0.0.1 fulcio-grpc.fulcio-system.svc 
127.0.0.1 rekor.rekor-system.svc 
127.0.0.1 ctlog.ctlog-system.svc 
127.0.0.1 tsa.tsa-system.svc 
127.0.0.1 gettoken.default.svc
```

```bash
source "$ORIGINSIGN_STORE/keyless/sigstore/endpoints.env"
bash runtime-service/check-health.sh
```

预期输出 `SMOKE TEST PASSED`。该检查只覆盖 Sigstore 后端（Fulcio/Rekor/CTLog/TSA/gettoken/TUF）

说明：

- `endpoints.env` 导出 `FULCIO_URL`、`REKOR_URL`、`ISSUER_URL`、`TUF_MIRROR`、`ROOT_JSON`、`TUF_ROOT`、`NO_PROXY` 等。若目录中没有该文件，说明尚未部署或部署版本过旧，请重新部署（同一目录已有部署记录时需先运行 `clean-all.sh`）。
- 并行部署多套 Sigstore 时，为每套使用不同的 `ORIGINSIGN_STORE`、`CLUSTER_NAME`、`GATEWAY_PORT`；跨机访问使用部署脚本打印的主机名、入口与 `root.json`，网关仅限受控内网使用（实验 `gettoken` 无需登录）。
- 重新部署或更换信任根后，已签名的无密钥镜像需要重新签名。

### 初始化 TUF 缓存

以普通用户直接签名/验签时，加载 `endpoints.env` 后初始化 TUF 缓存：

```bash
LD_LIBRARY_PATH="$TONGSUO_HOME/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
  "$ORIGINSIGN_BIN" init --mirror "$TUF_MIRROR" --root "$ROOT_JSON" --root-cache-dir "$TUF_ROOT"
```

root 镜像签名使用独立缓存；Server 使用 TUF 的缓存，并在开始监听前自行初始化。


## 4. 手动构建并签名 Shim

固件用 VARS 中登记的 DB 验证 Shim。**无论镜像采用哪种签名模式**， `DB.key`/`DB.crt` 都是对 Shim、MokManager、fallback 做本地 RSA 签名；无密钥的方式只用于后续的 Grub、Kernel。

### 编译目标架构

```bash
shim_src="$PWD/shim"
```

两种架构分别构建；建议使用两份独立的 Shim 检出，避免切换架构时残留旧目标（`make` 不会仅因参数变化而重建）。构建前先初始化子模块。更多细节见 [Shim 编译指南](shim/README.md#42-gnu-efi-准备)。

| 构建参数 | 作用 |
| --- | --- |
| `VENDOR_CERT_FILE=DB.cer` | 把 DB 的 DER 证书嵌入 Shim 的 `.vendor_cert` 节（`cert.S`），作为 Shim 对二级加载器的**额外**信任锚（必须是 DER；PEM 会被拒绝） |
| `ENABLE_SHIM_CERT=1` | 构建时用 `make-certs` 现场生成一套测试 CA 与叶证书（`shim.key`/`shim.crt`），把叶证书的 DER（`shim.cer` → `shim_cert[]`）嵌入 Shim，并用同一证书为 MokManager、fallback 生成 `.efi.signed`。|
| `OVERRIDE_SECURITY_POLICY=1` | 让 Shim 包装固件安全策略：固件 `LoadImage()` 的原策略失败时调用 Shim 验证|
| `KEYLESS_FIRST=1` | 先尝试远端 Keyless、失败或不适用时回退本地|
| `ENABLE_SBSIGN=1` | 只影响 mm/fb 的 `.efi.signed` 用哪个工具签：未定义用 `pesign`；定义用 `sbsign`|

**三类证书：**

| 证书 | 来源 | 谁验证 | 用途 |
| --- | --- | --- | --- |
| `VARS DB` 中的 `DB.crt` | `§ firmware/04-.sh` 生成并登记 | 固件 | 验 Shim；`withkey` 镜像中也用于签/验 GRUB 与内核|
| `VENDOR_CERT_FILE=DB.cer` | `§ firmware/` 生成的 `DB.crt` 转 `DER` | Shim | 内嵌的额外信任锚，验二级加载器|
| `shim.crt` / `shim.cer`（`ENABLE_SHIM_CERT`） | 构建时 `make-certs` 现场生成 `（自建 CA 签发，CN=shim）` | Shim 自己 | 内嵌信任锚，验随它发布的 mm/fb `.efi.signed` |

> **后续优化 Prompts：**
> (2) OVERRIDE_SECURITY_POLICY 陷阱（给另一个 Session 的两句话）
>
>    OVERRIDE_SECURITY_POLICY（以及 ENABLE_SHIM_CERT、ENABLE_SBSIGN）在 shim Makefile 里按 `$(origin X) != undefined` 判定：只要变量被定义就开启——=0、=2、= 空值、甚至空的环境变量都算开启，只有完全未定义才关闭。修复时统一写 OVERRIDE_SECURITY_POLICY=1（make 命令行不能裸写变量名，裸词会被当成构建目标；关闭只能 unset/不传），并注意 KEYLESS_FIRST 是例外：它用 ifeq ($(X),1)，必须精确为 1。
>
>（证据：Make.defaults:154-156、158-159；Makefile:36-41、298-306；lib/Makefile:41-43；另用最小 Makefile 实测 =0/=/空环境变量均开启、=01 关闭、裸词报 No rule to make target。）

**布尔开关的判定规则**（`shim` 的 Makefile 行为）：

- `OVERRIDE_SECURITY_POLICY`、`ENABLE_SHIM_CERT` 用 `$(origin X) != undefined` 判断，**即只要定义就开**：`X=1`、`X=2`、`X=0`、`X=`（空值）都算定义；关闭只能"不定义"：从环境删除或 `unset`
- `KEYLESS_FIRST` 用 `ifeq ($(X),1)` 精确匹配，**必须正好是 `1`**；其余的值 `0`、`2`、`true`、`01` 都不开。
- make 命令行必须写 `NAME=值`；裸写 `NAME` 会被当成构建目标并报 `No rule to make target`。

**验证逻辑：** （由于多类证书共存，再梳理一次验签逻辑）
1. `if KEYLESS_FIRST=1 {Keyless Verify}`
2. `check denylist (dbx, moklist)`
3. `if ENABLE_SHIM_CERT` 构建期叶子证书 `build_cert = shim_cert`
4. `if VENDOR_CERT_FILE` 内嵌的 `<DB.cer>`


#### RISC-V

RISC-V 交叉编译器 `gcc-riscv64-linux-gnu` 由 `firmware/01-prepare-env.sh` 安装

只有在复用已有固件、跳过构建固件时才需要手动安装：`sudo apt-get install -y gcc-riscv64-linux-gnu binutils-riscv64-linux-gnu`

```bash
shim_suffix=riscv64
shim_csv=BOOTRISCV64.CSV
(
  set -e
  cd "$shim_src"
  git submodule update --init --recursive
  # 使用 _store 的 DB.crt
  openssl x509 -in "$ORIGINSIGN_STORE/keys/DB.crt" -outform DER -out DB.cer
  # 编译 gnu-efi
  make -C gnu-efi ARCH=riscv64 CROSS_COMPILE=riscv64-linux-gnu- \
    CC=riscv64-linux-gnu-gcc HOSTCC=gcc lib gnuefi inc
  # 修复 risc-v 问题
  cp gnu-efi/riscv64/gnuefi/crt0-efi-riscv64{,-local}.o
  # 编译 Shim
  make -j"$(nproc)" ARCH=riscv64 CROSS_COMPILE=riscv64-linux-gnu- COMPILER=gcc \
    ENABLE_SHIM_CERT=1 VENDOR_CERT_FILE=DB.cer OVERRIDE_SECURITY_POLICY=1 \
    KEYLESS_FIRST=1 EFIDIR=openEuler all "$shim_csv"
)
```

#### x86_64

openEuler 与 Ubuntu 镜像共用这组 x86_64 EFI。两者启动项 CSV 不同：openEuler 使用 `BOOTX64.CSV`，Ubuntu 只用 `BOOTX64-ubuntu.CSV`（缺失时由 Ubuntu 镜像脚本生成）。

```bash
shim_suffix=x64
shim_csv=BOOTX64.CSV
(
  set -e
  cd "$shim_src"
  git submodule update --init --recursive
  # 使用 _store 的 DB.crt
  openssl x509 -in "$ORIGINSIGN_STORE/keys/DB.crt" -outform DER -out DB.cer
  # 编译 gnu-efi
  make -C gnu-efi ARCH=x86_64 CROSS_COMPILE= lib gnuefi inc
  # 编译 Shim
  make -j"$(nproc)" ARCH=x86_64 CROSS_COMPILE= COMPILER=gcc \
    ENABLE_SHIM_CERT=1 VENDOR_CERT_FILE=DB.cer OVERRIDE_SECURITY_POLICY=1 \
    KEYLESS_FIRST=1 EFIDIR=openEuler all "$shim_csv"
)
```

### 签名与发布

编译成功后，在同一终端执行：

```bash
(
  set -e
  shim_efi=("$shim_src/"{shim,mm,fb}"${shim_suffix}.efi")
  if [[ $shim_suffix == riscv64 ]]; then
    python3 image/fix_reloc_rv.py "${shim_efi[@]}"
  fi

  # 签名方式：三选一
  # sbsign
  ./image/sign-efi.sh --method sbsign "${shim_efi[@]}"
  # originsign-withkey
  ./image/sign-efi.sh --method  originsign-withkey --key "$ORIGINSIGN_STORE/keys/DB.key" --cert "$ORIGINSIGN_STORE/keys/DB.crt" "${shim_efi[@]}"
  # originsign-keyless
  ./image/sign-efi.sh --method originsign-keyless "${shim_efi[@]}"

  install -D -m 0644 -t "$ORIGINSIGN_STORE/shim" "${shim_efi[@]}" "$shim_src/$shim_csv"
)
```

要点：

- `sbsign` 会**追加**签名，重复执行会累积；`originsign-withkey`/`originsign-keyless` 会替换已有签名。发布请用本轮编译产物。
- `fix_reloc_rv.py` 只对 RISC-V 执行，必须在签名前（修补会改变 PE 内容，使已有签名失效）；对已修补的文件会打印 `SKIP`。
- `install -D -m 0644 -t "$ORIGINSIGN_STORE/shim" <sources...>` 是 GNU coreutils 的 `install`：`-D` 自动创建目标目录（含父目录），`-m 0644` 设置权限，`-t <dir>` 表示后面所有参数都是**源文件**、复制进该目录且**不改名**。这里把 shim/mm/fb 三个 EFI 和 `$shim_src/$shim_csv` 复制到 `$ORIGINSIGN_STORE/shim/`，供后续镜像脚本消费。


## 5. 准备输入并签名镜像

本节只说明如何执行镜像脚本构建镜像：`rootfs 下载与校验 => 磁盘创建/分区/挂载 => Shim 部署 => rootfs 安装 => GRUB 构建 => GRUB/内核签名` 与最终发布都由脚本完成，不需要手工重复

### 脚本流程
1. 创建并分区磁盘：`DISK_SIZE (12G)`，`GPT (ESP 512M + ext4)`；
2. 部署 `Shim/MokManager/CSV` 到 `ESP` 的 `EFI/BOOT` 与发行版目录；
3. **获取 rootfs**（LocalArchive → GitLab → GitHub → Docker，前一步失败才尝试下一步）；
4. **安装 rootfs**：归档来源用 `tar -xzf`；Docker 来源在容器内用 `dnf --installroot`；
5. 修正 fstab，构建 GRUB 与 DTB，生成 `grub.cfg`；
6. 调用 `image/sign-efi.sh` 签名 GRUB 与内核；
7. 同步、卸载、断开 loop，全部成功后才替换 `images/<image>.img`



Shim 必须由目标固件信任的 DB 证书签名。Ubuntu 还需要一组匹配的内核与 initrd，脚本会从 $ORIGINSIGN_STORE/kernel/ 读取

### Ubuntu 准备工作

Ubuntu 还需要一组匹配的内核与 initrd，脚本会从 $ORIGINSIGN_STORE/kernel/ 读取：
```
KVER=$(uname -r)
sudo install -d "$ORIGINSIGN_STORE/kernel"
sudo install -m 0644 "/boot/vmlinuz-$KVER" "/boot/initrd.img-$KVER" \
    "$ORIGINSIGN_STORE/kernel/"
```

Ubuntu 构建还使用宿主机 `/lib/modules/<KVER>`。openEuler 优先使用 `$ORIGINSIGN_STORE/rootfs/oerv_rootfs_backup.tar.gz` 或 `oex86_rootfs_backup.tar.gz`；没有本地备份时，按脚本配置尝试从远程 registry/release 获取，再回退到 Docker

### 配置签名工具

`sign-efi.sh` 支持三种方法：
  
| 方法 | 凭据与用途 |
|---|---|
| sbsign | sbsigntool、匹配的 PEM 私钥和证书；通常用于 Shim，也用于构建入口的 withkey 模式。追加签名并用 sbverify 检查。 |
| originsign-withkey | OriginSign、RSA PEM 私钥和匹配证书；支持对 EFI 文件签名并替换原签名。可用 --key、--cert 覆盖默认密钥。 |
| originsign-keyless | OriginSign、curl、sbattach、可访问的 Sigstore 服务及已初始化的 TUF 缓存；用于 GRUB 和 EFI 内核的远程签名。 |


有密钥模式默认读取 `$ORIGINSIGN_STORE/keys/DB.key` 和 `DB.crt`。远程签名时，把部署提供的端点配置和 TUF 缓存配置给执行构建的环境；

脚本通过 sudo env 启动时，需要显式传入这些变量，例如：
```bash
sudo env ORIGINSIGN_STORE="$ORIGINSIGN_STORE" \
    FULCIO_URL="$FULCIO_URL" REKOR_URL="$REKOR_URL" \
    ISSUER_URL="$ISSUER_URL" TUF_ROOT="$TUF_ROOT" \
    ./openeuler-x86.sh --signmode withoutkey
```
openEuler 获取 rootfs 时还可设置 `GITLAB_API`、`GITLAB_PROJECT`、`GITLAB_TOKEN`、`GITHUB_REPO`、`GITHUB_RELEASE_TAG`、`GITHUB_TOKEN`。

启用 --docker 强制走 Docker；镜像名可用 `DOCKER_RV_IMAGE` 或 `DOCKER_X86_IMAGE` 覆盖。

变量未设置时使用脚本默认值，若已有本地 rootfs 备份，则不需要从仓库下载，通过 Docker 构建镜像时需要 Docker 服务可用

### 构建系统镜像

在`image`目录运行，要求 root 权限以便创建 loop 分区、格式化和挂载镜像。


构建前可按所选方法单独预检签名依赖：
```bash
./sign-efi.sh --method sbsign --check
./sign-efi.sh --method originsign-withkey --check
./sign-efi.sh --method originsign-keyless --check
```

- withkey 是默认值，使用 sbsign 和 DB 密钥
- 使用远程签名时，将参数改为 `--signmode withoutkey`，并传入上一节的 Keyless 环境变量
- `--signmode` 支持空格或等号写法。openEuler 脚本另支持 `--docker`

#### openEuler riscv
```bash
sudo env ORIGINSIGN_STORE="$ORIGINSIGN_STORE" \
    ./openeuler-riscv.sh --signmode withkey
```
#### openEuler x86
```bash
sudo env ORIGINSIGN_STORE="$ORIGINSIGN_STORE" \
    ./openeuler-x86.sh --signmode withkey
```
#### Ubuntu x86
Ubuntu 还需要一组匹配的内核与 initrd，脚本会从 $ORIGINSIGN_STORE/kernel/ 读取：
```
KVER=$(uname -r)
sudo install -d "$ORIGINSIGN_STORE/kernel"
sudo install -m 0644 "/boot/vmlinuz-$KVER" "/boot/initrd.img-$KVER" \
    "$ORIGINSIGN_STORE/kernel/"
```
执行构建脚本：
```bash
sudo env ORIGINSIGN_STORE="$ORIGINSIGN_STORE" \
    ./ubuntu-x86.sh --signmode withkey
```


## 6. 启动 HTTPS 验签服务

无密钥启动前持久化运行 OriginSign Server 
`withkey` 模式可跳过本节。使用与镜像相同的 `ORIGINSIGN_STORE`、`TONGSUO_HOME`、`ORIGINSIGN_BIN` 即可

- Shim 中硬编码的验签 url: `https://10.0.2.2:8443/v1/verify/authenticode`。
- `10.0.2.2` 是 QEMU user networking 中"宿主机"的固定地址，因此 Server 只需监听 `127.0.0.1:8443`。
- `TLS_VERIFY_IP` 用于启动前检查证书 SAN，监听地址由 `HTTPS_HOST`/`HTTPS_PORT` 控制。

启动 OriginSign HTTPS Server 服务：
```bash
source "$ORIGINSIGN_STORE/keyless/sigstore/endpoints.env"
export TLS_CERT="$ORIGINSIGN_STORE/keys/tls/server.crt"
export TLS_KEY="$ORIGINSIGN_STORE/keys/tls/server.key"
export TLS_CA="$ORIGINSIGN_STORE/keys/tls/ca.crt"

LOG_LEVEL=debug TLS_VERIFY_IP=10.0.2.2 \
  bash client/scripts/start-osign-server.sh 2>&1 | tee "$ORIGINSIGN_STORE/logs/server.log"
```

启动器会先校验证书链与 SAN，再启动 gRPC/HTTP/HTTPS 监听，并在监听前用 `TUF_MIRROR`/`ROOT_JSON`/`TUF_ROOT` 初始化 TUF；初始化失败会直接退出。

健康检查：

```bash
curl --fail --noproxy '*' --cacert "$ORIGINSIGN_STORE/keys/tls/ca.crt" \
  --connect-to 10.0.2.2:8443:127.0.0.1:8443 https://10.0.2.2:8443/healthz
```

端口转发：
如果 Server 不在 QEMU 宿主机上，保持 Server 监听其本机 `127.0.0.1:8443`，在 QEMU 宿主机做 SSH 端口转发（`ssh -NT -o ExitOnForwardFailure=yes -L 127.0.0.1:8443:127.0.0.1:8443 user@server-host`）；或让 Server 监听客机可达地址，并同时修改 Shim 的编译期 URL、证书 SAN 与 VARS 中的 CA。三者必须配套。


## 7. 启动 QEMU 并验收

### 7.1 启动

| 目标 | 命令 | 磁盘 |
| --- | --- | --- |
| `RISC-V openEuler` | `./boot.sh --arch rv --os openEuler` | `images/openeuler-riscv.img` |
| `x86_64 openEuler` | `./boot.sh --arch x86 --os openEuler` | `images/openeuler-x86.img` |
| `x86_64 Ubuntu` | `./boot.sh --arch x86 --os ubuntu` | `images/ubuntu-x86.img` |

先追加 `--dry-run` 预览并核对制品路径：该模式只检查 CODE/VARS/磁盘存在、可读且非空，然后打印 QEMU 命令，不启动虚拟机，也不检查 QEMU 是否可用。

```bash
./boot.sh --arch rv --os openEuler --dry-run
```

- 正常启动时追加 `2>&1 | tee "$ORIGINSIGN_STORE/logs/boot.log"` 保留串口日志。
- `boot.sh` 使用临时 VARS 副本与磁盘快照，运行时写入、退出后丢弃；CODE 只读。SSH 默认转发到宿主机 `127.0.0.1:12055`（`SSH_PORT=0` 关闭）
- x86_64 自动选择 KVM（`/dev/kvm` 可写时）或 TCG；HTTPS 启动需要客机 CPU 提供 RDRAND，必要时用 `X86_ACCEL=tcg`

### 7.2 验收（无密钥模式）

验收看两个可观测事实，不要依赖串口里的调用点标签：

1. **客机进入 Linux**：串口出现 `Linux version`，随后出现发行版登录提示。
2. **Server 收到验签请求**：`server.log` 中出现 `Request to: POST /v1/verify/authenticode`。请求次数取决于 GRUB 的加载路径与固件原策略是否先接受制品；RISC-V openEuler 为 3 次，但次数本身不是判据。

```bash
grep -E 'Linux version|login:' "$ORIGINSIGN_STORE/logs/boot.log"
grep -Fc 'Request to: POST /v1/verify/authenticode' "$ORIGINSIGN_STORE/logs/server.log"
```

三个 Keyless 调用点：

| 调用点 | 被验证对象 |
| --- | --- |
| Shim 加载 GRUB（`handle_image`） | GRUB EFI |
| GRUB 通过 `shim_lock.Verify` 请求 Shim | GRUB 交给 Shim 的内核 |
| GRUB 调用固件 `LoadImage()`，安全策略转给 Shim | 同一内核的再次验证 |


### 7.3 退出与清理

- 退出 QEMU：先按 `Ctrl+a`，再按 `x`。运行时对 VARS 与磁盘的写入随临时副本/快照丢弃。
- 拆除 Sigstore：先停止 Server，再以部署账号在对应 `ORIGINSIGN_STORE` 下运行 `bash runtime-service/clean-all.sh`。脚本只删除该目录记录的 KinD 集群与转发进程，保留固件、镜像、清单缓存与日志。
- 清理后如需彻底移除 TUF 缓存：其实际位置由 `endpoints.env` 的 `TUF_ROOT` 决定（通常在 `$HOME/.originsign/<集群名>/tuf-cache-*`），按需手动删除；不要在仍要复用后端时删除。
- Sigstore 重建后（信任根变化或 Rekor 记录丢失），必须重新加载端点、初始化 TUF 并重签无密钥镜像。

---

## 环境变量速查

表中默认值来自各脚本。自定义镜像选项通过第 5 节的 `sudo env NAME="值"` 传入（例如 `DISK_SIZE=16G`）。`image`、`image_path`、`kver`、`IMAGE_TUF_ROOT` 是示例中的 Bash 变量，脚本读取的是参数或下表变量。

| 环节 | 变量 | 说明 |
| --- | --- | --- |
| 共用目录 | `ORIGINSIGN_STORE` | 绝对路径，固件/镜像/签名必填；`boot.sh`、`deploy-env.sh`、`sign-efi.sh` 默认用 `<项目根>/_store`。第 2 节构建必须用新目录（`edk2/`、`ovmf/` 为空） |
| 工具路径 | `PATH` | 需包含 Go、KinD、kubectl、yq、QEMU、sbsign/sbattach；镜像命令通过 `sudo env PATH="$image_path"` 指定 |
| 固件 | `ORIGINSIGN_EARLY_DHCP4_OFFER` | 默认 `FALSE`；需要在固件中启用早期 DHCPv4 Offer 时，在跑 `03` 前设为 `TRUE` |
| Shim 构建 | `ARCH`、`CROSS_COMPILE`、`COMPILER`、`VENDOR_CERT_FILE`、`ENABLE_SHIM_CERT`、`OVERRIDE_SECURITY_POLICY`、`KEYLESS_FIRST`、`ENABLE_SBSIGN`、`EFIDIR` | 按第 3 节作为 `make` 参数传入；RISC-V 的 `CROSS_COMPILE=riscv64-linux-gnu-` |
| Client 路径 | `TONGSUO_HOME`、`ORIGINSIGN_BIN`、`LD_LIBRARY_PATH` | `TONGSUO_HOME` 在构建 Client 前必填；`ORIGINSIGN_BIN` 建议用绝对路径（省略时从 `PATH` 找，签名入口再尝试 `<store>/bin/originsign`）；直接运行 CLI 时把 `$TONGSUO_HOME/lib` 加入 `LD_LIBRARY_PATH`（启动器与签名入口在设置 `TONGSUO_HOME` 时会自行加入） |
| Client 构建 | `BUILD_JOBS`、`GOMAXPROCS`、`GOBIN`、`GOFLAGS`、`CGO_CFLAGS`、`CGO_LDFLAGS` | `BUILD_JOBS` 默认 `2`；`GOMAXPROCS` 默认等于并发数；其余影响 Go 工具目录与编译参数 |
| Sigstore 部署 | `CLUSTER_NAME`、`GATEWAY_BIND_IP`、`GATEWAY_PORT`、`KIND_CPUS` | 默认 `sigstore-boot-lab`、`127.0.0.1`、`18080`、`2`。并行部署时三者的组合必须互不相同；网关不能绑定 `0.0.0.0` |
| Sigstore 端点 | `FULCIO_URL`、`REKOR_URL`、`ISSUER_URL`、`CTLOG_URL`、`TSA_URL`、`FULCIO_GRPC_URL` | 由 `endpoints.env` 导出（`FULCIO_GRPC_URL` 只有 `host:port`，无 scheme）。无密钥签名需要 Fulcio、Rekor 与令牌端点；`GETTOKEN_URL` 可覆盖 `ISSUER_URL`；健康检查还会访问 CTLog、TSA |
| TUF | `ROOT_JSON`、`TUF_MIRROR`、`TUF_ROOT` | 由 `endpoints.env` 导出：初始信任根文件、镜像 URL、当前账号的可写缓存。root 镜像签名时把 `TUF_ROOT` 设为第 5 节初始化的缓存 |
| 代理例外 | `NO_PROXY`、`no_proxy` | `endpoints.env` 把 `.svc` 加入例外；通过 `sudo env` 传给 root 签名进程 |
| 镜像 | `DISK_SIZE`、`TMPDIR`、`ROOTFS_SHA256` | 默认 `12G`、`/tmp`；`ROOTFS_SHA256` 可选，仅校验 openEuler 的 rootfs 备份（Ubuntu 不读取） |
| openEuler 下载 | `GITLAB_API`、`GITLAB_PROJECT`、`GITLAB_TOKEN`、`GITHUB_REPO`、`GITHUB_RELEASE_TAG`、`GITHUB_TOKEN` | GitLab API 默认 `https://code.osssc.ac.cn/api/v4`；项目与令牌都设置时才尝试 GitLab。GitHub 默认 `tearizz/sbenv`、`v1.0.0` |
| openEuler 容器 | `DOCKER_RV_IMAGE`、`DOCKER_X86_IMAGE` | 默认 `openeuler/openeuler:24.03-lts-sp1`、`hub.oepkgs.net/openeuler/openeuler:24.03-lts`；`--docker` 强制使用，amd64 宿主运行 RISC-V 容器需要 binfmt |
| Ubuntu 来源 | `UBUNTU_SUITE`、`UBUNTU_MIRROR` | 默认 `jammy`、`http://archive.ubuntu.com/ubuntu` |
| HTTPS 信任 | `TLS_CERT`、`TLS_KEY`、`TLS_CA`、`TLS_VERIFY_IP` | 前三项必填，指向第 6 节文件；设置 `TLS_VERIFY_IP` 时启动器校验证书 SAN 与 OpenSSL 安全级别。启动器还强制要求 Fulcio、Rekor 与三个 TUF 变量，并导出 `VERIFY_CERT=true`、`AUDIT_REKOR=true` |
| HTTPS 监听 | `HTTPS_HOST`、`HTTPS_PORT`、`HTTP_PORT`、`GRPC_PORT`、`LOG_LEVEL` | 默认 `127.0.0.1`、`8443`、`28083`、`29090`、`info`；HTTP/gRPC 监听地址固定为 `127.0.0.1`。验收时设 `LOG_LEVEL=debug` |
| QEMU 制品 | `BOOT_CODE`、`BOOT_VARS`、`BOOT_DISK` | 分别覆盖当前架构的固件 CODE、VARS 与磁盘路径 |
| QEMU 运行 | `SSH_PORT`、`X86_ACCEL`、`RISCV_CPU` | SSH 默认转发到 `127.0.0.1:12055`，`0` 关闭；`X86_ACCEL` 取 `kvm` 或 `tcg`（默认自动探测）；RISC-V 默认 `rva23s64,sv39=on,zkr=true,zbb=on,zknh=on` |
