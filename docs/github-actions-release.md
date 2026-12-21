# GitHub Actions 自动编译、发布 Release 与 U60 Pro 快速安装/更新指南

本仓库已配置 GitHub Actions 自动构建工作流 [build-and-release.yml](../.github/workflows/build-and-release.yml)，每次推送到 `main` 分支（或在 Actions 页面手动触发）时，都会自动完成：

1. 解密你提交的加密原厂 WCN7850 无线固件；
2. 全量源码编译 OpenWrt 25.12.6 + 主线 Linux 7.3.9 + 双槽刷机包；
3. 自动创建 **GitHub Release**（附带 `u60-install.sh`、`mwrt-u60pro-7.3.9-installer.tar.gz`、`.sha256`、`release-info.json`）；
4. 自动强制更新 **`release` 分支**（仅包含最新版的 `u60-install.sh`、`.sha256`、`release-info.json` 和安装说明 `README.md`，保持分支轻量且链接固定）。

---

## 首次配置步骤（只需做一次）

### 1. 在 GitHub 仓库启用 Actions

进入你的 fork 仓库页面 `https://github.com/wttop/Mwrt-Mu5250/actions`，如果提示 Fork 仓库默认禁用 Actions，点击 **I understand my workflows, go ahead and enable them** 即可。

### 2. 从你自己的 U60 Pro 导出原厂无线固件

在运行中兴原厂系统的 U60 Pro 的 SSH / WebSSH（`root`）终端执行：

```sh
tar -czf /tmp/u60-fw.tar.gz -C / \
  firmware/image/kiwi/amss20.bin \
  firmware/image/kiwi/phy_ucode20.elf \
  firmware/image/kiwi/bdwlan.elf \
  firmware/image/kiwi/regdb.bin \
  lib/firmware/regulatory.db
```

然后将 `/tmp/u60-fw.tar.gz` 下载到你的电脑（例如通过 `scp root@192.168.0.1:/tmp/u60-fw.tar.gz .` 或 WebSSH 下载）。

### 3. 加密固件文件并放入 `firmware/u60-fw.tar.gz.enc`

- **在 Git Bash / WSL / Linux / macOS 中**：
  ```bash
  ./scripts/encrypt-stock-firmware.sh /path/to/u60-fw.tar.gz
  ```
- **在 Windows PowerShell 中**（如果已安装 Git for Windows，自带 `openssl`）：
  ```powershell
  mkdir -Force firmware
  & "C:\Program Files\Git\usr\bin\openssl.exe" enc -aes-256-cbc -pbkdf2 -iter 100000 -salt `
    -in .\u60-fw.tar.gz `
    -out .\firmware\u60-fw.tar.gz.enc
  ```

> 记住你输入的加密密码（建议使用随机强密码）。

### 4. 在 GitHub 仓库配置解密密码 Secret

1. 打开 `https://github.com/wttop/Mwrt-Mu5250/settings/secrets/actions`
2. 点击 **New repository secret**
3. **Name** 填：`U60_FW_PASSPHRASE`
4. **Secret** 填：第 3 步使用的加密密码
5. 点击 **Add secret**

### 5. 提交加密固件并推送到 `main`

```bash
git add .github/workflows/build-and-release.yml scripts/encrypt-stock-firmware.sh docs/github-actions-release.md firmware/u60-fw.tar.gz.enc
git commit -m "ci: add automated build and release workflow"
git push origin main
```

推送后，GitHub Actions 会自动开始首次编译（首次无缓存预计约 40–70 分钟，后续命中下载缓存会更快）。完成后会自动生成新的 Release 并更新 `release` 分支。

---

## 在 U60 Pro 上快速安装与一键更新

无论设备当前处于 **中兴原厂系统（首次安装）** 还是 **已安装的 Mwrt 系统（保配置无损升级）**，只需在 U60 Pro 的 SSH / WebSSH（`root`）终端中运行以下命令即可：

### 方式 1：GitHub 直连（始终安装 `release` 分支最新版）

```sh
curl -fSL https://raw.githubusercontent.com/wttop/Mwrt-Mu5250/release/u60-install.sh | sh
```

或通过 GitHub Releases 最新链接：

```sh
curl -fSL https://github.com/wttop/Mwrt-Mu5250/releases/latest/download/u60-install.sh | sh
```

### 方式 2：国内网络通过 GitHub 加速代理安装 / 更新

将下面的 `https://gh-proxy.com/` 替换为你当前可用的 GitHub 代理前缀：

```sh
curl -fSL https://gh-proxy.com/https://raw.githubusercontent.com/wttop/Mwrt-Mu5250/release/u60-install.sh \
  | sh -s -- --base-url https://gh-proxy.com/https://github.com/wttop/Mwrt-Mu5250/releases/latest/download
```

### 方式 3：静默自动更新（不等待交互确认）

追加 `-y` 参数即可：

```sh
curl -fSL https://raw.githubusercontent.com/wttop/Mwrt-Mu5250/release/u60-install.sh | sh -s -- -y
```

### 同步上游原仓库更新

以后当上游 `Jack-bin183/Mwrt-Mu5250` 有新提交时，直接在 GitHub 仓库页面点击 **Sync fork -> Update branch**，推送到 `main` 后就会自动触发重新编译并发布新版 Release！
