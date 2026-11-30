#!/usr/bin/env bash
# check.sh — M5 巡检：磁盘 / 内存 / 容器状态 / 端口与接口
# 任一项异常：写 data/logs/alert.log，并以 exit 1 结束（cron 与 deploy 可据此判断）。
set -euo pipefail
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
cd "$ROOT"                       # cron 的工作目录是 $HOME，docker compose 需要在项目目录执行
PROG=$(basename "$0")

usage() {
  cat <<EOF
用法: ./$PROG [--disk PCT] [--mem PCT] [-q|--quiet]

巡检项目：
  1. 磁盘：/ 与项目所在分区使用率 > 阈值（默认 .env DISK_THRESHOLD，缺省 80）
  2. 内存：已用内存（MemTotal - MemAvailable）占比 > 阈值（默认 .env MEM_THRESHOLD，缺省 90）
  3. 容器：web / api / db 不是 running，或健康检查为 unhealthy
  4. 端口：宿主机 WEB_PORT 上 /healthz 与 /api/health 无法访问

参数:
  --disk PCT   覆盖磁盘阈值（1-100）
  --mem PCT    覆盖内存阈值（1-100）
  -q, --quiet  只输出异常
  -h, --help   显示本帮助

异常写入: $ROOT/data/logs/alert.log
退出码: 0 全部正常；1 发现异常；2 参数错误
EOF
}

# 读取 .env：只接受 KEY=VALUE 行；命令行/环境里已设置的变量优先
load_env() {
  [[ -f .env ]] || return 0
  local k v
  while IFS='=' read -r k v || [[ -n $k ]]; do
    [[ $k =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
    v=${v%$'\r'}
    [[ -n ${!k+x} ]] || export "$k=$v"
  done < .env
}
load_env

DISK=${DISK_THRESHOLD:-80}
MEM=${MEM_THRESHOLD:-90}
QUIET=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --disk) [[ $# -ge 2 ]] || { echo 'ERROR: --disk 需要一个数字' >&2; usage >&2; exit 2; }; DISK=$2; shift 2 ;;
    --mem)  [[ $# -ge 2 ]] || { echo 'ERROR: --mem 需要一个数字' >&2; usage >&2; exit 2; }; MEM=$2; shift 2 ;;
    -q|--quiet) QUIET=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "ERROR: 未知参数: $1" >&2; usage >&2; exit 2 ;;
  esac
done
for v in "$DISK" "$MEM"; do
  [[ $v =~ ^[0-9]+$ && $v -ge 1 && $v -le 100 ]] || { echo "ERROR: 阈值必须是 1-100 的整数: $v" >&2; exit 2; }
done

WEB_PORT=${WEB_PORT:-8080}
ALERT_LOG="$ROOT/data/logs/alert.log"
mkdir -p "$(dirname "$ALERT_LOG")"

rc=0
alerts=0
ts()    { date '+%F %T'; }
ok()    { [[ $QUIET -eq 1 ]] || printf '[%s] [OK]    %s\n' "$(ts)" "$*"; }
info()  { [[ $QUIET -eq 1 ]] || printf '[%s] [INFO]  %s\n' "$(ts)" "$*"; }
alert() {
  local line
  line=$(printf '[%s] [ALERT] %s' "$(ts)" "$*")
  printf '%s\n' "$line" >&2
  printf '%s\n' "$line" >> "$ALERT_LOG"
  rc=1
  alerts=$((alerts + 1))
}

# ---------- 1. 磁盘 ----------
declare -A seen_fs=()
for path in / "$ROOT"; do
  # 用 --output 分别取字段：设备名/挂载点含空格时按列号取 $5 会错位
  fs=$(df --output=source "$path" | awk 'NR==2')
  use=$(df --output=pcent "$path" | awk 'NR==2 {gsub(/[ %]/, ""); print}')
  [[ -n ${seen_fs[$fs]+x} ]] && continue
  seen_fs[$fs]=1
  if [[ $use -gt $DISK ]]; then
    alert "磁盘 $path($fs) 使用率 ${use}% 超过阈值 ${DISK}%"
  else
    ok "磁盘 $path($fs) 使用率 ${use}%（阈值 ${DISK}%）"
  fi
done

# ---------- 2. 内存 ----------
if [[ -r /proc/meminfo ]]; then
  mem=$(awk '/^MemTotal:/ {t = $2} /^MemAvailable:/ {a = $2} END {if (t > 0) printf "%d", (t - a) * 100 / t; else print -1}' /proc/meminfo)
elif command -v free >/dev/null 2>&1; then
  mem=$(free | awk '/^Mem:/ {printf "%d", $3 / $2 * 100}')
else
  mem=-1
fi
if [[ $mem -lt 0 ]]; then
  alert '无法读取内存使用率（/proc/meminfo 与 free 均不可用）'
elif [[ $mem -gt $MEM ]]; then
  alert "内存使用率 ${mem}% 超过阈值 ${MEM}%"
else
  ok "内存使用率 ${mem}%（阈值 ${MEM}%）"
fi

# ---------- 3. 容器 ----------
if ! docker info >/dev/null 2>&1; then
  alert 'docker 守护进程不可用，无法检查容器'
else
  for svc in web api db; do
    # -a：停止的容器也列出来，才能区分"已停止"和"不存在"
    cid=$(docker compose ps -a -q "$svc" 2>/dev/null || true)
    if [[ -z $cid ]]; then
      alert "容器 $svc 不存在（尚未部署或已被删除）"
      continue
    fi
    state=$(docker inspect -f '{{.State.Status}}' "$cid" 2>/dev/null || echo unknown)
    health=$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$cid" 2>/dev/null || echo unknown)
    name=$(docker inspect -f '{{.Name}}' "$cid" 2>/dev/null || echo "$svc")
    name=${name#/}
    if [[ $state != running ]]; then
      alert "容器 $name 非 running（state=$state）"
    elif [[ $health == unhealthy ]]; then
      alert "容器 $name 健康检查失败（health=$health）"
    elif [[ $health == starting ]]; then
      info "容器 $name 正在启动（health=starting）"
    else
      ok "容器 $name running（health=$health）"
    fi
  done
fi

# ---------- 4. 端口与接口 ----------
probe() {   # probe URL → 输出 HTTP 状态码，连不上输出 000
  curl -s -o /dev/null -w '%{http_code}' --max-time 5 "$1" 2>/dev/null || true
}
if command -v curl >/dev/null 2>&1; then
  for p in /healthz /api/health; do
    code=$(probe "http://127.0.0.1:${WEB_PORT}${p}")
    if [[ $code == 200 ]]; then
      ok "端口 ${WEB_PORT} ${p} → HTTP $code"
    else
      alert "端口 ${WEB_PORT} ${p} 访问失败（HTTP ${code:-000}）"
    fi
  done
elif (exec 3<>"/dev/tcp/127.0.0.1/${WEB_PORT}") 2>/dev/null; then
  ok "端口 ${WEB_PORT} 可连接（未安装 curl，跳过 HTTP 检查）"
else
  alert "端口 ${WEB_PORT} 无法连接"
fi

if [[ $rc -ne 0 ]]; then
  printf '[%s] 巡检完成：发现 %d 项异常，详见 %s\n' "$(ts)" "$alerts" "$ALERT_LOG" >&2
else
  [[ $QUIET -eq 1 ]] || printf '[%s] 巡检完成：全部正常\n' "$(ts)"
fi
exit "$rc"
