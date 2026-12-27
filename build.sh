#!/usr/bin/env bash
# ================================================
# QwenPaw-Data-LP 构建脚本
# ------------------------------------------------
# 职责：在 Docker 构建容器内完成依赖安装（uv sync）、统一前端产物准备与
#       自检，产出**预装运行时**的自包含制品：
#
#   构建产物  build/qwenpaw-data-lp-2.0.0-lp.<N>.tar.gz
#   包内路径  qwenpaw-data-release/opt/qwenpaw-data/{.venv,packages,scripts,frontend,build-info.json}
#
# 设计要点（见 docs/plan/20261227-QwenPaw-Data二次开发与双槽部署准备计划.md §5）：
#   - 构建在 Docker 内进行（python:3.12-slim-bookworm + uv），不污染源码树；
#   - .venv 安装在精确路径 /opt/qwenpaw-data/.venv（与目标容器内一致），
#     避免 venv 不可重定位问题；部署时薄 Dockerfile 直接 COPY；
#   - 统一前端（frontend/）来自 PyPI qwenpaw-data-console==2.0.0 wheel 的
#     预构建 static/chat（上游源码树无该目录）；
#   - 构建要求 git 工作区干净，build-info.json 写入 commit/分支/uv.lock 哈希等自证信息；
#   - 依赖安装一律走阿里云 PyPI 源。
#
# 用法：
#   bash build.sh [--lp <N>] [--fast]
#     --lp <N>  制品序号（默认：扫描 build/ 已有 lpx，取 max+1，起始 1）
#     --fast    跳过 pytest 与 ruff（仍执行 compileall 与 import/CLI 自检）
# ================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

NAME="qwenpaw-data-lp"
BASE_VERSION="2.0.0"
UPSTREAM_TAG="v2.0.0"
CONSOLE_VERSION="2.0.0"
NEO4J_VERSION="5.20-community"
APOC_VERSION="5.20.0"
BUILDER_IMAGE="${QWENPAW_BUILDER_IMAGE:-qwenpaw-data-builder:1.0}"
UV_CACHE_VOLUME="${QWENPAW_UV_CACHE_VOLUME:-qwenpaw-uv-cache}"
BUILD_DIR="$SCRIPT_DIR/build"
LP_NO=""
QUALITY="full"

usage() {
    sed -n '2,28p' "$0" | sed 's/^# \{0,1\}//'
}

while [ $# -gt 0 ]; do
    case "$1" in
        --lp)
            [ -n "${2:-}" ] || { echo "✗ --lp 需要序号 N" >&2; exit 1; }
            LP_NO="$2"; shift ;;
        --lp=*) LP_NO="${1#*=}" ;;
        --fast) QUALITY="fast" ;;
        -h|--help) usage; exit 0 ;;
        *) echo "✗ 未知参数: $1（用法: bash build.sh [--lp <N>] [--fast]）" >&2; exit 1 ;;
    esac
    shift
done

if [ -z "$LP_NO" ]; then
    LP_NO="$(ls -1 "$BUILD_DIR"/${NAME}-${BASE_VERSION}-lp.*.tar.gz 2>/dev/null \
        | sed -nE "s|.*-lp\.([0-9]+)\.tar\.gz$|\1|p" | sort -n | tail -1 || true)"
    LP_NO=$(( ${LP_NO:-0} + 1 ))
fi
if ! echo "$LP_NO" | grep -qE '^[0-9]+$' || [ "$LP_NO" -lt 1 ]; then
    echo "✗ 非法制品序号: $LP_NO（应为正整数）" >&2
    exit 1
fi

ARTIFACT_VERSION="${BASE_VERSION}-lp.${LP_NO}"
ARTIFACT_NAME="${NAME}-${ARTIFACT_VERSION}.tar.gz"
ARTIFACT_PATH="$BUILD_DIR/$ARTIFACT_NAME"

echo "=== QwenPaw-Data-LP 构建 ==="
echo "上游版本:   ${BASE_VERSION} (${UPSTREAM_TAG})"
echo "制品版本:   ${ARTIFACT_VERSION}"
echo "质量门禁:   ${QUALITY}"
echo "构建容器:   ${BUILDER_IMAGE}"
echo "输出制品:   ${ARTIFACT_PATH}"
echo "构建日期:   $(date '+%Y-%m-%d %H:%M:%S')"
echo "=========================================="

echo ""
echo "--- Step 1: 环境与工作区检查 ---"
if ! command -v docker >/dev/null 2>&1; then
    echo "✗ 未找到 docker，无法运行构建容器" >&2
    exit 1
fi
if ! command -v git >/dev/null 2>&1; then
    echo "✗ 未找到 git" >&2
    exit 1
fi
if [ -n "$(git status --porcelain)" ]; then
    echo "✗ git 工作区不干净，请先提交/清理后再构建（build-info 需记录干净 commit）：" >&2
    git status --short | sed 's/^/    /' >&2
    exit 1
fi
GIT_COMMIT="$(git rev-parse HEAD)"
GIT_BRANCH="$(git rev-parse --abbrev-ref HEAD)"
UV_LOCK_SHA256="$(sha256sum uv.lock | awk '{print $1}')"
echo "✓ commit=${GIT_COMMIT} branch=${GIT_BRANCH}"

if ! docker image inspect "$BUILDER_IMAGE" >/dev/null 2>&1; then
    echo "构建器镜像 ${BUILDER_IMAGE} 不存在，自动构建..."
    TMP_BUILDER="$(mktemp -d /tmp/qwenpaw-builder-XXXXXX)"
    cat > "$TMP_BUILDER/Dockerfile" <<'EOF'
FROM python:3.12-slim-bookworm

ARG PIP_INDEX_URL=https://mirrors.aliyun.com/pypi/simple/
ARG PIP_TRUSTED_HOST=mirrors.aliyun.com

ENV PIP_INDEX_URL=${PIP_INDEX_URL} \
    PIP_TRUSTED_HOST=${PIP_TRUSTED_HOST} \
    UV_DEFAULT_INDEX=${PIP_INDEX_URL} \
    UV_INDEX_URL=${PIP_INDEX_URL} \
    UV_INSECURE_HOST=${PIP_TRUSTED_HOST} \
    UV_LINK_MODE=copy \
    PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    TZ=Asia/Shanghai \
    PATH="/opt/uv-tool/bin:${PATH}"

RUN sed -i 's|deb.debian.org|mirrors.aliyun.com|g' /etc/apt/sources.list.d/debian.sources \
    && apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates curl git unzip procps tzdata \
    && rm -rf /var/lib/apt/lists/* \
    && python3 -m venv /opt/uv-tool \
    && /opt/uv-tool/bin/pip install --no-cache-dir --index-url "${PIP_INDEX_URL}" --trusted-host "${PIP_TRUSTED_HOST}" uv

WORKDIR /opt/qwenpaw-data
EOF
    docker build -t "$BUILDER_IMAGE" "$TMP_BUILDER" >/dev/null
    rm -rf "$TMP_BUILDER"
fi
docker volume create "$UV_CACHE_VOLUME" >/dev/null
echo "✓ docker / builder / uv cache 就绪"

STAGE="$(mktemp -d /tmp/qwenpaw-build-XXXXXX)"
trap 'rm -rf "$STAGE"' EXIT
mkdir -p "$STAGE/src"

echo ""
echo "--- Step 2: 复制源码到临时构建目录 ---"
# 用 git archive 从已提交的 HEAD 导出源码，保证与 commit 一致且不含未跟踪文件。
# 跳过 .env.example 与 .npmrc（运行时/构建均不需要；部分受限环境会在工作区拦截这类点文件）。
git archive HEAD | tar -x -C "$STAGE/src" --exclude='.env.example' --exclude='.npmrc'
test -f "$STAGE/src/pyproject.toml" && test -f "$STAGE/src/uv.lock"
# 构建期把 lock 中的官方源 URL 重写到阿里云镜像（仅临时副本；制品内保留仓库原版 uv.lock）。
# 说明：uv.lock 锁定的文件 hash 与镜像一致，仅下载 URL 前缀不同。
sed -i \
    -e 's|https://pypi.org/simple|https://mirrors.aliyun.com/pypi/simple/|g' \
    -e 's|https://files.pythonhosted.org/packages/|https://mirrors.aliyun.com/pypi/packages/|g' \
    "$STAGE/src/uv.lock"
echo "✓ 源码已就绪 ($(du -sh "$STAGE/src" | cut -f1))"

echo ""
echo "--- Step 3: 构建容器内安装依赖、准备前端与自检 ---"
DOCKER_ENV=(
    -e PIP_INDEX_URL=https://mirrors.aliyun.com/pypi/simple/
    -e PIP_TRUSTED_HOST=mirrors.aliyun.com
    -e UV_DEFAULT_INDEX=https://mirrors.aliyun.com/pypi/simple/
    -e UV_INDEX_URL=https://mirrors.aliyun.com/pypi/simple/
    -e UV_INSECURE_HOST=mirrors.aliyun.com
    -e UV_LINK_MODE=copy
)
docker run --rm \
    "${DOCKER_ENV[@]}" \
    -v "$STAGE/src":/opt/qwenpaw-data \
    -v "$UV_CACHE_VOLUME":/root/.cache/uv \
    -w /opt/qwenpaw-data \
    "$BUILDER_IMAGE" \
    bash -euc "
        set -euo pipefail
        echo \"uv \$(uv --version)\"
        python3 -c 'import sys;print(\"python\", sys.version.split()[0])'

        if [ '$QUALITY' = 'full' ]; then
            echo '[3.1] 安装开发依赖（含 pytest/ruff 所需）...'
            uv sync --all-packages --frozen
            echo '[3.2] 静态门禁 compileall / ruff / pytest ...'
            .venv/bin/python -m compileall -q -x '(\.venv|node_modules|__pycache__)' packages scripts examples
            uvx --from ruff==0.12.12 ruff check packages scripts examples tests --select E9,F63,F7,F811,F82,F841
            .venv/bin/python -m pytest -q
            echo '[3.3] 切换为运行时依赖（--no-dev）...'
            uv sync --all-packages --no-dev --frozen
        else
            echo '[3.1/3.2] fast 模式：安装运行时依赖（--no-dev）并做 compileall ...'
            uv sync --all-packages --no-dev --frozen
            .venv/bin/python -m compileall -q -x '(\.venv|node_modules|__pycache__)' packages scripts
        fi

        echo '[3.4] 安装预构建统一前端 wheel: qwenpaw-data-console==${CONSOLE_VERSION} ...'
        uv pip install --python .venv/bin/python --force-reinstall --no-deps qwenpaw-data-console==${CONSOLE_VERSION}
        test -f .venv/lib/python3.12/site-packages/qwenpaw_data/console/static/chat/index.html
        rm -rf frontend
        cp -r .venv/lib/python3.12/site-packages/qwenpaw_data/console/static/chat frontend

        echo '[3.5] 自检：模块导入 / CLI / 前端入口 ...'
        .venv/bin/python -c 'import qwenpaw_data.host.core.api.app, context_manager, qwenpaw_data_auth; print(\"imports ok\")'
        .venv/bin/qwenpaw-data --help >/dev/null && echo 'cli qwenpaw-data ok'
        .venv/bin/qwenpaw-data-console --help >/dev/null && echo 'cli qwenpaw-data-console ok'
        test -f frontend/index.html
        echo 'self-check ok'
    "
PY_VERSION="$(docker run --rm -v "$STAGE/src":/opt/qwenpaw-data -w /opt/qwenpaw-data "$BUILDER_IMAGE" .venv/bin/python -c 'import sys;print(sys.version.split()[0])')"
echo "✓ 依赖安装与自检完成 (python ${PY_VERSION})"

echo ""
echo "--- Step 4: 组装 release 目录与 build-info.json ---"
RELEASE_ROOT="$STAGE/release"
OPT_DIR="$RELEASE_ROOT/qwenpaw-data-release/opt/qwenpaw-data"
mkdir -p "$OPT_DIR"
mv "$STAGE/src/.venv" "$OPT_DIR/.venv"
mv "$STAGE/src/packages" "$OPT_DIR/packages"
mv "$STAGE/src/scripts" "$OPT_DIR/scripts"
mv "$STAGE/src/frontend" "$OPT_DIR/frontend"
cp "$STAGE/src/pyproject.toml" "$OPT_DIR/pyproject.toml"
cp "$SCRIPT_DIR/uv.lock" "$OPT_DIR/uv.lock"
find "$OPT_DIR/packages" -name '__pycache__' -type d -prune -exec rm -rf {} + 2>/dev/null || true
find "$OPT_DIR/scripts" -name '__pycache__' -type d -prune -exec rm -rf {} + 2>/dev/null || true

BUILD_TIME="$(date '+%Y-%m-%dT%H:%M:%S%z')"
python3 - "$OPT_DIR/build-info.json" <<PY
import json, sys
info = {
    "name": "${NAME}",
    "upstream_version": "${BASE_VERSION}",
    "upstream_tag": "${UPSTREAM_TAG}",
    "artifact_version": "${ARTIFACT_VERSION}",
    "git_commit": "${GIT_COMMIT}",
    "git_branch": "${GIT_BRANCH}",
    "git_dirty": "no",
    "build_time": "${BUILD_TIME}",
    "python_version": "${PY_VERSION}",
    "uv_lock_sha256": "${UV_LOCK_SHA256}",
    "console_assets_source": "wheel",
    "console_version": "${CONSOLE_VERSION}",
    "node_version": "",
    "components": {
        "neo4j": "${NEO4J_VERSION}",
        "apoc": "${APOC_VERSION}",
    },
}
with open(sys.argv[1], "w", encoding="utf-8") as f:
    json.dump(info, f, ensure_ascii=False, indent=2)
    f.write("\n")
PY
cat "$OPT_DIR/build-info.json"

echo ""
echo "--- Step 5: 打包与校验 ---"
mkdir -p "$BUILD_DIR"
tar --owner=0 --group=0 -czf "$ARTIFACT_PATH" -C "$RELEASE_ROOT" qwenpaw-data-release
if [ -n "$(git status --porcelain)" ]; then
    echo "✗ 构建后 git 工作区变脏，疑似生成了未忽略文件：" >&2
    git status --short | sed 's/^/    /' >&2
    rm -f "$ARTIFACT_PATH"
    exit 1
fi
echo "✓ 制品: ${ARTIFACT_PATH} ($(du -h "$ARTIFACT_PATH" | cut -f1))"
sha256sum "$ARTIFACT_PATH"
echo "✓ 顶层目录: $(tar -tzf "$ARTIFACT_PATH" | head -1)"
echo "✓ 构建完成: ${ARTIFACT_VERSION} (commit ${GIT_COMMIT}, branch ${GIT_BRANCH})"
