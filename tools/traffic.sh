#!/usr/bin/env bash
# tools/traffic.sh — 模拟访问：向 nginx 发送真实 HTTP 请求，由 nginx 真实写入 data/logs/access.log
# 按比例故意制造 404（不存在的路径）和 5xx（/api/error 返回 500/503，/api/slow 触发 nginx 504）。
set -euo pipefail
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$ROOT"
PROG=$(basename "$0")

log() { printf '[%s] %s\n' "$(date '+%F %T')" "$*"; }
err() { printf '[%s] ERROR: %s\n' "$(date '+%F %T')" "$*" >&2; }

usage() {
  cat <<EOF
用法: tools/$PROG [-n N] [--404 PCT] [--5xx PCT] [-c N] [--url BASE]

参数:
  -n, --requests N     请求总数，默认 200（准备 10 万行数据: -n 100000 -c 20）
  --404 PCT            404 请求占比（0-100），默认 10
  --5xx PCT            5xx 请求占比（0-100），默认 5
                       其中约 70% 为 500、20% 为 503（/api/error）、10% 为 504（/api/slow 超时）
  -c, --concurrency N  并发数（1-100），默认 10
  --url BASE           目标地址，默认 http://127.0.0.1:<.env 中 WEB_PORT>
  -h, --help           显示本帮助

示例（现场演示）:
  tools/$PROG -n 500 --404 15 --5xx 8
  ./analyze.sh --log data/logs/access.log --top 10 --out out
退出码: 0 成功；1 目标不可达或请求失败；2 参数错误
EOF
}
bad_usage() { err "$*"; usage >&2; exit 2; }

N=200
P404=10
P5XX=5
CONC=10
BASE=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -n|--requests)    [[ $# -ge 2 ]] || bad_usage "$1 需要数字"; N=$2; shift 2 ;;
    --404)            [[ $# -ge 2 ]] || bad_usage '--404 需要百分比'; P404=$2; shift 2 ;;
    --5xx)            [[ $# -ge 2 ]] || bad_usage '--5xx 需要百分比'; P5XX=$2; shift 2 ;;
    -c|--concurrency) [[ $# -ge 2 ]] || bad_usage "$1 需要数字"; CONC=$2; shift 2 ;;
    --url)            [[ $# -ge 2 ]] || bad_usage '--url 需要地址'; BASE=$2; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) bad_usage "未知参数: $1" ;;
  esac
done
[[ $N =~ ^[1-9][0-9]*$ ]] || bad_usage "-n 必须是正整数: $N"
[[ $P404 =~ ^[0-9]+$ && $P404 -le 100 ]] || bad_usage "--404 必须是 0-100: $P404"
[[ $P5XX =~ ^[0-9]+$ && $P5XX -le 100 ]] || bad_usage "--5xx 必须是 0-100: $P5XX"
(( P404 + P5XX <= 100 )) || bad_usage '--404 与 --5xx 之和不能超过 100'
[[ $CONC =~ ^[1-9][0-9]*$ && $CONC -le 100 ]] || bad_usage "-c 必须是 1-100: $CONC"

command -v curl >/dev/null 2>&1 || { err '缺少 curl（apt install curl）'; exit 1; }

if [[ -z $BASE ]]; then
  port=""
  [[ -f .env ]] && port=$(awk -F= '$1 == "WEB_PORT" {print $2}' .env | tr -d '\r')
  BASE="http://127.0.0.1:${port:-8080}"
fi
BASE=${BASE%/}

code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "$BASE/healthz" || true)
[[ $code == 200 ]] || { err "无法访问 $BASE/healthz（HTTP ${code:-000}），请先执行 ./deploy.sh"; exit 1; }

# 正常请求（2xx）
ok_paths=(/ /index.html /report/ /api/hello /api/visit /api/visit /api/stats
          "/api/items?page=1" "/api/items?page=2" "/api/items?page=3" /api/ping)
# 404：不存在的页面与常见扫描路径
nf_paths=(/admin.php /wp-login.php /.env /backup.zip /old/index.html /static/missing.js /favicon.ico)

CFG=$(mktemp)
trap 'rm -f "$CFG"' EXIT

# 生成 curl 配置文件：每个请求一个 url + output，交给 curl --parallel 批量执行
{
  for ((i = 0; i < N; i++)); do
    r=$((RANDOM % 100))
    if ((r < P404)); then
      if ((RANDOM % 2)); then
        p=${nf_paths[RANDOM % ${#nf_paths[@]}]}
      else
        p="/no-such-page-$((RANDOM % 50))"
      fi
    elif ((r < P404 + P5XX)); then
      k=$((RANDOM % 10))
      if ((k < 7)); then p=/api/error
      elif ((k < 9)); then p="/api/error?code=503"
      else p="/api/slow?sec=5"          # 超过 nginx proxy_read_timeout 3s → 504
      fi
    else
      p=${ok_paths[RANDOM % ${#ok_paths[@]}]}
    fi
    printf 'url = "%s%s"\noutput = "/dev/null"\n' "$BASE" "$p"
  done
} > "$CFG"

log "向 $BASE 发送 $N 个请求（404≈${P404}%，5xx≈${P5XX}%，并发 $CONC）"
start=$SECONDS

curl_help=$(curl --help all 2>/dev/null || true)
parallel=()
if [[ $curl_help == *--parallel-max* ]]; then
  parallel=(--parallel --parallel-max "$CONC")
else
  log '当前 curl 不支持 --parallel，改为顺序请求'
fi

rc=0
codes=$(curl "${parallel[@]}" -s -A 'logops-traffic/1.0' --max-time 15 -w '%{http_code}\n' -K "$CFG") || rc=$?

summary=$(printf '%s\n' "$codes" | awk 'NF {c[$1]++; n++} END {for (k in c) printf "  HTTP %s: %d\n", k, c[k]; printf "  合计: %d\n", n + 0}' | sort)
log "完成，用时 $((SECONDS - start))s，客户端视角的状态码统计："
printf '%s\n' "$summary"

# curl 返回 22/28 等表示有请求失败或超时；但 4xx/5xx 是我们故意制造的，不算失败（未加 -f）
if [[ $rc -ne 0 ]]; then
  err "curl 退出码 $rc：部分请求未完成（网络错误或超时）"
  exit 1
fi
log "日志已写入 $ROOT/data/logs/access.log"
