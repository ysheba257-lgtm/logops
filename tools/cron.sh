#!/usr/bin/env bash
# tools/cron.sh — 安装 / 移除 / 查看 logops 的 crontab（幂等：用 BEGIN/END 标记整块替换）
set -euo pipefail
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
PROG=$(basename "$0")
TEMPLATE="$ROOT/conf/crontab.template"
BEGIN='# BEGIN logops'
END='# END logops'

usage() {
  cat <<EOF
用法: tools/$PROG <install|remove|show>

  install  渲染 conf/crontab.template（__ROOT__ → $ROOT）并写入当前用户 crontab；
           重复执行只会替换 logops 区块，不会重复添加
  remove   删除 logops 区块，保留用户的其他定时任务
  show     显示当前 crontab 中的 logops 区块
退出码: 0 成功；1 失败；2 参数错误
EOF
}

current() { crontab -l 2>/dev/null || true; }     # 没有 crontab 时 crontab -l 返回 1，这里视为空
strip()   { awk -v b="$BEGIN" -v e="$END" '$0 == b {skip = 1; next} $0 == e {skip = 0; next} !skip'; }

case "${1:-}" in
  install|remove|show)
    command -v crontab >/dev/null 2>&1 || { echo 'ERROR: 缺少 crontab（apt install cron）' >&2; exit 1; } ;;
esac

case "${1:-}" in
  install)
    [[ -f $TEMPLATE ]] || { echo "ERROR: 缺少 $TEMPLATE" >&2; exit 1; }
    mkdir -p "$ROOT/data/logs"
    {
      current | strip
      echo "$BEGIN"
      sed "s#__ROOT__#$ROOT#g" "$TEMPLATE"
      echo "$END"
    } | crontab -
    echo "已安装 logops 定时任务（输出写入 $ROOT/data/logs/cron.log）："
    current | awk -v b="$BEGIN" -v e="$END" '$0 == b {p = 1} p; $0 == e {p = 0}'
    ;;
  remove)
    current | strip | crontab -
    echo '已移除 logops 定时任务'
    ;;
  show)
    current | awk -v b="$BEGIN" -v e="$END" '$0 == b {p = 1} p; $0 == e {p = 0}'
    ;;
  -h|--help) usage ;;
  "") echo 'ERROR: 缺少子命令' >&2; usage >&2; exit 2 ;;
  *) echo "ERROR: 未知子命令: $1" >&2; usage >&2; exit 2 ;;
esac
