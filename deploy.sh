#!/usr/bin/env bash
# deploy.sh — M5 一键部署：预检 → build → up → 等待 healthy → 冒烟测试 → analyze → 打印访问地址
# 任何一步失败：打印容器日志并回滚（恢复上一版 api 镜像；首次部署则 down，但绝不删除数据卷）。
set -Eeuo pipefail
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
cd "$ROOT"
PROG=$(basename "$0")

API_IMAGE=logops-api:1.0
ROLLBACK_IMAGE=logops-api:rollback
SERVICES=(db api web)

log() { printf '[%s] %s\n' "$(date '+%F %T')" "$*"; }
err() { printf '[%s] ERROR: %s\n' "$(date '+%F %T')" "$*" >&2; }

usage() {
  cat <<EOF
用法: ./$PROG [--build] [--timeout SEC]

一键部署 logops（可重复执行）：
  1. 预检：.env 存在、docker compose config 校验通过、离线镜像就绪
  2. 构建：api 镜像不存在时构建；已存在则跳过（断网也能部署）
  3. 启动：docker compose up -d
  4. 等待：web / api / db 全部 healthy
  5. 冒烟：访问 /healthz 与 /api/health
  6. 报告：执行 analyze.sh 生成 out/report.md 与 out/summary.csv
失败即回滚：恢复上一版 api 镜像；首次部署失败则 docker compose down（保留数据卷）。

参数:
  --build        强制重新构建 api 镜像
  --timeout SEC  等待 healthy 的最长秒数，默认 300
  -h, --help     显示本帮助

退出码: 0 成功；1 部署失败（已回滚）；2 参数错误
EOF
}

BUILD=0
TIMEOUT=300
while [[ $# -gt 0 ]]; do
  case "$1" in
    --build) BUILD=1; shift ;;
    --timeout) [[ $# -ge 2 ]] || { err '--timeout 需要秒数'; usage >&2; exit 2; }; TIMEOUT=$2; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) err "未知参数: $1"; usage >&2; exit 2 ;;
  esac
done
[[ $TIMEOUT =~ ^[1-9][0-9]*$ ]] || { err "--timeout 必须是正整数: $TIMEOUT"; exit 2; }

STAGE=0            # >=2 表示已经开始改动线上状态，失败需要回滚
HAVE_ROLLBACK=0
START=$SECONDS

rollback() {
  err '部署失败，开始回滚'
  log '最近的容器日志：'
  docker compose logs --tail=20 2>&1 | sed 's/^/    /' || true
  if [[ $HAVE_ROLLBACK -eq 1 ]]; then
    log "恢复上一版镜像 $ROLLBACK_IMAGE → $API_IMAGE"
    docker tag "$ROLLBACK_IMAGE" "$API_IMAGE" || true
    docker compose up -d --no-build || true
  else
    log '首次部署，执行 docker compose down（不加 -v，数据卷保留）'
    docker compose down --remove-orphans || true
  fi
  err "已回滚。排查后可重试: ./$PROG"
}

on_error() {
  local code=$? line=$1
  trap - ERR
  err "第 $line 行命令失败（退出码 $code）"
  [[ $STAGE -ge 2 ]] && rollback
  exit 1
}
trap 'on_error $LINENO' ERR

# ---------- 1. 预检 ----------
STAGE=1
log '[1/6] 预检'
[[ -f .env ]] || { err '.env 不存在，请先执行 ./init.sh'; exit 1; }
docker info >/dev/null 2>&1 || { err 'docker 守护进程不可用'; exit 1; }
docker compose config -q
log '  ✓ compose.yml 校验通过'
"$ROOT/tools/offline.sh" load
mkdir -p data/logs out

WEB_PORT=$(awk -F= '$1 == "WEB_PORT" {print $2}' .env | tr -d '\r')
WEB_PORT=${WEB_PORT:-8080}

# ---------- 2. 构建 ----------
STAGE=2
log '[2/6] 构建 api 镜像'
if docker image inspect "$API_IMAGE" >/dev/null 2>&1; then
  docker tag "$API_IMAGE" "$ROLLBACK_IMAGE"
  HAVE_ROLLBACK=1
  if [[ $BUILD -eq 1 ]]; then
    log "  --build：强制重建（旧镜像已备份为 $ROLLBACK_IMAGE）"
    docker compose build api
  else
    log "  镜像 $API_IMAGE 已存在，跳过构建（加 --build 可强制重建）"
  fi
else
  log "  镜像 $API_IMAGE 不存在，开始构建（离线 wheel 安装）"
  docker compose build api
fi
log "  镜像大小: $(docker image inspect -f '{{.Size}}' "$API_IMAGE" | awk '{printf "%.1f MB", $1/1024/1024}')"

# ---------- 3. 启动 ----------
log '[3/6] 启动容器'
docker compose up -d --no-build --remove-orphans

# ---------- 4. 等待 healthy ----------
log "[4/6] 等待全部容器 healthy（最长 ${TIMEOUT}s）"
deadline=$((SECONDS + TIMEOUT))
while :; do
  all_ok=1
  status_line=""
  for svc in "${SERVICES[@]}"; do
    cid=$(docker compose ps -a -q "$svc")
    if [[ -z $cid ]]; then
      st=missing
    else
      st=$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$cid")
    fi
    status_line+="$svc=$st "
    [[ $st == healthy ]] || all_ok=0
  done
  log "  $status_line"
  [[ $all_ok -eq 1 ]] && break
  if [[ $SECONDS -ge $deadline ]]; then
    err "等待超时（${TIMEOUT}s）"
    false
  fi
  sleep 5
done

# ---------- 5. 冒烟测试 ----------
log '[5/6] 冒烟测试'
for p in /healthz /api/health; do
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://127.0.0.1:${WEB_PORT}${p}" || true)
  [[ $code == 200 ]] || { err "$p 返回 HTTP ${code:-000}"; false; }
  log "  ✓ $p → 200"
done
STAGE=3            # 服务已就绪，之后的失败不再回滚
docker image rm "$ROLLBACK_IMAGE" >/dev/null 2>&1 || true

# ---------- 6. 生成报告 ----------
log '[6/6] 生成分析报告'
if [[ ! -s data/logs/access.log ]]; then
  log '  access.log 为空（首次部署），先用 tools/traffic.sh 产生 200 条真实请求'
  "$ROOT/tools/traffic.sh" -n 200
fi
"$ROOT/analyze.sh" --log data/logs/access.log --top 10 --out out

host_ip=$(hostname -I 2>/dev/null | awk '{print $1}')
host_ip=${host_ip:-127.0.0.1}
elapsed=$((SECONDS - START))
cat <<EOF

=================== 部署成功（用时 ${elapsed}s） ===================
  看板首页:   http://${host_ip}:${WEB_PORT}/
  分析报告:   http://${host_ip}:${WEB_PORT}/report/report.md
  汇总 CSV:   http://${host_ip}:${WEB_PORT}/report/summary.csv
  API 健康:   http://${host_ip}:${WEB_PORT}/api/health
  容器状态:   docker compose ps
  巡检:       ./check.sh
====================================================================
EOF
