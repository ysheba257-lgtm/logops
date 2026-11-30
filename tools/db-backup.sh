#!/usr/bin/env bash
# tools/db-backup.sh — 选做 3：MySQL 全量备份与恢复演练
# 密码不出现在本脚本和命令行参数里：在 db 容器内部读取它自己的环境变量 MYSQL_ROOT_PASSWORD。
# 下面 db_exec 的参数故意用单引号：$MYSQL_ROOT_PASSWORD 要在容器内展开，而不是在宿主机上
# shellcheck disable=SC2016
set -euo pipefail
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$ROOT"
PROG=$(basename "$0")
DIR="$ROOT/data/backup"

log() { printf '[%s] %s\n' "$(date '+%F %T')" "$*"; }
err() { printf '[%s] ERROR: %s\n' "$(date '+%F %T')" "$*" >&2; }

usage() {
  cat <<EOF
用法: tools/$PROG <backup|restore FILE|list|drill>

  backup         全量备份到 data/backup/logops-YYYYmmdd-HHMMSS.sql.gz
  restore FILE   从备份文件恢复（会覆盖当前数据，需输入 yes 确认；加 --yes 跳过确认）
  list           列出已有备份
  drill          恢复演练：记录行数 → 备份 → 删表 → 恢复 → 核对行数，结果写入 data/backup/drill.log
退出码: 0 成功；1 失败；2 参数错误
EOF
}

db_exec() { docker compose exec -T db sh -c "$1"; }
row_count() {
  db_exec 'mysql -uroot -p"$MYSQL_ROOT_PASSWORD" -N -e "SELECT COUNT(*) FROM visits" "$MYSQL_DATABASE" 2>/dev/null'
}

do_backup() {
  mkdir -p "$DIR"
  local f
  f="$DIR/logops-$(date '+%Y%m%d-%H%M%S').sql.gz"
  db_exec 'mysqldump -uroot -p"$MYSQL_ROOT_PASSWORD" --single-transaction --routines --databases "$MYSQL_DATABASE" 2>/dev/null' \
    | gzip > "$f.tmp"
  # 一个有效的 dump 末尾必有 "Dump completed"，用它判断备份是否完整
  if ! gzip -dc "$f.tmp" | tail -n 1 | awk '/Dump completed/ {ok = 1} END {exit !ok}'; then
    rm -f "$f.tmp"; err '备份不完整（mysqldump 失败？）'; return 1
  fi
  mv "$f.tmp" "$f"
  log "备份完成: $f ($(du -h "$f" | awk '{print $1}'))"
  BACKUP_FILE=$f
}

do_restore() {
  local f=$1
  [[ -f $f ]] || { err "备份文件不存在: $f"; return 1; }
  gzip -dc "$f" | db_exec 'mysql -uroot -p"$MYSQL_ROOT_PASSWORD" 2>/dev/null'
  log "恢复完成: $f"
}

case "${1:-}" in
  backup) do_backup ;;
  restore)
    [[ $# -ge 2 ]] || { err 'restore 需要备份文件路径'; usage >&2; exit 2; }
    if [[ ${3:-} != --yes ]]; then
      read -r -p "将用 $2 覆盖当前数据库，输入 yes 确认: " ans
      [[ $ans == yes ]] || { log '已取消'; exit 0; }
    fi
    do_restore "$2"
    log "当前 visits 行数: $(row_count)"
    ;;
  list) ls -lh "$DIR"/*.sql.gz 2>/dev/null || log '暂无备份' ;;
  drill)
    before=$(row_count)
    log "演练开始，visits 行数: $before"
    do_backup
    db_exec 'mysql -uroot -p"$MYSQL_ROOT_PASSWORD" -e "DROP TABLE visits" "$MYSQL_DATABASE" 2>/dev/null'
    log '已删除 visits 表（模拟误删）'
    do_restore "$BACKUP_FILE"
    after=$(row_count)
    result=FAIL
    [[ $before == "$after" ]] && result=PASS
    line="$(date '+%F %T') drill backup=$(basename "$BACKUP_FILE") before=$before after=$after result=$result"
    echo "$line" >> "$DIR/drill.log"
    log "$line"
    [[ $result == PASS ]]
    ;;
  -h|--help) usage ;;
  "") err '缺少子命令'; usage >&2; exit 2 ;;
  *) err "未知子命令: $1"; usage >&2; exit 2 ;;
esac
