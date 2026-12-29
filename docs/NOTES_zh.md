# Notes — 踩坑与原理记录

[English](NOTES.md) | **简体中文**

这份文档记录把 `28allday/steamos-nvidia-installer` 搬到 macOS（Apple Silicon）时实际遇到的现象与解决办法，数据来自 2026-12-29 在 macOS 27.3.1 / Apple M1 / 16 GB 上的一次完整实测。

## 1. 虚拟机：为什么是 Arch Linux ARM + vz + Rosetta

- 上游脚本要 Linux + root（loop 设备、mount、overlayfs、chroot），Mac 上没有。
- 备选方案是用 QEMU TCG 跑完整 x86_64 虚拟机（原生 chroot，无需 Rosetta），但 NVIDIA 内核模块编译在 TCG 下会慢到不可用；SteamOS 镜像里只有用户态是 x86_64，用 **aarch64 虚拟机 + Rosetta binfmt** 是快得多的路。
- Lima 自带 `template://archlinux` 在 aarch64 上指向 2022 年的 `mcginty/arch-boxes-arm` 云镜像。实测在 `vz` 下实例启动后立即停止（`vz driver state stopped`，`serialv.log` 为空）。
- 改用 [SuperGregM/archlinux-arm-lima](https://github.com/SuperGregM/archlinux-arm-lima) 每月构建的 Arch Linux ARM aarch64 云镜像（cloud-init + sshd + systemd-networkd），在 `vz` 下 20 多秒启动完成。
- Lima 1.2.1 自带下载器下载 GitHub release 时中途报 `unexpected EOF`，所以脚本先用 `curl -C - --retry` 把云镜像下到本地，再让 Lima 从本地路径加载。
- Lima 第一次 `limactl create` 会顺带下载 nerdctl（用于 containerd 集成）；本项目不用容器，可以忽略。

虚拟机配置（`lima/archlinux-arm.yaml`）：`cpus: 4`、`memory: 8GiB`、`disk: 80GiB`、`vmType: vz`、`rosetta: {enabled: true, binfmt: true}`、默认挂载（`~` 只读 + `/tmp/lima` 可写）。

## 2. Rosetta 与 chroot 里的 `/proc`

Lima 在配有 `--rosetta` 的 vz 实例里注册 binfmt：

```
$ cat /proc/sys/fs/binfmt_misc/rosetta
enabled
interpreter /mnt/lima-rosetta/rosetta
flags: OCF
offset 0
magic 7f454c4602010100000000000000000002003e00
```

- 在 VM 里直接运行 x86_64 静态 busybox：正常（打印 `x86_64`）。
- 在 overlayed 的构建 chroot 里跑 `pacman` / `gcc` / `dkms`：正常——因为上游脚本给 overlay chroot 挂了 `/proc`、`/sys`、`/dev`。
- 但上游脚本最后对**镜像 rootfs 本身**（`$MNT`，没有挂 `/proc`）执行：

  ```
  chroot "$MNT" depmod "$KVER"
  chroot "$MNT" ldconfig
  chroot "$MNT" systemctl enable ...
  chroot "$MNT" readlink -f /usr/bin/steam
  ```

  第一个 `chroot "$MNT" depmod` 立即失败：

  ```
  rosetta error: Unable to open /proc/self/exe: 2
   ./steamos-nvidia-installer.sh: line 551: 28591 Trace/breakpoint trap (core dumped) chroot "$MNT" depmod "$KVER"
  ```

- 最小复现：只有静态 x86_64 busybox 的 chroot 里，不挂 proc → 同样报错（退出码 133/SIGTRAP）；`mount -t proc proc $ROOT/proc` 之后 → 正常。
- 所以 `lima/patch-installer.py` 做两处插入（在 `log "Running depmod + ldconfig in the image"` 之后给它挂 `proc`/`sys`/`dev`，在 `btrfs property set "$MNT" ro true` 之前卸载），幂等，且在 x86_64 主机上无副作用。
- 踩坑：挂载 `$MNT/dev`、`$MNT/sys` 用 `mount --rbind` + `--make-rslave`，清理时用 `umount -R`（和上游 overlay chroot 的清理一致）。
- 上游脚本的 resume 逻辑（overlay upper 里已有 nvidia.ko、`pacman -Q nvidia-utils` 版本匹配）在修复后重跑时生效，第二次运行直接跳过 15 分钟的 DKMS 编译。

### 实际耗时（Rosetta，M1，4 vCPU）

| 阶段 | 时间 |
|---|---|
| 拉取/安装 nvidia 包（约 490 MB）+ 镜像 glibc 扫描 | 1–2 分钟 |
| chroot keyring + headers + dkms 安装 | ~1 分钟 |
| DKMS 编译 nvidia-open 620.85.02（其中内核 conftest 检查约 300 秒，约 1 项/秒） | ~15 分钟 |
| 拷贝驱动 payload（约 1.6 GB 写入 btrfs zstd） | 1–2 分钟 |
| 打补丁/收尾/校验 | <1 分钟 |
| 第二次运行（复用 overlay，仅拷贝 + payload） | ~2.5 分钟 |

## 3. macOS TCC：「Operation not permitted」写 `/dev/rdisk*`

现象：即使以 root 运行，写 U 盘仍失败：

```
dd: /dev/rdisk4: Operation not permitted
```

排查记录：

- `python3` 在 root 下对 `/dev/rdisk4`、`/dev/disk4` 的 `O_RDONLY` / `O_WRONLY` / `O_RDWR` 全部 `EPERM`——连只读都不行。
- 统一日志给出真正原因（`/usr/bin/log show --info`）：

  ```
  kernel: System Policy: Python(45921) deny(1) file-read-data /dev/rdisk4
  kernel: System Policy: Python(45921) deny(1) file-write-data /dev/rdisk4
  kernel: System Policy: dd(45931) deny(1) file-read-data /dev/rdisk4
  kernel: System Policy: dd(45931) deny(1) file-write-data /dev/rdisk4
  ```

  即 TCC 的 System Policy，而不是 Unix 权限位（用户不在 `operator` 组只影响非 root 的 `EACCES`）。
- 通过 `osascript` 的 `do shell script ... with administrator privileges` 拿到的 root 进程同样被拒：TCC 按「责任进程」（发起请求的 app，而不是 binary）判定。
- 查 TCC 数据库（`/Library/Application Support/com.apple.TCC/TCC.db`，系统库）中 `kTCCServiceSystemPolicyAllFiles` 的授权，发现 **`com.apple.Terminal` 已是 allowed（auth_value=2）**。
- 于是把同一段 `sudo dd ...` 放进 **Terminal.app** 窗口里跑：成功。日志显示 `id` 为 `uid=0(root)`，`/dev/rdisk4` 的 `RDONLY/WRONLY/RDWR` 全部 OK。
- 另外一个 TCC 坑：root 子进程读 `~/Downloads/...img` 也报 `Operation not permitted`（Downloads 是受保护目录）。解决：`cp -c`（APFS clone，瞬间且不占额外空间）到 `/Users/Shared/` 之后再写。（本项目里由 Terminal 里的 root 脚本直接读 `~/Downloads` 不会被拦，因为 Terminal 有 Full Disk Access；这里仅作记录。）

实现（`steamos-nvidia-usb-macos.sh` 的 `root_or_terminal`）：有 TTY 时 `exec sudo`；没有 TTY（IDE/agent）时生成一个 `.command` 用 `open -a Terminal` 打开，等待它的 rc 文件并把 `tee` 的日志回显到当前终端。若 Terminal 也没权限（其他机器），脚本会探测并提示去「系统设置 → 隐私与安全性 → 完全磁盘访问权限」授权。

## 4. 写完盘后整盘 sha256 不一致（Spotlight 元数据）

- `dd` 报告 `8120172544 bytes transferred in 343.642132 secs (23629735 bytes/sec)`，退出码 0；分区表已是 SteamOS 布局（esp / efi-A / rootfs-A / var-A / home + 22.9 GB 空闲）。
- 但回读前 8,120,172,544 字节的 sha256 与镜像不同。
- 原因：写完后 macOS 的 DiskArbitration 自动挂载了 `efi-A` 分区（`/dev/disk4s2`，卷名 `efi`，FAT32，`mount` 显示 `fskit` 文件系统驱动），Spotlight / fseventsd 立刻写入了 `.Spotlight-V100/` 和 `.fseventsd/`。
- 处理后验证：
  - 原 efi 分区里的 6 个文件（`EFI/steamos/grub.cfg`、`EFI/steamos/grubx64.efi`、`SteamOS/partsets/{A,all,self,shared}`）sha256 与镜像里 `efi-A` 分区中的文件逐一相同；
  - 删除 `.Spotlight-V100`、`.fseventsd` 并 `diskutil unmountDisk force`；
  - 以 64 MiB（含 GPT + esp）与 `[192 MiB, 末尾)`（rootfs-A + var-A + home）两个区间分别计算 sha256，U 盘与镜像完全一致。
- 分区偏移（从镜像 GPT 解析，`lib/verify_flash.py` 也是同样解析）：

  | # | 名称 | 起始字节 | 大小 | 类型 |
  |---|---|---|---|---|
  | 1 | esp | 17,408 | 67,091,456 | EFI System |
  | 2 | efi-A | 67,108,864 | 134,217,728 | Microsoft Basic Data (FAT32) |
  | 3 | rootfs-A | 335,544,320 | 5,368,709,120 | Linux x86-64 root (btrfs) |
  | 4 | var-A | 5,704,253,440 | 268,435,456 | Linux /var |
  | 5 | home | 5,972,688,896 | 2,147,466,752 | Linux /home (ext4) |

- `lib/verify_flash.py` 的逻辑：先比整盘 sha256；不一致时，只对「长得像 FAT 的 GPT 分区」尝试排除该分区对比其余全部字节（`flash` 会把清理过的分区号作为 `--exclude` 提示传进去，避免多扫几遍 8 GB）。通过则打印说明。

## 5. 其他

- **loop 设备 AUTOCLEAR**：脚本跑完 `losetup -d /dev/loop0` 返回 0，但 `losetup -l` 仍显示 `AUTOCLEAR 1` 且 backing file 为 `(deleted)`；VM 重启后自动释放，不影响使用。
- **Arch Linux ARM 云镜像的 keyring**：月度镜像的 keyring 可能过期。`lima/provision.sh` 先临时关签名校验装最新 `archlinuxarm-keyring`，`pacman-key --init && --populate`，再 `pacman -Su`，最后恢复 `pacman.conf`；升级内核后脚本会重启一次 VM。
- **下载**：Valve 的 `steamdeck-images.steamos.cloud` 支持 Range。单连接中途会断（`curl: (18) end of response with ... bytes missing`），改用 6 条连接按剩余区间分片 + 各自断点续传；最终校验 size 与 sha256。
- **`limactl copy`**：8.1 GB 镜像从 VM 拷回主机约 40 秒（约 200 MB/s）。
- **`log` 是 zsh 内建命令**：在 zsh 里要写 `/usr/bin/log show ...` 才能看统一日志（踩过）。
