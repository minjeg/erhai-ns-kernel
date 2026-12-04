# erhai-ns-kernel

OnePlus Pad 2 Pro (erhai / OPD2413, SM8750) LineageOS 24.0 内核构建，额外开启
`CONFIG_PID_NS` / `CONFIG_IPC_NS` / `CONFIG_USER_NS`（以及 Droidspaces/容器所需的
`SYSVIPC`、`POSIX_MQUEUE`、`DEVTMPFS`、`TMPFS_XATTR`、`TMPFS_POSIX_ACL`）。

GKI 的 `SYSVIPC` 需要打 KABI padding 补丁，否则厂商模块会因结构体偏移变化拒绝加载。
补丁在 `patches/0001-sysvipc-kabi.patch`，构建前会自动应用。

## 目录

- `build.env`：内核 / modules / devicetrees 的 commit、目标 release
- `config/erhai.config`：从设备 stock 内核 `/proc/config.gz` 提取后再加 namespace 选项
- `patches/`：KABI 补丁
- `scripts/after-ota.sh`：OTA 后一键重新构建 / 校验 / 重打包 / 刷入
- `tools/verify_crc.py`：用新内核的 `Module.symvers` 对比设备 `/vendor_dlkm` 模块

## 每次 LineageOS OTA 之后

先正常更新并重启（OTA 会覆盖 boot，命名空间会消失，`su` 仍在），
然后在 Termux 里执行：

```bash
cd ~/src/erhai-ns-build
git pull

# 准备 + 云编译 + 校验 CRC + 重打包，但不刷入
bash scripts/after-ota.sh

# 确认无误后刷入当前 slot 的 boot 分区（不会自动 reboot）
bash scripts/after-ota.sh --flash

# 同时把 stock / 新 boot 备份上传到 FTP
FTP_URL=ftp://10.85.241.141:2121/erhai-kernel-backup \
  bash scripts/after-ota.sh --flash --upload
```

脚本会：

1. 从设备读取 `uname -r` 和 `ro.build.date.utc`，得到内核版本、commit、Lineage 分支、当前 slot
2. 读取 `/proc/config.gz`，只覆盖 namespace 相关选项，写入 `config/erhai.config`
3. 按 ROM 构建时间解析 modules / devicetrees 的 commit，更新 `build.env`
4. commit + push 并触发 GitHub Actions
5. 下载产物，检查内嵌的 release 字符串
6. 复制 `/vendor_dlkm/lib/modules`，逐项比对 `Module.symvers`：
   - `module_layout` 必须一致
   - 所有共享导出符号 CRC 必须为 0 不匹配
   - vmlinux 未导出但由其它厂商模块导出的符号会自动排除
7. 用当前 boot 的 header 重新打包 `new_boot.img` 并校验
8. 只有 `--flash` 才写入 `boot<slot>`，写后回读 SHA256 校验

`--prepare-only` 只更新配置/`build.env`，不编译；`--run-id <id>` 复用已触发的
Actions run，不重新构建。

## 依赖（Termux）

```bash
pkg install git gh python3 binutils curl
# magiskboot：从 Magisk APK 里取 lib/arm64-v8a/libmagiskboot.so 到 ~/.local/bin/magiskboot
export MAGISKBOOT=~/.local/bin/magiskboot
```

需要 KernelSU/Magisk 提供的 `su` 可用（默认命令 `su`，可用 `SU=` 覆盖），
无需 adb 或无线调试。普通用户执行脚本，只有设备侧特权操作通过 `su -c` 运行。

## 注意

- **不要**在 OTA 后直接刷旧的 `new_boot.img`：内核 commit、version 或厂商模块变了会造成
  vermagic/CRC 不匹配。必须像上面这样重新构建并跑 CRC 预检。
- `--flash` 不会自动重启；重启会杀掉 Termux 里的会话，请手动重启。
- 建议保留一份 stock boot 备份（脚本会备份到 workdir 并可在 `--upload` 时上传 FTP）。
  起不来时用电脑 `fastboot flash boot boot_stock.img` 回刷。
- 如果 KABI 补丁在新内核上应用失败，或 CRC 预检失败，脚本会中止，不会写入任何分区。
