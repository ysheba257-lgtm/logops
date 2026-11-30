#!/usr/bin/env bash
# analyze.sh — M2 nginx 访问日志分析
# 输出 6 类指标：总请求数、独立 IP 数、TOP N URL、状态码分布、5xx 明细、按小时（或 --by minute 按分钟）请求趋势
# 生成 <out>/report.md 与 <out>/summary.csv，并在 <out>/history/ 留存带时间戳的副本。
# 只依赖 bash + coreutils + awk（兼容 Ubuntu 默认的 mawk）。
set -euo pipefail
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"
export LC_ALL=C          # 固定排序规则，保证与手工 sort/uniq 结果一致

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
PROG=$(basename "$0")

log() { printf '[%s] %s\n' "$(date '+%F %T')" "$*"; }
err() { printf '[%s] ERROR: %s\n' "$(date '+%F %T')" "$*" >&2; }

usage() {
  cat <<EOF
用法: ./$PROG --log <FILE> [--top N] [--out DIR] [--by hour|minute]

参数:
  --log FILE   nginx combined 格式访问日志（必填）；支持 .gz 压缩日志
  --top N      TOP URL 条数，正整数，默认 10
  --out DIR    报告输出目录，默认 $ROOT/out
  --by UNIT    请求趋势的时间粒度：hour（默认）或 minute
               现场演示几分钟内产生的流量用 minute 才能看出变化；
               时间全部取自 nginx 真实写入的日志时间戳
  -h, --help   显示本帮助

输出:
  DIR/report.md     6 类指标的 Markdown 报告（含手工核对命令）
  DIR/summary.csv   section,key,value 三列 CSV，可直接用 Excel 打开
  DIR/history/      每次分析的带时间戳副本

退出码: 0 成功；1 运行错误（文件不存在等）；2 参数错误
示例:
  ./$PROG --log data/logs/access.log --top 10 --out out
  ./$PROG --log data/logs/access.log --by minute      # 按分钟看趋势
EOF
}
bad_usage() { err "$*"; usage >&2; exit 2; }

[[ $# -eq 0 ]] && bad_usage '缺少参数'

LOG_FILE=""
TOP=10
OUT_DIR="$ROOT/out"
BY=hour
while [[ $# -gt 0 ]]; do
  case "$1" in
    --log)    [[ $# -ge 2 && -n $2 ]] || bad_usage '--log 需要一个文件路径'; LOG_FILE=$2; shift 2 ;;
    --log=*)  LOG_FILE=${1#*=}; shift ;;
    --top)    [[ $# -ge 2 && -n $2 ]] || bad_usage '--top 需要一个数字'; TOP=$2; shift 2 ;;
    --top=*)  TOP=${1#*=}; shift ;;
    --out)    [[ $# -ge 2 && -n $2 ]] || bad_usage '--out 需要一个目录'; OUT_DIR=$2; shift 2 ;;
    --out=*)  OUT_DIR=${1#*=}; shift ;;
    --by)     [[ $# -ge 2 && -n $2 ]] || bad_usage '--by 需要 hour 或 minute'; BY=$2; shift 2 ;;
    --by=*)   BY=${1#*=}; shift ;;
    -h|--help) usage; exit 0 ;;
    *) bad_usage "未知参数: $1" ;;
  esac
done

[[ -n $LOG_FILE ]] || bad_usage '缺少必填参数 --log'
[[ $TOP =~ ^[1-9][0-9]*$ ]] || bad_usage "--top 必须是正整数: $TOP"
[[ -n $OUT_DIR ]] || bad_usage '--out 不能为空'
case "$BY" in
  hour)   UNIT_CN=小时; RAW_LEN=15 ;;   # 原始日志里时间前缀的长度：30/Nov/2026:10:
  minute) UNIT_CN=分钟; RAW_LEN=18 ;;   # 30/Nov/2026:10:05:
  *) bad_usage "--by 只能是 hour 或 minute: $BY" ;;
esac
[[ -f $LOG_FILE ]] || { err "日志文件不存在: $LOG_FILE"; exit 1; }
[[ -r $LOG_FILE ]] || { err "日志文件不可读: $LOG_FILE"; exit 1; }

mkdir -p "$OUT_DIR/history" || { err "无法创建输出目录: $OUT_DIR"; exit 1; }
[[ -w $OUT_DIR ]] || { err "输出目录不可写: $OUT_DIR"; exit 1; }

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

# ---------- 1. 取快照 ----------
# nginx 在持续写日志，先复制一份快照再统计，保证 6 类指标基于同一批数据；
# 如果最后一行恰好写了一半（没有换行符），丢弃它。
RAW="$WORK/raw.log"
SNAP="$WORK/access.log"
case "$LOG_FILE" in
  *.gz) gzip -dc -- "$LOG_FILE" > "$RAW" || { err "解压失败: $LOG_FILE"; exit 1; } ;;
  *)    cat -- "$LOG_FILE" > "$RAW" ;;
esac
lines=$(wc -l < "$RAW")
head -n "$lines" "$RAW" > "$SNAP"
rm -f "$RAW"

log "分析 $LOG_FILE（快照 $lines 行）"

# ---------- 2. 计算指标 ----------
# 注意：不用 "| head -n N"——head 提前退出会让上游 sort 收到 SIGPIPE，
# 在 set -o pipefail 下整条管道返回 141 导致脚本中断；改用 awk 'NR<=n'（读完全部输入）。
total=$(wc -l < "$SNAP" | tr -d ' ')
unique_ips=$(awk '{print $1}' "$SNAP" | sort -u | wc -l | tr -d ' ')

awk '{print $7}' "$SNAP" | sort | uniq -c | sort -k1,1nr -k2,2 \
  | awk -v n="$TOP" 'NR<=n {print $1 "\t" $2}' > "$WORK/top.tsv"

awk '{c[$9]++} END {for (s in c) print s "\t" c[s]}' "$SNAP" | sort -k1,1 > "$WORK/status.tsv"

awk '{k=substr($9,1,1) "xx"; c[k]++} END {for (s in c) print s "\t" c[s]}' "$SNAP" \
  | sort -k1,1 > "$WORK/class.tsv"

# awk 的 c+0 保证无匹配时输出 0，而不是像 grep -c 那样返回非 0 退出码
err5xx=$(awk '$9 ~ /^5/ {c++} END {print c+0}' "$SNAP")

awk '$9 ~ /^5/ {print $9 "\t" $7}' "$SNAP" | sort | uniq -c | sort -k1,1nr -k2,2 \
  | awk '{print $2 "\t" $3 "\t" $1}' > "$WORK/5xx_url.tsv"

awk '$9 ~ /^5/ {print substr($4,2) "\t" $1 "\t" substr($6,2) "\t" $7 "\t" $9}' "$SNAP" \
  | tail -n 20 > "$WORK/5xx_recent.tsv"

# $4 形如 [30/Nov/2026:10:05:01 → 按小时 2026-11-30 10:00，按分钟 2026-11-30 10:05
awk -v by="$BY" 'BEGIN {
       split("Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec", m, " ")
       for (i = 1; i <= 12; i++) mon[m[i]] = sprintf("%02d", i)
     }
     {
       split(substr($4, 2), a, /[\/:]/)
       h = a[3] "-" mon[a[2]] "-" a[1] " " a[4] ":" (by == "minute" ? a[5] : "00")
       c[h]++
       if ($9 ~ /^5/) e[h]++
     }
     END { for (h in c) print h "\t" c[h] "\t" (e[h] + 0) }' "$SNAP" | sort > "$WORK/hourly.tsv"

first_time=$(awk 'NR==1 {print substr($4,2) " " substr($5,1,length($5)-1)}' "$SNAP")
last_time=$(awk 'END {if (NR) print substr($4,2) " " substr($5,1,length($5)-1)}' "$SNAP")
first_time=${first_time:--}
last_time=${last_time:--}
# 供报告里"手工核对"使用：最后一个小时/分钟在原始日志中的写法，如 30/Nov/2026:10: 或 30/Nov/2026:10:05:
last_hour_raw=$(awk -v n="$RAW_LEN" 'END {if (NR) print substr($4,2,n)}' "$SNAP")

generated_at=$(date '+%F %T %z')
log_abs=$(cd "$(dirname "$LOG_FILE")" && pwd)/$(basename "$LOG_FILE")

# ---------- 3. 生成 report.md ----------
pct() { awk -v a="$1" -v b="$2" 'BEGIN { if (b > 0) printf "%.2f%%", a * 100 / b; else printf "0.00%%" }'; }
md_esc() { sed 's/|/\\|/g'; }

REPORT_TMP="$OUT_DIR/.report.md.$$"
CSV_TMP="$OUT_DIR/.summary.csv.$$"

if [[ $log_abs == *.gz ]]; then reader="zcat $log_abs"; src="-"; else reader="cat $log_abs"; src=$log_abs; fi

{
  echo "# logops 访问日志分析报告"
  echo
  echo "| 项目 | 值 |"
  echo "|---|---|"
  echo "| 生成时间 | $generated_at |"
  echo "| 日志文件 | \`$log_abs\` |"
  echo "| 分析行数 | $total（分析开始时的快照，之后新写入的行不计入） |"
  echo "| 时间范围 | $first_time ~ $last_time |"
  echo
  echo "## 1. 总请求数"
  echo
  echo "**$total**"
  echo
  echo "## 2. 独立 IP 数"
  echo
  echo "**$unique_ips**"
  echo
  echo "## 3. TOP $TOP URL"
  echo
  echo "| 排名 | URL | 次数 | 占比 |"
  echo "|---:|---|---:|---:|"
  rank=0
  while IFS=$'\t' read -r cnt url; do
    rank=$((rank + 1))
    echo "| $rank | \`$(printf '%s' "$url" | md_esc)\` | $cnt | $(pct "$cnt" "$total") |"
  done < "$WORK/top.tsv"
  [[ $rank -eq 0 ]] && echo "| - | （无数据） | 0 | - |"
  echo
  echo "## 4. 状态码分布"
  echo
  echo "| 状态码 | 次数 | 占比 |"
  echo "|---|---:|---:|"
  while IFS=$'\t' read -r code cnt; do
    echo "| $code | $cnt | $(pct "$cnt" "$total") |"
  done < "$WORK/status.tsv"
  echo
  echo "按类别汇总："
  echo
  echo "| 类别 | 次数 | 占比 |"
  echo "|---|---:|---:|"
  while IFS=$'\t' read -r cls cnt; do
    echo "| $cls | $cnt | $(pct "$cnt" "$total") |"
  done < "$WORK/class.tsv"
  echo
  echo "## 5. 5xx 明细"
  echo
  echo "5xx 共 **$err5xx** 条，占全部请求 $(pct "$err5xx" "$total")。"
  echo
  if [[ $err5xx -gt 0 ]]; then
    echo "### 5.1 按状态码 + URL 汇总"
    echo
    echo "| 状态码 | URL | 次数 |"
    echo "|---|---|---:|"
    while IFS=$'\t' read -r code url cnt; do
      echo "| $code | \`$(printf '%s' "$url" | md_esc)\` | $cnt |"
    done < "$WORK/5xx_url.tsv"
    echo
    echo "### 5.2 最近 20 条"
    echo
    echo "| 时间 | IP | 方法 | URL | 状态码 |"
    echo "|---|---|---|---|---|"
    while IFS=$'\t' read -r t ip method url code; do
      echo "| $t | $ip | $method | \`$(printf '%s' "$url" | md_esc)\` | $code |"
    done < "$WORK/5xx_recent.tsv"
    echo
  fi
  echo "## 6. 按${UNIT_CN}请求趋势"
  echo
  echo "| ${UNIT_CN} | 请求数 | 其中 5xx | 趋势 |"
  echo "|---|---:|---:|---|"
  max=$(awk -F'\t' '$2 > m {m = $2} END {print m + 0}' "$WORK/hourly.tsv")
  while IFS=$'\t' read -r hour cnt e; do
    bar=$(awk -v c="$cnt" -v m="$max" 'BEGIN { n = (m > 0) ? int(c * 40 / m + 0.5) : 0; if (n < 1 && c > 0) n = 1; s = ""; for (i = 0; i < n; i++) s = s "#"; print s }')
    echo "| $hour | $cnt | $e | \`$bar\` |"
  done < "$WORK/hourly.tsv"
  echo
  echo "## 附：手工核对命令"
  echo
  echo "以下命令直接对原始日志计算，结果应与上文一致（若日志仍在增长，请先确认行数相同）："
  echo
  echo '```bash'
  echo "LOG=$log_abs"
  if [[ $src == "-" ]]; then
    echo "# 压缩日志：把下面的 \"\$LOG\" 换成 <($reader)"
  fi
  echo "wc -l < \"\$LOG\"                                                    # 1. 总请求数"
  echo "awk '{print \$1}' \"\$LOG\" | sort -u | wc -l                         # 2. 独立 IP 数"
  echo "awk '{print \$7}' \"\$LOG\" | sort | uniq -c | sort -rn | head -n $TOP   # 3. TOP URL"
  echo "awk '{print \$9}' \"\$LOG\" | sort | uniq -c                           # 4. 状态码分布"
  echo "awk '\$9 ~ /^5/' \"\$LOG\" | wc -l                                     # 5. 5xx 条数"
  if [[ -n $last_hour_raw ]]; then
    echo "grep -c '$last_hour_raw' \"\$LOG\"                            # 6. 最后一个${UNIT_CN}的请求数"
  fi
  echo '```'
} > "$REPORT_TMP"

# ---------- 4. 生成 summary.csv ----------
# 统一三列 section,key,value；文本字段加双引号并转义内部引号，Excel 可直接打开
{
  echo "section,key,value"
  awk -v ga="$generated_at" -v lf="$log_abs" -v ft="$first_time" -v lt="$last_time" \
    -v total="$total" -v ips="$unique_ips" -v e5="$err5xx" '
    function q(s) { gsub(/"/, "\"\"", s); return "\"" s "\"" }
    BEGIN {
      print "meta," q("generated_at") "," q(ga)
      print "meta," q("log_file") "," q(lf)
      print "meta," q("first_time") "," q(ft)
      print "meta," q("last_time") "," q(lt)
      print "summary," q("total_requests") "," total
      print "summary," q("unique_ips") "," ips
      print "summary," q("error_5xx") "," e5
    }'
  awk -F'\t' 'function q(s) { gsub(/"/, "\"\"", s); return "\"" s "\"" }
              {print "status_class," q($1) "," $2}' "$WORK/class.tsv"
  awk -F'\t' 'function q(s) { gsub(/"/, "\"\"", s); return "\"" s "\"" }
              {print "top_url," q($2) "," $1}' "$WORK/top.tsv"
  awk -F'\t' 'function q(s) { gsub(/"/, "\"\"", s); return "\"" s "\"" }
              {print "status," q($1) "," $2}' "$WORK/status.tsv"
  awk -F'\t' 'function q(s) { gsub(/"/, "\"\"", s); return "\"" s "\"" }
              {print "5xx_url," q($1 " " $2) "," $3}' "$WORK/5xx_url.tsv"
  # 按小时时 section 为 hourly / hourly_5xx，按分钟时为 minutely / minutely_5xx
  awk -F'\t' -v s="${BY}ly" 'function q(x) { gsub(/"/, "\"\"", x); return "\"" x "\"" }
              {print s "," q($1) "," $2; print s "_5xx," q($1) "," $3}' "$WORK/hourly.tsv"
} > "$CSV_TMP"

# 先写临时文件再 mv：nginx 托管的看板永远不会读到写了一半的报告
mv -f "$REPORT_TMP" "$OUT_DIR/report.md"
mv -f "$CSV_TMP" "$OUT_DIR/summary.csv"
stamp=$(date '+%Y%m%d-%H%M%S')
cp "$OUT_DIR/report.md" "$OUT_DIR/history/report-$stamp.md"
cp "$OUT_DIR/summary.csv" "$OUT_DIR/history/summary-$stamp.csv"

log "总请求 $total | 独立IP $unique_ips | 5xx $err5xx | ${UNIT_CN}数 $(wc -l < "$WORK/hourly.tsv" | tr -d ' ')"
log "已生成: $OUT_DIR/report.md"
log "已生成: $OUT_DIR/summary.csv"
