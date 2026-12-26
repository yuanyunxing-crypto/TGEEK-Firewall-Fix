# TGEEK Docker Firewall Fix V1.1.4

**适配目标：OpenWrt 25.12.6 / 25.12.7，x86_64，Docker 29.6.1。**

本仓库仅保留 OpenWrt Docker 防火墙补丁。V1.1.4 增加 OpenWrt 25.12.7 版本识别；沿用 V1.1.3 的 Docker 原生 nftables 迁移、FW4 Docker 区域、WAN 防护、授权端口、备份与回滚逻辑。

## 功能

- 检查 Docker nftables 状态，支持零容器安装
- 保留已有 Docker 配置与数据目录
- 从 iptables 切换到 Docker 原生 nftables；切换时会重启 Docker
- 为已识别的 Docker Bridge 同步 FW4 区域
- 新建或移除 Docker Bridge 网络后自动同步
- 默认阻止 WAN 到已登记 Docker Bridge 的新连接
- 可单独授权已发布的 TCP/UDP 端口
- 提供预检查、状态查看、验证、备份和回滚

## 安装

下载 [TGEEK-Docker-Firewall-Fix-V1.1.4.tar.gz](https://github.com/yuanyunxing-crypto/TGEEK-Firewall-Fix/raw/refs/heads/main/TGEEK-Docker-Firewall-Fix-V1.1.4.tar.gz)，并按校验文件确认完整性。

```sh
cd /tmp
tar -xzf TGEEK-Docker-Firewall-Fix-V1.1.4.tar.gz
cd TGEEK-Docker-Firewall-Fix-V1.1.4
sh install.sh
```

预检查通过后，在维护窗口应用：

```sh
sh install.sh --apply
sh verify.sh
```

单独安装需先从 OpenWrt 官方源安装 python3。若 Docker 当前使用 iptables，安装器会先保存配置和数据目录设置，再切换到原生 nftables 并重启 Docker。若 Docker 已使用 nftables，则不会为迁移而重启 Docker。应用 FW4 规则时会 reload 防火墙，可能短暂影响连接。

建议保留 SSH 管理会话，并在安装前确认 UCI 配置没有未提交修改。

## 查看与管理

```sh
sh repair.sh status
docker info --format '{{.FirewallBackend}}'
nft list chain inet fw4 tgeek_docker_wan_guard
fw4 check
```

允许宿主机 TCP 8080 转发到容器端口 80：

```sh
sh repair.sh allow tcp 8080 80
```

撤销：

```sh
sh repair.sh deny tcp 8080 80
```

授权只作用于已经发生 DNAT 的转发连接，不会创建 Docker 端口映射。

## 回滚

```sh
sh rollback.sh
```

回滚会恢复安装前完整的 `/etc/config/firewall`，安装后新增的防火墙配置也可能被撤销。Docker 后端迁移有单独配置备份，路径会在安装输出中显示；回退 Docker 后端前先核对备份，并在维护窗口操作。

## 适用范围和限制

- 安装器只接受 OpenWrt 25.12.6 或 25.12.7、x86_64、Docker 29.6.1。
- Docker 原生 nftables 后端仍属于实验性功能。
- V1.1.4 针对 25.12.7 的变更为版本兼容识别；尚未在真实 25.12.7 路由器上验收。
- WAN Guard 只保护识别到的 Docker Bridge 转发流量；Host 模式、宿主机监听服务和 docker-proxy INPUT 路径不在完整保护范围内。
- 自定义非标准 Linux Bridge 名称不会自动接管。
