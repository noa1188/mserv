# Linux VPS 脚本（mserv）

面向小内存 VPS（1c1g）的三个脚本。**重装系统和更换内核都有变砖风险**，执行前请先做快照/备份，确认服务商面板能进 VNC 或救援模式，不要在主力机器上第一次试。

| 脚本 | 用途 | 风险 |
| --- | --- | --- |
| `reinstall.sh` | 网络重装 Debian 13/12、Ubuntu 24.04/22.04 | ⚠️ 清空系统盘 |
| `debian-bbrv3.sh` | Debian 12/13 安装 XanMod 内核（内置 BBRv3） | ⚠️ 需重启换内核 |
| `swap.sh` | 添加/删除 swap，针对 1c1g 调优 | 低 |

## reinstall.sh

```bash
bash reinstall.sh --dry-run   # 先演练：走完问答，只打印将执行的命令
sudo bash reinstall.sh        # 正式重装
```

- 底层使用 [leitbogioro/Tools](https://github.com/leitbogioro/Tools) 的 InstallNET.sh，**固定 commit 并校验 sha256** 后才执行，不再现下载 master 分支裸跑。更新固定版本时，同步改脚本里的 `UPSTREAM_COMMIT` 和 `UPSTREAM_SHA256`。
- **没有默认密码**：自己设置（隐藏输入、输两次），或回车自动生成 20 位强密码（只显示一次，请立即保存）。
- Debian 13 为推荐项；Debian 12 已转入 LTS，仅作兼容。Ubuntu 20.04 标准支持已结束，已从菜单移除；上游暂不支持 Ubuntu 26.04。
- ⚠️ **Ubuntu 选项的密码不生效**：上游对 Ubuntu 用 dd 镜像模式，装完是上游公开的默认密码，脚本会要求输入 `yes` 确认已知晓。装完第一件事登录改密码，并尽快改用 SSH 密钥登录。
- 执行前会显示当前机器的磁盘、IP、网关信息，并要求输入 `REINSTALL` 二次确认。
- Debian 可选预留 swap（默认 512MB）和启用原生 BBR；`--nomemcheck` 仅排障用，默认不加。
- 改 SSH 端口前，先确认服务商防火墙/安全组已放行新端口，否则装完连不上。
- 静态网络（无 DHCP）的商家可能需要上游的 `--network static` 等参数，本脚本未覆盖，装前先确认机器的网络类型。

仓库里旧的 `InstallNET.sh` 已删除：它与 `reinstall.sh` 传参不兼容、默认系统全部 EOL，且会被下载的同名文件覆盖，属于误用风险。

## debian-bbrv3.sh

```bash
bash debian-bbrv3.sh --check-only          # 只检测：系统、CPU 等级、将装哪个包
sudo bash debian-bbrv3.sh                  # 默认 LTS 分支，装完询问是否重启
sudo bash debian-bbrv3.sh --branch main    # 最新主线（仅 Debian 13）
```

- 支持 Debian 13 (trixie) / 12 (bookworm)、x86_64；按 CPU 的 x86-64 psABI 等级自动选 x64v1/v2/v3 包。Debian 12 的 XanMod 源只有 LTS 分支，脚本会自动切换。
- 软件源按 XanMod 现行方式配置：代号 suite、`/etc/apt/keyrings/` 密钥，并校验密钥指纹后才添加源；会清掉旧版脚本留下的失效源。
- **Secure Boot 必须关闭**：XanMod 内核未签名，开着 Secure Boot 重启进不去新内核，脚本检测到会直接中止。
- BBR 参数写到 `/etc/sysctl.d/99-mserv-bbr.conf`。注意重启前运行的仍是旧内核（bbr 为 v1），重启进入 XanMod 后才是 BBRv3。
- ARM 等非 x86_64 机器装不了 XanMod，脚本会改为启用系统原生 BBR（v1）。
- 原内核保留，启动异常可在 GRUB 菜单选回原内核；确认无误前不要卸载原内核。

重启后验证：

```bash
uname -r    # 应含 xanmod
sysctl net.ipv4.tcp_congestion_control net.core.default_qdisc
```

## swap.sh

```bash
sudo bash swap.sh            # 交互菜单
sudo bash swap.sh add 512    # 直接添加 512MB
sudo bash swap.sh status     # 查看状态
sudo bash swap.sh remove     # 删除本脚本创建的 /swapfile
```

- 推荐值按内存一半计算（512MB~2GB）；磁盘空间需额外保留 512MB。
- 创建任一步失败自动回滚，不写 fstab、不报成功；btrfs 按官方方式处理（`mkswapfile` 或 `chattr +C`）。
- 删除时只关闭 `/swapfile` 本身，关不掉就停下，绝不兜底关闭全部 swap；fstab 修改前自动备份。
- 内核参数（swappiness=10、vfs_cache_pressure=50）写到 `/etc/sysctl.d/99-mserv-swap.conf`，删除 swap 时一并移除并恢复默认值；`--no-tune` 可跳过，`--yes` 跳过确认。
- OpenVZ/LXC/Docker 容器内无法自行添加 swap，脚本会提前说明。

## 来源与许可

- `reinstall.sh` 底层脚本来自 [leitbogioro/Tools](https://github.com/leitbogioro/Tools)（原作者 MoeClub.org，GPL），运行时下载并校验，不在本仓库分发。
- XanMod 内核来自 [xanmod.org](https://xanmod.org/) 官方 APT 源。
- 本仓库脚本建议补一个 LICENSE 文件（如 MIT），并在仓库描述里注明含重装/换内核脚本及风险提示。
