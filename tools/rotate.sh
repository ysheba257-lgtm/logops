#!/usr/bin/env bash
# tools/rotate.sh — 选做 2：日志轮转与按天清理
#   - 可选把 access.log 归档为 access-YYYYmmdd-HHMMSS.log.gz，并让 nginx 重新打开日志文件
#   - 删除超过保留天数的：out/history 报告、data/logs 归档日志、data/backup 数据库备份
#   容器自身的 stdout 日志由 compose.yml 的 json-file max-size/max-file 控制，无需在此处理。
set -euo pipefail
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$ROOT"
PROG=$(basename "$0")

log() { printf '[%s] %s\n' "$(date '+%F %T')" "$*"; }

usage() {
  cat <<EOF
用法: tools/$PROG [--keep DAYS] [--rotate-access]

  --keep DAYS        保留天数，默认 7
  --rotate-access    同时归档当前 access.log（归档后 analyze 可用 --log xxx.log.gz 分析）
  -h, --help         显示本帮助
退出码: 0 成功；1 失败；2 参数错误
EOF
}

KEEP=7
ROTATE=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --keep) [[ $# -ge 2 ]] || { echo 'ERROR: --keep 需要天数' >&2; usage >&2; exit 2; }; KEEP=$2; shift 2 ;;
    --rotate-access) ROTATE=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "ERROR: 未知参数: $1" >&2; usage >&2; exit 2 ;;
  esac
done
[[ $KEEP =~ ^[1-9][0-9]*$ ]] || { echo "ERROR: --keep 必须是正整数: $KEEP" >&2; exit 2; }

if [[ $ROTATE -eq 1 && -s data/logs/access.log ]]; then
  arch="data/logs/access-$(date '+%Y%m%d-%H%M%S').log"
  mv data/logs/access.log "$arch"
  # 文件被改名后 nginx 仍写旧 inode，reopen 让它创建新的 access.log
  docker compose exec -T web nginx -s reopen
  gzip -c "$arch" > "$arch.gz" && rm -f "$arch"
  log "已归档 $arch.gz"
fi

purge() {   # purge DIR PATTERN
  [[ -d $1 ]] || return 0
  local n
  n=$(find "$1" -maxdepth 1 -type f -name "$2" -mtime +"$((KEEP - 1))" -print -delete | wc -l)
  log "清理 $1/$2：删除 $n 个超过 $KEEP 天的文件"
}
purge out/history '*'
purge data/logs 'access-*.log.gz'
purge data/backup '*.sql.gz'
