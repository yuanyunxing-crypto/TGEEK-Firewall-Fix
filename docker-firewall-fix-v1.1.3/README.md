# TGEEK Docker Firewall Fix V1.1.3

适配：OpenWrt 25.12.6 x86_64 + Docker 29.6.1

支持从 iptables 切换到原生 nftables，也可以直接补齐已使用 nftables 的 Docker 防火墙区域。
不安装 LuCI，不卸载 Docker，不修改 Docker 数据目录。

## 功能

- 自动检查 Docker nftables 状态
- 支持零容器安装
- 保留已有 Docker / FW4 配置
- 发现 Docker 标准自定义 Bridge
- 自动同步 FW4 Docker 区域的真实网桥设备
- 新建 Docker 网络后触发同步
- WAN 进入已登记 Docker Bridge 的新连接默认 DROP
- 使用单独的授权配置允许指定 TCP/UDP 发布端口
- 备份、验证、回滚

## 安装

```sh
cd /tmp/TGEEK-Docker-Firewall-Fix-V1.1.3
sh install.sh
sh install.sh --apply
sh verify.sh
```

单独安装需先从 OpenWrt 官方源安装 python3。预检查不会改动 Docker 或 FW4。
--apply 会备份原配置并保留数据目录。Docker 仍用 iptables 时，需先停止运行中的容器，安装器会重启 Docker 并验证 nftables，再补建区域和防护规则。已使用 nftables 的设备只需要应用防火墙规则。

## 查看状态

```sh
sh repair.sh status
docker info --format '{{.FirewallBackend}}'
nft list chain inet fw4 tgeek_docker_wan_guard
fw4 check
```

## 以后创建容器

正常使用 docker run 或 docker compose。
默认 Bridge 使用 docker0。
标准自定义 Docker Bridge 使用 br-<12位十六进制ID>。

后台监听 Docker network create/connect/disconnect/destroy 事件，
自动同步真实 Docker 网桥设备。

若网络使用非标准自定义 Linux Bridge 名称，
本版不会自动接管，需要人工审核。

## WAN 授权

默认阻止 WAN 到已登记 Docker Bridge 的新连接。

例如 Docker 宿主机发布 TCP 8080 -> 容器 80：

```sh
sh repair.sh allow tcp 8080 80
```

撤销：

```sh
sh repair.sh deny tcp 8080 80
```

授权仅作用于已经发生 DNAT 的转发连接。
授权不创建 Docker 端口映射，也不修改 Docker 容器配置。

此版本不支持来源 CIDR、端口范围或 IPv6 复杂授权。
请勿自动开放所有发布端口。

## 手动同步

```sh
sh repair.sh sync
```

修改 WAN 网络接口或防火墙区域后应运行一次。
未来标准 Docker Bridge 的创建和删除通过 Docker 事件同步。

## 回滚

```sh
sh rollback.sh
```

回滚会恢复安装前的完整 /etc/config/firewall，
因此安装后人工新增的其他 FW4 规则也可能被撤销。
回滚前请自行备份这些后续修改。

补丁的 rollback.sh 恢复防火墙规则。若也要回退 Docker 后端，使用安装日志打印的 /etc/tgeek-docker-fw/backup-*/dockerd 备份，核对后恢复 /etc/config/dockerd 并在维护窗口重启 Docker。

## 已知限制

- Docker 29 原生 nftables 仍属于实验性功能。
- 监控 Docker 网络事件存在短暂同步延迟。
- 仅对已识别的 Docker Bridge 执行 WAN 防护。
- Host 模式、直接监听宿主机的服务、docker-proxy INPUT 路径
  不属于本 Forward Guard 的完整保护范围。
- 网络变更后的真正连通性需要实际测试。
- 本版不自动修改或清理其他程序创建的 iptables/nftables 规则。
