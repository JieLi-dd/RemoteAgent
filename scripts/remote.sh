#!/usr/bin/env bash
# remote.sh — 统一管理远程服务器的挂载、SSH、命令执行和推理服务器
# 用法: ./scripts/remote.sh [-e <服务器名>] <命令> [参数]
#
# 命令列表:
#   list                    — 列出所有可用服务器配置
#   use <名字>              — 切换默认服务器
#   reconnect <端口>        — 仅端口变了时重连（同一地址重启）
#   reconnect <地址> <端口> — 地址和端口都变了时重连（换了新地区）
#   mount                   — 挂载远程项目目录（SSHFS）
#   umount                  — 卸载挂载
#   remount                 — 重新挂载
#   ssh                     — 进入远程 shell
#   run <cmd>               — 在远程 conda 环境中执行命令
#   setup-ssh               — 配置免密 SSH（需手动输入一次密码）
#   setup-ssh-persistent    — 将 SSH 公钥备份到数据盘，重启后自动恢复
#   server start            — 在 tmux 中启动推理服务器
#   server stop             — 停止推理服务器
#   server status           — 查看服务器状态和日志
#   server logs             — 实时跟踪服务器日志
#   check-env               — 检查远程环境的依赖安装情况

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BASE_DIR="$SCRIPT_DIR/.."

# ── 解析 -e 参数（临时指定服务器，不修改默认） ────────────────────
ENV_FILE=""
if [[ "${1:-}" == "-e" ]]; then
    shift
    PROFILE="${1:?'-e 后需要指定服务器名，例如: -e autodl'}"
    shift
    ENV_FILE="$BASE_DIR/.env.${PROFILE}"
    if [[ ! -f "$ENV_FILE" ]]; then
        echo "错误: 找不到配置文件 .env.${PROFILE}"
        echo "可用配置: $(ls "$BASE_DIR"/.env.* 2>/dev/null | xargs -I{} basename {} | sed 's/^\.env\.//' | tr '\n' ' ')"
        exit 1
    fi
fi

# ── 加载配置 ─────────────────────────────────────────────────────
if [[ -z "$ENV_FILE" ]]; then
    ENV_FILE="$BASE_DIR/.env"
fi

if [[ ! -f "$ENV_FILE" ]]; then
    echo "错误: 未找到 .env 文件，请先复制 .env.example 并填写配置"
    echo "  cp .env.example .env"
    exit 1
fi

# shellcheck source=/dev/null
source "$ENV_FILE"

# ── 默认值 ───────────────────────────────────────────────────────
REMOTE_PORT="${REMOTE_PORT:-22}"
REMOTE_SSH_KEY="${REMOTE_SSH_KEY:-}"
SERVER_PORT="${SERVER_PORT:-5000}"
SERVER_GPUS="${SERVER_GPUS:-0,1}"
SERVER_NUM_GPUS="${SERVER_NUM_GPUS:-2}"
SERVER_EXTRA_ARGS="${SERVER_EXTRA_ARGS:---enable-dit-cache}"
SERVER_CHECKPOINT_PATH="${SERVER_CHECKPOINT_PATH:-./checkpoint}"
TMUX_SESSION="${TMUX_SESSION:-dreamzero}"
SERVER_LOG="/tmp/${TMUX_SESSION}_server.log"

# ── SSH 参数构建 ──────────────────────────────────────────────────
_build_ssh_opts() {
    ssh_opts=(-o BatchMode=yes -o StrictHostKeyChecking=accept-new -p "$REMOTE_PORT")
    if [[ -n "$REMOTE_SSH_KEY" ]]; then
        ssh_opts+=(-i "$REMOTE_SSH_KEY")
    fi
    ssh_target="${REMOTE_USER}@${REMOTE_HOST}"
}
_build_ssh_opts

_ssh() { ssh "${ssh_opts[@]}" "$ssh_target" "$@"; }

_run_conda() {
    _ssh "source ${REMOTE_CONDA_PATH}/etc/profile.d/conda.sh && conda activate ${REMOTE_CONDA_ENV} && $*"
}

_ensure_mounted() {
    if ! mountpoint -q "$LOCAL_MOUNT_POINT" 2>/dev/null; then
        echo "检测到未挂载，正在自动挂载..."
        cmd_mount
    fi
}

# ── 命令实现 ─────────────────────────────────────────────────────

cmd_list() {
    local active=""
    # 获取当前 .env 的实际内容指纹用于对比
    local active_host=""
    if [[ -f "$BASE_DIR/.env" ]]; then
        active_host=$(grep "^REMOTE_HOST=" "$BASE_DIR/.env" 2>/dev/null | cut -d= -f2)
    fi

    echo "可用服务器配置："
    echo ""
    for f in "$BASE_DIR"/.env.*; do
        [[ -f "$f" ]] || continue
        local name
        name=$(basename "$f" | sed 's/^\.env\.//')
        local host user port
        host=$(grep "^REMOTE_HOST=" "$f" 2>/dev/null | cut -d= -f2)
        user=$(grep "^REMOTE_USER=" "$f" 2>/dev/null | cut -d= -f2)
        port=$(grep "^REMOTE_PORT=" "$f" 2>/dev/null | cut -d= -f2 || echo "22")
        local marker=""
        if [[ "$host" == "$active_host" ]]; then
            marker=" ◀ 当前默认"
        fi
        printf "  %-12s %s@%s:%s%s\n" "[$name]" "$user" "$host" "$port" "$marker"
    done
    echo ""
    echo "切换默认服务器: remote.sh use <名字>"
    echo "临时使用某台:   remote.sh -e <名字> <命令>"
}

cmd_use() {
    local name="${1:?'用法: remote.sh use <服务器名>'}"
    local target="$BASE_DIR/.env.${name}"
    if [[ ! -f "$target" ]]; then
        echo "错误: 找不到配置文件 .env.${name}"
        echo "可用配置: $(ls "$BASE_DIR"/.env.* 2>/dev/null | xargs -I{} basename {} | sed 's/^\.env\.//' | tr '\n' ' ')"
        exit 1
    fi
    cp "$target" "$BASE_DIR/.env"
    local host user port
    host=$(grep "^REMOTE_HOST=" "$target" | cut -d= -f2)
    user=$(grep "^REMOTE_USER=" "$target" | cut -d= -f2)
    port=$(grep "^REMOTE_PORT=" "$target" 2>/dev/null | cut -d= -f2 || echo "22")
    echo "已切换默认服务器 → [$name]  ${user}@${host}:${port}"
}

cmd_mount() {
    if mountpoint -q "$LOCAL_MOUNT_POINT" 2>/dev/null; then
        echo "已挂载: $LOCAL_MOUNT_POINT"
        return 0
    fi
    # 清理可能存在的残留 stale mount，再创建目录
    fusermount -uz "$LOCAL_MOUNT_POINT" 2>/dev/null || true
    mkdir -p "$LOCAL_MOUNT_POINT"
    local sshfs_opts="reconnect,ServerAliveInterval=15,ServerAliveCountMax=3,port=${REMOTE_PORT}"
    if [[ -n "$REMOTE_SSH_KEY" ]]; then
        sshfs_opts+=",IdentityFile=${REMOTE_SSH_KEY}"
    fi
    if ! sshfs "${ssh_target}:${REMOTE_PROJECT_PATH}" "$LOCAL_MOUNT_POINT" -o "$sshfs_opts"; then
        echo ""
        echo "挂载失败 — 常见原因:"
        echo "  1. 还没配置免密 SSH，请在普通终端运行: bash scripts/remote.sh setup-ssh"
        echo "  2. 远程路径不存在: ${REMOTE_PROJECT_PATH}"
        echo "  3. 端口或地址有误，请检查 .env 配置"
        exit 1
    fi
    echo "挂载成功: ${ssh_target}:${REMOTE_PROJECT_PATH} → $LOCAL_MOUNT_POINT"
}

cmd_umount() {
    if mountpoint -q "$LOCAL_MOUNT_POINT" 2>/dev/null; then
        # 先尝试正常卸载，失败则强制懒卸载
        fusermount -u "$LOCAL_MOUNT_POINT" 2>/dev/null || \
        fusermount -uz "$LOCAL_MOUNT_POINT" 2>/dev/null || true
        echo "已卸载: $LOCAL_MOUNT_POINT"
    else
        # 目录可能有 stale 残留，尝试懒卸载清理
        fusermount -uz "$LOCAL_MOUNT_POINT" 2>/dev/null || true
        echo "未挂载，无需卸载"
    fi
    return 0
}

cmd_remount() {
    cmd_umount || true
    cmd_mount
}

cmd_ssh() {
    ssh -o StrictHostKeyChecking=accept-new -p "$REMOTE_PORT" \
        ${REMOTE_SSH_KEY:+-i "$REMOTE_SSH_KEY"} "$ssh_target"
}

cmd_run() {
    if [[ $# -eq 0 ]]; then
        echo "用法: remote.sh run <命令>"
        exit 1
    fi
    _run_conda "cd ${REMOTE_PROJECT_PATH} && $*"
}

cmd_setup_ssh() {
    echo "将本地公钥复制到远程（需要输入一次密码）..."
    local copy_opts=(-p "$REMOTE_PORT")
    if [[ -n "$REMOTE_SSH_KEY" ]]; then
        copy_opts+=(-i "${REMOTE_SSH_KEY}.pub")
    fi
    ssh-copy-id "${copy_opts[@]}" "$ssh_target"

    echo "修复远程 home 目录权限..."
    ssh -p "$REMOTE_PORT" "$ssh_target" "chmod 755 ~ && chmod 700 ~/.ssh && chmod 600 ~/.ssh/authorized_keys"
    echo "免密 SSH 配置完成"
}

cmd_setup_ssh_persistent() {
    echo "将 SSH 公钥备份到远程数据盘，重启后自动恢复..."
    # 读取本地公钥
    local pubkey_file=""
    if [[ -n "$REMOTE_SSH_KEY" ]]; then
        pubkey_file="${REMOTE_SSH_KEY}.pub"
    else
        for candidate in ~/.ssh/id_ed25519.pub ~/.ssh/id_rsa.pub; do
            if [[ -f "$candidate" ]]; then
                pubkey_file="$candidate"
                break
            fi
        done
    fi
    if [[ -z "$pubkey_file" ]]; then
        echo "错误: 找不到本地公钥，请先生成 SSH key: ssh-keygen -t ed25519"
        exit 1
    fi
    local pubkey
    pubkey=$(cat "$pubkey_file")

    _ssh "
        set -e
        mkdir -p /root/autodl-tmp/.ssh_backup
        echo '$pubkey' > /root/autodl-tmp/.ssh_backup/authorized_keys
        cat > /root/autodl-tmp/.ssh_backup/restore.sh << 'RESTORE_EOF'
#!/bin/bash
mkdir -p /root/.ssh
chmod 700 /root/.ssh
cat /root/autodl-tmp/.ssh_backup/authorized_keys >> /root/.ssh/authorized_keys 2>/dev/null || true
sort -u /root/.ssh/authorized_keys -o /root/.ssh/authorized_keys 2>/dev/null || true
chmod 600 /root/.ssh/authorized_keys
RESTORE_EOF
        chmod +x /root/autodl-tmp/.ssh_backup/restore.sh
        (crontab -l 2>/dev/null | grep -v 'ssh_backup/restore'; \
         echo '@reboot /root/autodl-tmp/.ssh_backup/restore.sh') | crontab -
        echo 'SSH 持久化配置完成'
        echo '重启后公钥会自动从数据盘恢复，只需更新端口即可重连'
    "
}

cmd_reconnect() {
    # 用法: reconnect <端口>           — 仅端口变了（同一地址重启）
    #       reconnect <地址> <端口>    — 地址和端口都变了（换了新地区的实例）
    local new_host=""
    local new_port=""
    if [[ $# -eq 2 ]]; then
        new_host="$1"
        new_port="$2"
    elif [[ $# -eq 1 ]]; then
        new_port="$1"
    fi

    if [[ -n "$new_host" ]] || [[ -n "$new_port" ]]; then
        # 更新前记录旧 host，用于定位对应的 .env.* profile
        local old_host
        old_host=$(grep "^REMOTE_HOST=" "$BASE_DIR/.env" | cut -d= -f2)

        # 更新 .env
        [[ -n "$new_host" ]] && sed -i "s/^REMOTE_HOST=.*/REMOTE_HOST=${new_host}/" "$BASE_DIR/.env"
        [[ -n "$new_port" ]] && sed -i "s/^REMOTE_PORT=.*/REMOTE_PORT=${new_port}/" "$BASE_DIR/.env"

        # 同步更新对应的 .env.* profile（跳过 .env.example 模板）
        for f in "$BASE_DIR"/.env.*; do
            [[ -f "$f" ]] || continue
            [[ "$(basename "$f")" == ".env.example" ]] && continue
            local fhost
            fhost=$(grep "^REMOTE_HOST=" "$f" 2>/dev/null | cut -d= -f2)
            if [[ "$fhost" == "$old_host" ]]; then
                [[ -n "$new_host" ]] && sed -i "s/^REMOTE_HOST=.*/REMOTE_HOST=${new_host}/" "$f"
                [[ -n "$new_port" ]] && sed -i "s/^REMOTE_PORT=.*/REMOTE_PORT=${new_port}/" "$f"
                local profile_name
                profile_name=$(basename "$f" | sed 's/^\.env\.//')
                echo "已更新 [${profile_name}]: ${new_host:-$old_host}:${new_port}"
            fi
        done

        # 重新加载配置和 SSH 参数
        # shellcheck source=/dev/null
        source "$BASE_DIR/.env"
        _build_ssh_opts
    fi

    cmd_remount

    echo "验证连接..."
    if _ssh "echo OK" 2>/dev/null; then
        echo "连接成功: ${ssh_target}:${REMOTE_PORT}"
    else
        echo ""
        echo "连接失败 — 这台新服务器还没有配置免密 SSH"
        echo "请在普通终端运行（需输入一次服务器密码）:"
        echo "  bash scripts/remote.sh setup-ssh"
    fi
}

cmd_server() {
    local subcmd="${1:-status}"
    case "$subcmd" in
        start)
            _ssh "tmux kill-session -t ${TMUX_SESSION} 2>/dev/null; \
                tmux new-session -d -s ${TMUX_SESSION} -x 220 -y 50 \
                'source ${REMOTE_CONDA_PATH}/etc/profile.d/conda.sh && \
                 conda activate ${REMOTE_CONDA_ENV} && \
                 cd ${REMOTE_PROJECT_PATH} && \
                 CUDA_VISIBLE_DEVICES=${SERVER_GPUS} \
                 python -m torch.distributed.run \
                   --standalone --nproc_per_node=${SERVER_NUM_GPUS} \
                   socket_test_optimized_AR.py \
                   --port ${SERVER_PORT} \
                   --model-path ${SERVER_CHECKPOINT_PATH} \
                   ${SERVER_EXTRA_ARGS} 2>&1 | tee ${SERVER_LOG}'"
            echo "推理服务器已在 tmux session [${TMUX_SESSION}] 中启动"
            echo "查看日志: remote.sh server logs"
            ;;
        stop)
            _ssh "tmux kill-session -t ${TMUX_SESSION} 2>/dev/null && echo '服务器已停止' || echo '服务器未运行'"
            ;;
        status)
            echo "=== 进程状态 ==="
            _ssh "ps aux | grep socket_test_optimized_AR | grep -v grep || echo '未运行'"
            echo ""
            echo "=== 端口监听 ==="
            _ssh "ss -tlnp | grep :${SERVER_PORT} || echo '端口 ${SERVER_PORT} 未监听'"
            echo ""
            echo "=== GPU 使用 ==="
            _ssh "nvidia-smi --query-gpu=index,name,memory.used,memory.total --format=csv,noheader"
            echo ""
            echo "=== 最近日志 (后20行) ==="
            _ssh "tail -20 ${SERVER_LOG} 2>/dev/null || echo '暂无日志'"
            ;;
        logs)
            echo "实时日志 (Ctrl+C 退出)..."
            _ssh "tail -f ${SERVER_LOG} 2>/dev/null || echo '暂无日志文件'"
            ;;
        *)
            echo "用法: remote.sh server [start|stop|status|logs]"
            exit 1
            ;;
    esac
}

cmd_check_env() {
    echo "=== 远程环境检查: ${ssh_target} ==="
    echo ""
    echo "── GPU ─────────────────────────────────────────────────"
    _ssh "nvidia-smi --query-gpu=index,name,memory.total --format=csv,noheader"
    echo ""
    echo "── Python 包 ────────────────────────────────────────────"
    _run_conda "python -c \"
pkgs = ['torch','flash_attn','transformers','diffusers','peft','deepspeed',
        'websockets','tianshou','openpi_client','decord2','gear','einops',
        'accelerate','huggingface_hub']
for p in pkgs:
    try:
        m = __import__(p)
        print(f'  OK   {p:<20} {getattr(m,\\\"__version__\\\",\\\"?\\\")}')
    except ImportError:
        print(f'  MISS {p}')
\"" 2>/dev/null || true
    echo ""
    echo "── Checkpoint ───────────────────────────────────────────"
    _ssh "ls ${REMOTE_PROJECT_PATH}/${SERVER_CHECKPOINT_PATH#./}/*.safetensors 2>/dev/null | wc -l | xargs -I{} echo '  分片数: {}'"
    _ssh "ls ${REMOTE_PROJECT_PATH}/${SERVER_CHECKPOINT_PATH#./}/*.safetensors 2>/dev/null | sort | tail -3 | sed 's/^/  /'"
}

# ── 入口 ─────────────────────────────────────────────────────────
CMD="${1:-help}"
shift || true

case "$CMD" in
    list)                  cmd_list ;;
    use)                   cmd_use "$@" ;;
    reconnect)             cmd_reconnect "$@" ;;   # <端口> 或 <地址> <端口>
    mount)                 cmd_mount ;;
    umount)                cmd_umount ;;
    remount)               cmd_remount ;;
    ssh)                   cmd_ssh ;;
    run)                   _ensure_mounted; cmd_run "$@" ;;
    setup-ssh)             cmd_setup_ssh ;;
    setup-ssh-persistent)  cmd_setup_ssh_persistent ;;
    server)                _ensure_mounted; cmd_server "$@" ;;
    check-env)             cmd_check_env ;;
    help|--help|-h)
        grep '^#   ' "${BASH_SOURCE[0]}" | sed 's/^#   /  /'
        ;;
    *)
        echo "未知命令: $CMD，运行 'remote.sh help' 查看用法"
        exit 1
        ;;
esac
