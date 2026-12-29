# steamos-nvidia-usb-macos

在 Apple Silicon Mac 上一条命令构建 [28allday/steamos-nvidia-installer](https://github.com/28allday/steamos-nvidia-installer) 的 NVIDIA 版 SteamOS USB 安装镜像，并把它安全地刷进 U 盘。

> **English summary**: A macOS (Apple Silicon) wrapper that builds the NVIDIA-patched SteamOS recovery image from 28allday/steamos-nvidia-installer inside an Arch Linux ARM [Lima](https://lima-vm.io/) VM (x86_64 chroot through Rosetta), downloads Valve's official SteamOS recovery image, and flashes + verifies the result on a USB drive. See [docs/NOTES.md](docs/NOTES.md) for the macOS-specific findings (Rosetta chroot, TCC / Full Disk Access, Spotlight metadata in the FAT `efi-A` partition).

它会自动完成这些事：

1. 用 Lima 创建/启动一台 **Arch Linux ARM 虚拟机**（`vz` + Rosetta，4 CPU / 8 GiB / 80 GiB，aarch64）。
2. 从 Valve 官方服务器**下载 SteamOS 恢复镜像**（多连接分片断点续传 + sha256 校验）。
3. 在虚拟机里解压镜像、克隆上游项目，并自动打一个 **arm64/Rosetta 兼容补丁**（chroot 里挂载 `/proc`），然后运行 `steamos-nvidia-installer.sh`。
4. 把成品 `*-nvidia-usbinstall.img` 拷回 Mac。
5. `flash` 子命令：校验目标是可写的**外置整盘** → 确认 → `dd` 写入 → 清理 macOS 自动写入 `efi-A` 分区的 Spotlight 元数据 → **回读逐字节校验** → 弹出 U 盘。

## 为什么需要它

`steamos-nvidia-installer` 需要 Linux + root：用 loop 设备挂载 SteamOS 镜像，在 x86_64 chroot 里编译 NVIDIA 内核模块。在 Apple Silicon Mac 上直接做有三道坎，本项目都处理好了：

| 问题 | 解决 |
|---|---|
| Mac 上没有 Linux | Lima 起 Arch Linux ARM 虚拟机 |
| SteamOS 里的工具链是 x86_64 | Rosetta 的 binfmt_misc 透明运行 `.ko` 编译、`pacman`、`depmod` 等 |
| Rosetta 在 chroot 里需要 `/proc`，上游脚本没给镜像 rootfs 挂 | `lima/patch-installer.py` 自动补上（幂等；x86_64 主机无副作用） |
| macOS TCC 拦截写 `/dev/rdisk*`（root 也报 `Operation not permitted`） | 无 TTY 时自动交给 Terminal.app（通常已有「完全磁盘访问权限」）执行 |
| macOS 写完盘会自动挂载 FAT 的 `efi-A` 并写 `.Spotlight-V100` / `.fseventsd` | 清理这两个目录，校验时对比「除该 FAT 分区外的全部字节」 |

## 环境要求

- macOS 13+，Apple Silicon（M 系列）
- [Lima](https://lima-vm.io/)：`brew install lima`（测试版本 1.2.1）
- `curl`、`python3`、`shasum`（macOS 自带；`python3` 需要 Xcode Command Line Tools：`xcode-select --install`）
- 磁盘空间：首次约 30 GB（主机约 12 GB + 虚拟机约 25 GB 稀疏盘）
- 目标 PC：NVIDIA **RTX 20 系（Turing）及以上**，UEFI 启动，**关闭 Secure Boot**，U 盘 ≥ 16 GB

## 快速开始

```bash
git clone https://github.com/heineiuo/steamos-nvidia-usb-macos.git
cd steamos-nvidia-usb-macos

# 1) 构建（首次：下载 Arch ARM 云镜像 ~255 MiB + SteamOS 镜像 3.1 GiB，
#    并在 Rosetta 下编译 NVIDIA 内核模块；M1 上全程约 20–30 分钟。
#    之后复用缓存重跑约 2–5 分钟）
./steamos-nvidia-usb-macos.sh build

# 成品：~/Downloads/steamos/steamdeck-oobe-repair-20260707.10-3.8.14-nvidia-usbinstall.img

# 2) 插入 U 盘，查看卷名（或 `diskutil list external physical` 找 /dev/diskN）
ls /Volumes

# 3) 刷写（会要求输入 YES 确认；在终端里运行会用 sudo 提示输入 Mac 密码）
./steamos-nvidia-usb-macos.sh flash --volume YOUR_USB_NAME
# 或显式指定整盘设备：
./steamos-nvidia-usb-macos.sh flash --disk /dev/disk4
```

`flash` 写完后会重新从 U 盘读取并与镜像比对，打印 `OK: ...` 并自动弹出 U 盘；现在可以拔下插到目标 PC 上了。

### 在 IDE / 自动化 agent 里运行

在非交互环境（没有 TTY）里执行 `flash`/`verify` 时，脚本会自动生成一个 `.command` 文件并用 `open -a Terminal` 打开：**在 Terminal 窗口里输入一次 Mac 密码**即可，脚本会等它跑完并把日志和退出码回显到当前终端。这样做的原因是 macOS 的 TCC 会把 `dd` 的 raw disk 访问归因到「责任进程」，而 Terminal.app 通常已有完全磁盘访问权限。

## 命令

| 命令 | 说明 |
|---|---|
| `build [--force] [上游安装脚本选项...]` | 构建镜像。除 `--force` 外的选项原样传给 `steamos-nvidia-installer.sh`，例如 `--driver 580`、`--grow-rootfs`、`--trim-cuda`、`--skip-sigcheck`、`--hold-updates`。`--force` 重新构建已存在的成品 |
| `flash --disk /dev/diskN \| --volume NAME [--yes] [--image PATH] [--no-verify] [--no-eject]` | 刷写 + 清理 + 回读校验 + 弹出。`--yes` 跳过确认（非交互必需） |
| `verify --disk /dev/diskN [--image PATH]` | 只读校验已刷写的 U 盘（需 root / 完全磁盘访问权限，同样会自动走 sudo 或 Terminal） |
| `shell` | 进入构建虚拟机 |
| `stop` | 停止虚拟机（`limactl delete archlinux` 可彻底删除；`rm -rf ~/Downloads/steamos/.cache` 清缓存） |

环境变量（都可选）：

| 变量 | 默认 |
|---|---|
| `STEAMOS_DATA_DIR` | `~/Downloads/steamos`（镜像、日志、`.run/`、`.cache/`） |
| `STEAMOS_LIMA_INSTANCE` | `archlinux` |
| `STEAMOS_IMAGE_NAME` / `STEAMOS_IMAGE_URL` / `STEAMOS_IMAGE_SIZE` / `STEAMOS_IMAGE_SHA256` | 锁定的官方 3.8.14 恢复镜像（见 `lib/common.sh`） |
| `STEAMOS_ARCH_IMAGE_URL` | SuperGregM/archlinux-arm-lima 最新 aarch64 云镜像 |

换 SteamOS 版本：到 <https://steamdeck-images.steamos.cloud/recovery/> 找新的 `steamdeck-oobe-repair-*.img.bz2`，设置上面四个变量（size/sha256 可用文件大小与 `shasum -a 256` 算出）。

## 构建产物（本次实测）

- SteamOS 恢复镜像：`steamdeck-oobe-repair-20260707.10-3.8.14.img.bz2`
  - 3,357,999,306 字节，sha256 `4254ee02ec34ae8add9aceef1881a2ce675a9d0176171df92e0eaa1bf014c594`
  - 解压后 `8,120,172,544` 字节
- NVIDIA 驱动：`nvidia-open (DKMS) 620.85.02-1`（默认 `--driver latest` 时解析到的 Arch 版本），针对 SteamOS 内核 `6.16.12-valve24.4-1-neptune-616-gfe145653a794` 编译
- 成品：`steamdeck-oobe-repair-20260707.10-3.8.14-nvidia-usbinstall.img`，`8,120,172,544` 字节（sha256 见 `build` 输出）
- 更新策略：默认 self-healing（Steam 内更新后自动为新槽位重编驱动）
- 写入驱动后 rootfs 剩余空间约 210 MB（上游脚本检查通过；如果以后空间吃紧可 `build --force --grow-rootfs` 或 `--trim-cuda`）

测试环境：macOS 27.3.1、Apple M1 / 16 GB、Lima 1.2.1（`vz`）、Arch Linux ARM 内核 `7.4.0-4-aarch64-ARCH`。

## `flash` 的安全检查

- 只接受**整盘** `/dev/diskN`（拒绝 `disk4s1` 这类分区）或 `/Volumes/<NAME>` 解析出的整盘
- `diskutil info` 必须是 `Whole: Yes`、`Device Location: External`、`Media Read-Only: No`——内置盘永远会被拒绝
- 镜像大小不得超过 U 盘容量
- 打印目标盘、容量、型号、镜像路径与 sha256，需要输入 `YES` 确认（非交互必须显式 `--yes`）
- 写入前先探测 raw disk 访问权限（TCC 被拒会提前报错并给出授权指引，而不是写到一半失败）

## 已知限制

- 仅在 **Apple Silicon** + macOS 27.3.1 + Lima 1.2.1 上验证过。
- 上游 `steamos-nvidia-installer.sh` 改动后，`lima/patch-installer.py` 的锚点可能匹配不到：会**报错退出**并提示更新补丁，不会静默产出坏镜像。
- Rosetta 下 DKMS 编译约 15 分钟（原生 x86_64 约 10–20 分钟），整个首次构建约 20–30 分钟，属正常现象。
- 若你的 Mac 没有给 Terminal.app 开完全磁盘访问权限，首次 `flash` 会提示去「系统设置 → 隐私与安全性 → 完全磁盘访问权限」打开。

## 目录结构

```
steamos-nvidia-usb-macos.sh   入口：build / flash / verify / shell / stop
lib/common.sh                 配置（镜像版本/sha256/路径）、校验、磁盘检查、TCC 提示
lib/download.sh               多连接断点续传下载 + sha256 校验
lib/verify_flash.py           回读校验（整盘哈希 / 排除被 macOS 动过的 FAT 分区）
lima/archlinux-arm.yaml       Lima 模板（Arch Linux ARM + vz + Rosetta）
lima/provision.sh             VM 内一次性准备（升级系统 + 构建依赖）
lima/run-build.sh             VM 内：解压、克隆上游、打补丁、运行安装脚本
lima/patch-installer.py       给上游脚本的 arm64/Rosetta chroot 补丁
docs/NOTES.md                 踩坑记录（Rosetta、TCC、Spotlight、GPT 校验…）
```

## 声明

本项目只是把 Valve 官方的镜像下载地址和上游开源脚本串起来，**不重新分发** Valve 或 NVIDIA 的任何内容。与 Valve、NVIDIA、28allday 均无关联。MIT License。
