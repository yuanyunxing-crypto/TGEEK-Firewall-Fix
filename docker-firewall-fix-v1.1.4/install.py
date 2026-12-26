"""Configure the supported OpenWrt Docker installation and its firewall patch."""
import json
import os
import re
import shutil
import sys
import tempfile
import subprocess
import time
from pathlib import Path

SERVICE = "/etc/init.d/dockerd"
UCI_CONFIG = Path("/etc/config/dockerd")
DOCKER_SOCKET = "unix:///var/run/docker.sock"
PATCH_BACKUP = Path("/root/tgeek-docker-fw-v1.1.2/baseline")
PATCH_INSTALLED = Path("/etc/init.d/tgeek-docker-fw-v112")



class DockerSetupError(Exception):
    pass


def docker(*args):
    return subprocess.check_output(["docker", "--host", DOCKER_SOCKET, *args], text=True).strip()


def backend_is_nftables():
    output = docker("info", "--format", "{{.FirewallBackend}}")
    return bool(re.match(r"^\{?nftables(?:[\s}]|$)", output))


def running_config():
    pids = subprocess.check_output(["pidof", "dockerd"], text=True).split()
    if len(pids) != 1:
        raise DockerSetupError("无法唯一识别本机 dockerd")
    args = Path(f"/proc/{pids[0]}/cmdline").read_bytes().decode().rstrip("\0").split("\0")
    config = next((value.split("=", 1)[1] for value in args if value.startswith("--config-file=")), None)
    if config is None and "--config-file" in args:
        config = args[args.index("--config-file") + 1]
    if config is None:
        raise DockerSetupError("dockerd 没有显式配置文件，无法保留现有设置")
    return json.loads(Path(config).read_text())


def nftables_config(current):
    if not isinstance(current, dict):
        raise DockerSetupError("现有 Docker 配置不是 JSON 对象")
    return {**current, "firewall-backend": "nftables", "iptables": True, "ip6tables": True}


def local_patch(directory, script, *args):
    env = dict(os.environ)
    env.pop("DOCKER_CONTEXT", None)
    env["DOCKER_HOST"] = DOCKER_SOCKET
    subprocess.run(["sh", script, *args], cwd=directory, env=env, check=True, stdin=subprocess.DEVNULL)


def wait_for_docker(check, failure):
    for _ in range(15):
        try:
            if check():
                return
        except subprocess.CalledProcessError:
            pass
        time.sleep(1)
    raise DockerSetupError(failure)


def migrate(state, snapshot, run, write_json):
    if docker("ps", "-q"):
        raise DockerSetupError("还有运行中的容器，请在维护窗口停止后重试")
    before = snapshot / "dockerd-before-nftables"
    shutil.copyfile(UCI_CONFIG, before)
    target = state / "docker-daemon-nftables.json"
    previous = target.read_bytes() if target.exists() else None
    config = nftables_config(running_config())
    expected_root = docker("info", "--format", "{{.DockerRootDir}}").rstrip("/")
    if str(config.get("data-root", "")).rstrip("/") != expected_root:
        raise DockerSetupError("保存的 Docker 数据目录与实际运行目录不一致")
    candidate = snapshot / "docker-daemon-candidate.json"
    write_json(candidate, config)
    run("/usr/bin/dockerd", "--validate", "--config-file", str(candidate))

    def restore():
        if run("uci", "changes", "dockerd", capture=True).strip():
            run("uci", "revert", "dockerd")
        shutil.copyfile(before, UCI_CONFIG)
        if previous is None:
            target.unlink(missing_ok=True)
        else:
            target.write_bytes(previous)
        run(SERVICE, "restart")

    write_json(target, config)
    try:
        run("uci", "set", f"dockerd.globals.alt_config_file={target}")
        run("uci", "set", "dockerd.globals.firewall_backend=nftables")
        run("uci", "commit", "dockerd")
        run(SERVICE, "restart")
        wait_for_docker(backend_is_nftables, "重启后 Docker 未报告原生 nftables")
        if docker("info", "--format", "{{.DockerRootDir}}").rstrip("/") != expected_root:
            raise DockerSetupError("重启后 Docker 数据目录不一致")
    except (OSError, DockerSetupError, subprocess.CalledProcessError) as error:
        restore()
        raise DockerSetupError(f"Docker 切换失败，已恢复迁移前配置 {before}。{error}") from error
    return restore


def complete(patch, state, snapshot, run, write_json):
    wait_for_docker(lambda: docker("version", "--format", "{{.Server.Version}}"),
                    "Docker 服务未启动")
    local_patch(patch, "repair.sh", "status")
    running = docker("ps", "-q")
    if PATCH_INSTALLED.exists():
        try:
            local_patch(patch, "verify.sh")
            return
        except subprocess.CalledProcessError:
            if running:
                raise DockerSetupError("还有运行中的容器，请在维护窗口停止后再配置防火墙")
    if running:
        raise DockerSetupError("还有运行中的容器，请在维护窗口停止后再配置防火墙")

    for name in ("dockerd", "firewall", "network"):
        if run("uci", "changes", name, capture=True).strip():
            raise DockerSetupError(f"{name} 有未提交的修改，请先保存或撤销")
    for old in ("tgeek-docker-firewall-fix", "tgeek-docker-fw"):
        if Path("/etc/init.d", old).exists():
            raise DockerSetupError(f"发现旧版 Docker 防火墙服务 {old}，请先按旧版说明处理")
    had_backup = PATCH_BACKUP.is_dir()
    restore = None
    if not backend_is_nftables():
        restore = migrate(state, snapshot, run, write_json)
    try:
        local_patch(patch, "repair.sh", "install")
        local_patch(patch, "repair.sh", "install", "--apply")
        local_patch(patch, "verify.sh")
        if run("uci", "get", "firewall.docker.name", capture=True).strip() != "docker":
            raise DockerSetupError("补丁完成后未找到 docker 防火墙区域")
    except (OSError, DockerSetupError, subprocess.CalledProcessError):
        # Only auto-restore a baseline created by this operation.
        if not had_backup and PATCH_BACKUP.is_dir():
            local_patch(patch, "rollback.sh")
        if restore:
            restore()
        raise


def run(*args, capture=False):
    return subprocess.run(args, check=True, text=True, capture_output=capture).stdout


def write_json(path, value):
    with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, delete=False) as temporary:
        json.dump(value, temporary, indent=2)
        temporary.write("\n")
    os.replace(temporary.name, path)


def main():
    if sys.argv[1:] not in ([], ["--apply"]):
        raise DockerSetupError("用法：sh install.sh [--apply]")
    source = Path(__file__).resolve().parent
    if not sys.argv[1:]:
        local_patch(source, "repair.sh", "status")
        if backend_is_nftables():
            local_patch(source, "repair.sh", "install")
        elif docker("ps", "-q"):
            raise DockerSetupError("有运行中的容器，请在维护窗口停止后重试")
        else:
            print("当前 Docker 使用 iptables。--apply 将保留数据目录、切换 nftables 并补齐防火墙。")
        return
    if os.geteuid():
        raise DockerSetupError("需要 root")
    state = Path("/etc/tgeek-docker-fw")
    state.mkdir(mode=0o700, exist_ok=True)
    import fcntl
    with (state / "install.lock").open("a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as error:
            raise DockerSetupError("已有 Docker 防火墙安装任务") from error
        with tempfile.TemporaryDirectory(dir=state, prefix="transaction-") as transient:
            try:
                complete(source, state, Path(transient), run, write_json)
            finally:
                backup = Path(transient) / "dockerd-before-nftables"
                if backup.exists():
                    history = Path(tempfile.mkdtemp(dir=state, prefix="backup-"))
                    shutil.copyfile(backup, history / "dockerd")
                    print(f"Docker 迁移前 UCI 备份 {history / 'dockerd'}")


if __name__ == "__main__":
    os.umask(0o077)
    try:
        main()
    except (DockerSetupError, OSError, ValueError, IndexError, subprocess.CalledProcessError) as error:
        sys.exit(str(error))
