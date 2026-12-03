#!/bin/sh

# =====================================================================
# CFST + YouTube 吞吐测速与三站点同步部署脚本【双仓库协同版】
# 最后编辑：2026-12-03  Asia/Shanghai / UTC+8
# =====================================================================
#
# 架构说明（双仓库 + 软链叠加）：
#   - 公开仓库 (Customized_Config_Files/cfst)：
#       存放 deploy_cfst.sh、docker-compose.yml、data/ip.txt 等无敏感信息文件，
#       稀疏检出至 /root/.config_repo/cfst，并软链为工作目录 /root/cfst。
#   - 私人仓库 (private_config/cfst)：
#       存放含 API 密钥与内网地址的 cron-cfst.sh、cfst-yt-master.sh，
#       克隆至 /root/private_config，并以文件级软链映射进 /root/cfst。
#   - 本地临时目录 (/root/cfst/web)：
#       存放 cron-cfst.sh 生成的 cfst_nodes.yaml，供临时 HTTP 服务向三站点分发。
#
# 本脚本职责：
#   1. 补齐 Alpine 运行环境所需的基础依赖，并兜底配置全局 Git 身份；
#   2. 检查/生成 GitHub SSH 密钥，并去重写入 known_hosts；
#   3. 初始化或更新公开仓库，安全建立 /root/cfst 软链（遇真实目录自动备份）；
#   4. 初始化或更新私人仓库，软链核心脚本并写入本地 Git 忽略规则防冲突；
#   5. 拉取 CFST Docker 镜像并清理残留容器；
#   6. 交互式配置每日 full 模式及可选的周期性 yt 复测模式 Crontab；
#   7. 检测并确保系统 crond 守护进程处于运行及开机自启状态。
#
# 使用方式（请勿使用 curl | sh，避免管道抢占交互输入）：
#   curl -fsSLO https://raw.githubusercontent.com/dayunliang/Customized_Config_Files/main/cfst/deploy_cfst.sh && sh deploy_cfst.sh
#
# =====================================================================

# 开启严格模式：
#   -e：任意命令返回非 0 状态码时立即中止脚本；
#   -u：引用未定义的变量时报错退出。
set -eu

# =====================================================================
# 1. 基础路径与仓库配置
# =====================================================================

BASE_DIR="/root"

# 公开仓库本地克隆路径与 SSH 地址（用于稀疏检出 cfst 目录）
PUBLIC_REPO_DIR="$BASE_DIR/.config_repo"
PUBLIC_REPO_SSH="git@github.com:dayunliang/Customized_Config_Files.git"

# 统一工作目录（指向公开仓库 cfst 目录的软链接）与本地临时 HTTP 目录
WORK_DIR="$BASE_DIR/cfst"
WEB_DIR="$WORK_DIR/web"

# 私人仓库本地克隆路径、SSH 地址及脚本子目录
PRIVATE_REPO_DIR="$BASE_DIR/private_config"
PRIVATE_REPO_SSH="git@github.com:dayunliang/private_config.git"
PRIVATE_CFST_DIR="$PRIVATE_REPO_DIR/cfst"

# 核心执行脚本路径（通过软链映射到工作目录）与定时任务日志路径
MASTER_SCRIPT="$WORK_DIR/cfst-yt-master.sh"
CFST_SCRIPT="$WORK_DIR/cron-cfst.sh"
CRON_LOG="/var/log/cfst-yt-master.log"

cd "$BASE_DIR" || exit 1

# =====================================================================
# 2. 基础依赖自检与 Git 身份兜底
# =====================================================================
#
# 各依赖用途：
#   git                拉取与更新公开/私人仓库
#   openssh-client     通过 SSH 密钥认证访问 GitHub 仓库
#   curl               调用 OpenClash API、油管下载测速及通知推送
#   jq                 解析 OpenClash JSON 响应与 URL 编码
#   python3            启动临时 HTTP 服务供三站点热更新节点集
#   docker-cli-compose 运行 CFST 测速容器
#
# =====================================================================

echo "🔎 正在检查基础依赖..."

if command -v apk >/dev/null 2>&1; then
    apk add --no-cache git openssh-client curl jq python3 docker-cli-compose >/dev/null
else
    echo "⚠️  未检测到 apk。请确认系统已安装 git、ssh、curl、jq、python3、docker compose。"
fi

# 兜底配置全局 Git 身份，防止全新机器执行 git pull --autostash 时因缺少署名报错
git config --global user.name >/dev/null 2>&1 || git config --global user.name "alpine-cron"
git config --global user.email >/dev/null 2>&1 || git config --global user.email "cron@homelab.local"

# =====================================================================
# 3. SSH Key 检查与 GitHub 授权提示
# =====================================================================

echo "🔎 正在检查 SSH 密钥状态..."

SSH_KEY_FOUND=0
PUB_KEY_PATH=""

for KEY_TYPE in "id_ed25519.pub" "id_rsa.pub"; do
    if [ -f "$HOME/.ssh/$KEY_TYPE" ]; then
        SSH_KEY_FOUND=1
        PUB_KEY_PATH="$HOME/.ssh/$KEY_TYPE"
        break
    fi
done

if [ "$SSH_KEY_FOUND" -eq 0 ]; then
    echo "❌ 未检测到本地 SSH 密钥，正在自动生成 Ed25519 密钥对..."
    mkdir -p "$HOME/.ssh"
    chmod 700 "$HOME/.ssh"
    ssh-keygen -t ed25519 -C "cron@homelab.local" -N "" -f "$HOME/.ssh/id_ed25519"
    PUB_KEY_PATH="$HOME/.ssh/id_ed25519.pub"
    echo "✅ SSH 密钥生成成功。"
fi

echo "------------------------------------------------------------------"
echo "📢 请确认以下公钥已经添加到 GitHub："
echo "   GitHub -> Settings -> SSH and GPG keys -> New SSH key"
echo "------------------------------------------------------------------"
cat "$PUB_KEY_PATH"
echo "------------------------------------------------------------------"
printf "⚠️  确认 GitHub 已完成 SSH Key 绑定后，按 [回车键] 继续..."
read CONFIRM_SSH

# 预先写入 github.com 指纹（先检测再追加，避免重复运行导致文件膨胀）
mkdir -p "$HOME/.ssh"
chmod 700 "$HOME/.ssh"
if ! grep -q "^github\.com " "$HOME/.ssh/known_hosts" 2>/dev/null; then
    ssh-keyscan github.com >> "$HOME/.ssh/known_hosts" 2>/dev/null || true
fi
chmod 600 "$HOME/.ssh/known_hosts" 2>/dev/null || true

# =====================================================================
# 4. 初始化 / 更新公开配置仓库并建立工作目录软链
# =====================================================================

if [ ! -d "$PUBLIC_REPO_DIR/.git" ]; then
    echo "📦 正在初始化公开配置仓库：$PUBLIC_REPO_DIR"
    rm -rf "$PUBLIC_REPO_DIR"
    git clone --filter=blob:none --sparse "$PUBLIC_REPO_SSH" "$PUBLIC_REPO_DIR"
    git -C "$PUBLIC_REPO_DIR" sparse-checkout set cfst
else
    echo "🔄 正在更新公开配置仓库：$PUBLIC_REPO_DIR"
    git -C "$PUBLIC_REPO_DIR" fetch origin main
    git -C "$PUBLIC_REPO_DIR" pull --rebase --autostash origin main
    git -C "$PUBLIC_REPO_DIR" sparse-checkout set cfst
fi

# 安全重建 /root/cfst 软链：软链直接替换，真实目录/文件先带时间戳备份
if [ -L "$WORK_DIR" ]; then
    rm -f "$WORK_DIR"
elif [ -e "$WORK_DIR" ]; then
    BACKUP_DIR="${WORK_DIR}.bak.$(date +%Y%m%d_%H%M%S)"
    echo "⚠️  检测到 $WORK_DIR 为真实目录/文件，已自动备份至：$BACKUP_DIR"
    mv "$WORK_DIR" "$BACKUP_DIR"
fi

ln -s "$PUBLIC_REPO_DIR/cfst" "$WORK_DIR"

if [ ! -d "$WORK_DIR" ]; then
    echo "❌ 错误：$WORK_DIR 不存在，请确认公开仓库中包含 cfst 目录。"
    exit 1
fi

mkdir -p "$WEB_DIR"

# =====================================================================
# 5. 初始化 / 更新私人配置仓库并软链敏感脚本
# =====================================================================

if [ ! -d "$PRIVATE_REPO_DIR/.git" ]; then
    echo "🔐 正在初始化私人配置仓库：$PRIVATE_REPO_DIR"
    rm -rf "$PRIVATE_REPO_DIR"
    git clone "$PRIVATE_REPO_SSH" "$PRIVATE_REPO_DIR"
else
    echo "🔄 正在更新私人配置仓库：$PRIVATE_REPO_DIR"
    git -C "$PRIVATE_REPO_DIR" fetch origin main
    git -C "$PRIVATE_REPO_DIR" pull --rebase --autostash origin main
fi

# 写入公开仓库本地排除规则，防止运行产物与私人脚本软链干扰后续 git pull
EXCLUDE_FILE="$PUBLIC_REPO_DIR/.git/info/exclude"
for PATTERN in "cfst/web/" "cfst/cron-cfst.sh" "cfst/cfst-yt-master.sh"; do
    grep -qxF "$PATTERN" "$EXCLUDE_FILE" 2>/dev/null || echo "$PATTERN" >> "$EXCLUDE_FILE"
done

# 赋权并将私人仓库核心脚本软链至 /root/cfst
for SCRIPT_NAME in "cron-cfst.sh" "cfst-yt-master.sh"; do
    SRC_PATH="$PRIVATE_CFST_DIR/$SCRIPT_NAME"
    DST_PATH="$WORK_DIR/$SCRIPT_NAME"
    if [ -f "$SRC_PATH" ]; then
        chmod +x "$SRC_PATH"
        ln -sf "$SRC_PATH" "$DST_PATH"
        echo "🔗 已链接私人脚本：$DST_PATH -> $SRC_PATH"
    elif [ -f "$DST_PATH" ]; then
        chmod +x "$DST_PATH"
        echo "ℹ️  使用现有脚本：$DST_PATH"
    else
        echo "⚠️  未找到 $SRC_PATH，请确认私人仓库路径配置是否正确。"
    fi
done

# =====================================================================
# 6. 拉取 CFST Docker 镜像并清理旧容器
# =====================================================================

cd "$WORK_DIR" || exit 1

if [ -f "docker-compose.yml" ] || [ -f "compose.yml" ]; then
    echo "🐳 正在拉取 CFST Docker 镜像..."
    docker compose pull || true
    docker compose down --remove-orphans || true
else
    echo "⚠️  未找到 docker-compose.yml / compose.yml，跳过 Docker 镜像拉取。"
fi

# =====================================================================
# 7. Cron 定时任务交互式配置与 crond 服务自检
# =====================================================================

echo ""
echo "========================================="
echo "⏰ 开始配置 CFST + YouTube 自动测速定时任务"
echo "========================================="
echo "说明：full 模式执行【CFST海选 + 三站点热更新 + 油管测速切点】；"
echo "      yt   模式仅执行【油管真实吞吐复测 + 三站点切点】。"
echo ""

is_valid_int_range() {
    VAL="$1"
    MIN="$2"
    MAX="$3"
    case "$VAL" in
        ''|*[!0-9]*) return 1 ;;
    esac
    [ "$VAL" -ge "$MIN" ] && [ "$VAL" -le "$MAX" ]
}

while true; do
    printf "   请输入每天执行 full 模式的 [小时] (0-23，默认 4 点): "
    read INPUT_HOUR
    [ -z "$INPUT_HOUR" ] && INPUT_HOUR="4"
    if is_valid_int_range "$INPUT_HOUR" 0 23; then
        CRON_HOUR="$INPUT_HOUR"
        break
    fi
    echo "   ❌ 小时输入不合法，请输入 0-23 之间的整数。"
done

while true; do
    printf "   请输入每天执行 full 模式的 [分钟] (0-59，默认 0 分): "
    read INPUT_MINUTE
    [ -z "$INPUT_MINUTE" ] && INPUT_MINUTE="0"
    if is_valid_int_range "$INPUT_MINUTE" 0 59; then
        CRON_MINUTE="$INPUT_MINUTE"
        break
    fi
    echo "   ❌ 分钟输入不合法，请输入 0-59 之间的整数。"
done

while true; do
    printf "   请输入 yt 复测模式的间隔小时数 (0=不启用，1-12，默认 0): "
    read INPUT_YT_INTERVAL
    [ -z "$INPUT_YT_INTERVAL" ] && INPUT_YT_INTERVAL="0"
    if is_valid_int_range "$INPUT_YT_INTERVAL" 0 12; then
        YT_INTERVAL="$INPUT_YT_INTERVAL"
        break
    fi
    echo "   ❌ 间隔输入不合法，请输入 0-12 之间的整数。"
done

CRON_COMMENT="# CFST_YT_MASTER_CRON"
# 显式补全 PATH，避免 Alpine crond 精简环境下找不到 docker/jq/python3
CRON_ENV="PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
CRON_JOB_FULL="$CRON_MINUTE $CRON_HOUR * * * $CRON_ENV /bin/sh $MASTER_SCRIPT full >> $CRON_LOG 2>&1"
CRON_JOB_YT="30 */$YT_INTERVAL * * * $CRON_ENV /bin/sh $MASTER_SCRIPT yt >> $CRON_LOG 2>&1"

# 加上 || true 防止原有 crontab 为空或全被过滤时触发 set -e 导致清空 crontab
(
    crontab -l 2>/dev/null | grep -v -E "cron[-_]cfst\.sh|cfst-yt-master\.sh|CFST_AUTO_CRON|CFST_OPENCLASH_AUTO_CRON|CFST_YT_MASTER_CRON" || true
    echo "$CRON_COMMENT"
    echo "$CRON_JOB_FULL"
    if [ "$YT_INTERVAL" -gt 0 ]; then
        echo "$CRON_JOB_YT"
    fi
) | crontab -

# 确保全新系统上 crond 守护进程已启动并加入开机自启
if ! pgrep -x crond >/dev/null 2>&1; then
    echo "⚠️  检测到 crond 服务未运行，正在尝试启动并设为开机自启..."
    rc-service crond start 2>/dev/null || crond
    rc-update add crond default 2>/dev/null || true
fi

echo "------------------------------------------------------------------"
echo "✅ 定时任务已成功写入系统 Crontab。"
echo "📅 full 模式：每天 ${CRON_HOUR} 时 ${CRON_MINUTE} 分"
if [ "$YT_INTERVAL" -gt 0 ]; then
    echo "📅 yt   模式：每 ${YT_INTERVAL} 小时（第 30 分）复测一次"
fi
echo "🧾 主控脚本：$MASTER_SCRIPT"
echo "📝 运行日志：$CRON_LOG"
echo "------------------------------------------------------------------"
echo "📌 当前 CFST 相关 crontab 内容："
crontab -l 2>/dev/null | grep -A 2 "CFST_YT_MASTER_CRON" || true

echo "========================================="
echo "🎉 CFST + YouTube 双仓库协同版部署完成！"
echo "========================================="
