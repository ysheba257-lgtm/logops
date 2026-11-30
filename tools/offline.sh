#!/usr/bin/env bash
# tools/offline.sh — 断网准备
#   save：（联网时执行）拉取基础镜像并 docker save 到 images/*.tar；下载 Python wheel 到 api/wheels
#   load：（验收现场执行）本地缺镜像且 images/*.tar 存在时 docker load；init.sh / deploy.sh 会自动调用
set -euo pipefail
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$ROOT"
PROG=$(basename "$0")
LIST="$ROOT/conf/images.txt"
DIR="$ROOT/images"

log()  { printf '[%s] %s\n' "$(date '+%F %T')" "$*"; }
warn() { printf '[%s] WARN: %s\n' "$(date '+%F %T')" "$*" >&2; }
err()  { printf '[%s] ERROR: %s\n' "$(date '+%F %T')" "$*" >&2; }

usage() {
  cat <<EOF
用法: tools/$PROG <save|load|status>

  save    拉取 conf/images.txt 中的镜像并保存为 images/<名称>.tar；
          若本地已构建 logops-api:1.0 也一并保存；同时下载 Python wheel 到 api/wheels
  load    对每个本地缺失的镜像，若 images/ 下有对应 tar 则 docker load（幂等）
  status  列出每个镜像在本地是否存在、是否有离线包

退出码: 0 成功；1 失败；2 参数错误
EOF
}

tar_name() { printf '%s/%s.tar' "$DIR" "$(printf '%s' "$1" | tr '/:' '__')"; }
images() { awk 'NF && $1 !~ /^#/ {print $1}' "$LIST"; }
have() { docker image inspect "$1" >/dev/null 2>&1; }

cmd=${1:-}
case "$cmd" in
  -h|--help) usage; exit 0 ;;
  save|load|status) ;;
  "") err '缺少子命令'; usage >&2; exit 2 ;;
  *) err "未知子命令: $cmd"; usage >&2; exit 2 ;;
esac
[[ -f $LIST ]] || { err "缺少镜像清单 $LIST"; exit 1; }

case "$cmd" in
  save)
    mkdir -p "$DIR"
    mapfile -t imgs < <(images)
    have logops-api:1.0 && imgs+=(logops-api:1.0)
    for img in "${imgs[@]}"; do
      if [[ $img != logops-api:* ]]; then
        log "拉取 $img"
        docker pull "$img"
      fi
      log "保存 $img → $(tar_name "$img")"
      docker save -o "$(tar_name "$img")" "$img"
    done
    log '下载 Python wheel 到 api/wheels（使用与 Dockerfile 相同的基础镜像，保证平台一致）'
    py_img=$(awk '/^FROM/ {print $2; exit}' Dockerfile)
    docker run --rm -v "$ROOT/api:/w" "$py_img" \
      pip download --disable-pip-version-check -r /w/requirements.txt -d /w/wheels
    log "完成。把整个仓库（含 images/）拷到 U 盘即可离线部署：$(du -sh "$DIR" | awk '{print $1}')"
    ;;
  load)
    missing=0
    while read -r img; do
      if have "$img"; then
        log "  镜像 $img 已存在，跳过"
      elif [[ -f $(tar_name "$img") ]]; then
        log "  镜像 $img 缺失，从离线包加载"
        docker load -i "$(tar_name "$img")"
      else
        warn "  镜像 $img 缺失且无离线包，部署时将尝试在线拉取（断网会失败）"
        missing=$((missing + 1))
      fi
    done < <(images)
    if ! have logops-api:1.0 && [[ -f $(tar_name logops-api:1.0) ]]; then
      log '  加载预构建的 logops-api:1.0'
      docker load -i "$(tar_name logops-api:1.0)"
    fi
    [[ $missing -eq 0 ]] || warn "共 $missing 个镜像需要联网拉取；断网环境请先在联网机器执行 tools/$PROG save"
    ;;
  status)
    printf '%-32s %-8s %s\n' IMAGE LOCAL TAR
    while read -r img; do
      l=no; t=no
      have "$img" && l=yes
      [[ -f $(tar_name "$img") ]] && t=yes
      printf '%-32s %-8s %s\n' "$img" "$l" "$t"
    done < <(images; echo logops-api:1.0)
    ;;
esac
