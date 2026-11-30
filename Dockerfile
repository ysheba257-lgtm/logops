# logops-api 镜像（老师要求：Dockerfile 放仓库根目录，代码在 api/）
# 基础镜像选 python:3.12-slim（Debian/glibc）：
#   - 比 python:3.12 完整版小 800MB+，最终镜像约 150MB（要求 < 300MB）
#   - 不选 alpine：musl libc 与 manylinux 二进制 wheel 不兼容，离线 wheel 需另备一套
FROM python:3.12-slim-bookworm

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1 \
    PIP_NO_CACHE_DIR=1

WORKDIR /app

# 离线安装依赖：只从 api/wheels 找包，不访问 PyPI（验收机可能断网）
COPY api/requirements.txt /tmp/requirements.txt
COPY api/wheels/ /tmp/wheels/
RUN pip install --no-index --find-links=/tmp/wheels -r /tmp/requirements.txt \
 && rm -rf /tmp/wheels /tmp/requirements.txt

# 非 root 运行：创建固定 UID 的普通用户
RUN groupadd --system --gid 10001 app \
 && useradd --system --uid 10001 --gid app --home-dir /app --no-create-home --shell /usr/sbin/nologin app

COPY --chown=app:app api/app.py api/gunicorn.conf.py /app/

USER app

EXPOSE 5000

# 镜像自带的存活检查只看进程是否响应（不依赖数据库，单独 docker run 也能 healthy）；
# compose.yml 中会覆盖为 /api/health（包含数据库连通性）。
# slim 镜像没有 curl/wget，用 python 标准库发请求，避免为健康检查额外装包。
HEALTHCHECK --interval=10s --timeout=3s --start-period=10s --retries=3 \
  CMD ["python", "-c", "import urllib.request; urllib.request.urlopen('http://127.0.0.1:5000/api/ping', timeout=2)"]

CMD ["gunicorn", "-c", "gunicorn.conf.py", "app:app"]
