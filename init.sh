#!/usr/bin/env bash
# init.sh — M1 环境初始化：检查依赖、创建目录、生成 .env（随机密码）、准备离线镜像
# 幂等：可重复执行；已存在的目录 / .env 一律"已存在，跳过"，绝不覆盖。
set -euo pipefail
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
cd "$ROOT"
PROG=$(basename "$0")

log()  { printf '[%s] %s\n' "$(date '+%F %T')" "$*"; }
warn() { printf '[%s] WARN: %s\n' "$(date '+%F %T')" "$*" >&2; }
die()  { printf '[%s] ERROR: %s\n' "$(date '+%F %T')" "$*" >&2; exit 1; }

usage() {
  cat <<EOF
用法: ./$PROG [-h|--help]

初始化 logops 运行环境（可重复执行，不会覆盖已有配置）：
  1. 检查依赖：bash docker awk sed grep od 以及 docker compose v2
  2. 创建目录：data/logs out conf data/backup
  3. 生成 .env：从 .env.example 复制，并把 __RANDOM__ 替换为随机密码；
     .env 已存在时跳过（不改动任何内容）
  4. 离线准备：本地缺少基础镜像且 images/*.tar 存在时自动 docker load

退出码: 0 成功；1 依赖缺失或执行失败；2 参数错误
EOF
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
  "") ;;
  *) printf 'ERROR: 未知参数: %s\n' "$1" >&2; usage >&2; exit 2 ;;
esac

# ---------- 1. 依赖检查 ----------
log '[1/4] 检查依赖'
for c in bash docker awk sed grep od; do
  command -v "$c" >/dev/null 2>&1 || die "缺少依赖: $c（Ubuntu 可参考 https://docs.docker.com/engine/install/ubuntu/ 安装 docker）"
  log "  ✓ $c"
done
docker compose version >/dev/null 2>&1 || die '缺少 docker compose v2 插件（apt install docker-compose-plugin）'
log "  ✓ $(docker compose version --short 2>/dev/null | sed 's/^/docker compose /')"
if ! docker info >/dev/null 2>&1; then
  # shellcheck disable=SC2016  # $USER 是给用户复制执行的命令原文，不应在此展开
  die 'docker 守护进程不可用：请确认 dockerd 已启动，且当前用户在 docker 组（sudo usermod -aG docker $USER 后重新登录）'
fi
log '  ✓ docker daemon 可访问'
command -v curl >/dev/null 2>&1 || warn '未找到 curl：tools/traffic.sh 与 check.sh 的端口探测需要它（apt install curl）'

# ---------- 2. 目录 ----------
log '[2/4] 创建目录'
for d in data/logs out conf data/backup; do
  if [[ -d $d ]]; then
    log "  目录 $d 已存在，跳过"
  else
    mkdir -p "$d"
    log "  目录 $d 已创建"
  fi
done

# ---------- 3. .env ----------
log '[3/4] 生成 .env'
gen_pass() {
  # od 精确读取 16 字节后退出，不会像 "tr </dev/urandom | head" 那样
  # 在 pipefail 下因 SIGPIPE 返回 141 导致脚本中断
  od -An -tx1 -N16 /dev/urandom | tr -d ' \n'
}
# 这一段保证"不覆盖已有 .env"：只要文件存在就跳过，不做任何写入
if [[ -f .env ]]; then
  log '  .env 已存在，跳过（如需重置请手动删除 .env，注意数据库卷里的密码不会随之改变）'
else
  [[ -f .env.example ]] || die '缺少 .env.example'
  umask 077                                   # .env 只允许属主读写
  tmp_env=$(mktemp .env.XXXXXX)
  cp .env.example "$tmp_env"
  # 每个 __RANDOM__ 占位符替换成各自不同的随机密码
  while grep -q '__RANDOM__' "$tmp_env"; do
    sed -i "0,/__RANDOM__/s//$(gen_pass)/" "$tmp_env"
  done
  mv "$tmp_env" .env                          # 先写临时文件再改名，避免中途失败留下半个 .env
  log '  .env 已生成（密码为随机值，权限 600）'
fi

# ---------- 4. 离线镜像 ----------
log '[4/4] 检查基础镜像（断网准备）'
"$ROOT/tools/offline.sh" load

chmod +x ./*.sh tools/*.sh 2>/dev/null || true
log '初始化完成。下一步: ./deploy.sh'
