#!/usr/bin/env bash
# 一键拉取最新代码、构建前端+Go内嵌镜像并热替换 Sub2API 容器（保留 PostgreSQL/Redis 数据与日志轮转配置）
set -euo pipefail

APP_ROOT="${APP_ROOT:-/opt/sub2api-self}"
TARGET_BRANCH="${1:-}"

cd "${APP_ROOT}"

echo "[1/3] 同步最新代码..."
git fetch origin
if [[ -n "${TARGET_BRANCH}" ]]; then
  git checkout "${TARGET_BRANCH}"
  git pull --ff-only origin "${TARGET_BRANCH}"
else
  git pull --ff-only
fi

echo "[2/3] 构建自定义镜像 sub2api:self (前端 Vite + Go embed)..."
sudo docker build -t sub2api:self \
  --build-arg GOPROXY="${GOPROXY:-https://proxy.golang.org,direct}" \
  --build-arg GOSUMDB="${GOSUMDB:-sum.golang.org}" \
  -f "${APP_ROOT}/Dockerfile" \
  "${APP_ROOT}"

cat <<'OVERRIDE_EOF' > "${APP_ROOT}/deploy/docker-compose.override.yml"
services:
  sub2api:
    image: sub2api:self
OVERRIDE_EOF

echo "[3/3] 热替换 sub2api 容器（PostgreSQL 与 Redis 数据无损保留）..."
cd "${APP_ROOT}/deploy"
sudo docker compose -f docker-compose.local.yml -f docker-compose.override.yml up -d sub2api
sudo docker image prune -f

echo "等待健康检查就绪..."
for i in {1..15}; do
  if curl -fsS http://127.0.0.1:8080/health >/dev/null 2>&1; then
    echo "更新完成："
    curl -fsS http://127.0.0.1:8080/health && echo ""
    exit 0
  fi
  sleep 2
done

echo "警告：容器启动超时，请检查日志 sudo docker compose -f docker-compose.local.yml logs --tail=50 sub2api" >&2
exit 1
