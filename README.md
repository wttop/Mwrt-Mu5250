## Mwrt 7.3.9 for ZTE U60 Pro (MU5250) — `v7.3.9-20261225-2337-c3bb604`

- **提交**: `c3bb604e3c2f49c5ced40b2ef69d94cc9cf0eac9` (chore: sync upstream Jack-bin183/Mwrt-Mu5250 (1bfe091))
- **构建时间 (UTC)**: `2026-12-25T23:40:25Z`
- **安装包 SHA-256**: `03d0bb7c288173e34e27a1a8692c34715b2509e836405da9a770c02e0fa215ce`

### 快速安装 / 保配置无损升级（在 U60 Pro 的 SSH / WebSSH 中以 root 执行）

**方式 1：GitHub 直连一键安装 / 更新（推荐）**
```sh
curl -fSL https://github.com/wttop/Mwrt-Mu5250/releases/download/v7.3.9-20261225-2337-c3bb604/u60-install.sh | sh
```
（或始终安装最新版：`curl -fSL https://raw.githubusercontent.com/wttop/Mwrt-Mu5250/release/u60-install.sh | sh`）

**方式 2：通过 GitHub 镜像加速（国内网络推荐，将 `https://gh-proxy.com/` 替换为你可用的镜像前缀）**
```sh
curl -fSL https://gh-proxy.com/https://github.com/wttop/Mwrt-Mu5250/releases/download/v7.3.9-20261225-2337-c3bb604/u60-install.sh | sh -s -- --base-url https://gh-proxy.com/https://github.com/wttop/Mwrt-Mu5250/releases/download/v7.3.9-20261225-2337-c3bb604
```

**方式 3：离线下载后本地刷入**
将 `u60-install.sh` 和 `mwrt-u60pro-7.3.9-installer.tar.gz` 上传到 U60 Pro 的 `/tmp/` 目录后执行：
```sh
sh /tmp/u60-install.sh --file /tmp/mwrt-u60pro-7.3.9-installer.tar.gz
```

> 提示：如果设备已安装 Mwrt，直接执行上述命令会自动进入**保留配置无损升级**流程；如需静默执行可追加 `-y` 参数（例如 `sh -s -- -y`）。
