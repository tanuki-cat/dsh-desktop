#!/bin/sh
# Stage a bundled runtime for one platform (docs/design-task-feat-dsh-bundled-runtime.md §5).
#
# 用法: NODE_OS=win NODE_ARCH=x64 sh scripts/stage-runtime.sh <runtime 目录>
#
# 可覆盖：NODE_VERSION / NODE_OS / NODE_ARCH / DSH_VERSION / PNPM_VERSION /
#         DSHMARKET_VERSION / DSH_ZOD_OVERRIDE / CACHE_DIR / PYTHON
#
# 安装完 dsh 后先按 docs/design-task-fix-bundled-runtime-size.md 的 P1 规则裁剪
# （类型声明 / TS 源码 / *.pdb / 外平台 prebuild / node 头文件 / pnpm 重复二进制 /
# 所有平台残留的 LibreOffice wasm），再生成许可清单并过闸门。
#
# 与 Makefile 里的 runtime-stage 等价，但**不依赖 make**，因此能在 Windows 的 Git Bash 里跑：
# 原生安装是唯一能拿到正确平台原生模块的方式（在 macOS 上用 --os=win32 装 koffi 会去编译，
# 实测直接失败）。
set -eu

out=${1:?用法: stage-runtime.sh <runtime 目录>}
node_version=${NODE_VERSION:-24.24.0}
dsh_version=${DSH_VERSION:-0.3.0-rc.4}
pnpm_version=${PNPM_VERSION:-12.3.4}
dshmarket_version=${DSHMARKET_VERSION:-1.88.4}
# 67 个 @deepseek-ai/* 包精确 pin zod 4.6.6，而 npm 全局安装没有 overrides，会为每个包
# 各装一份（实测 68 份 / 393 MB）；项目布局安装 + 这个 override 才能收敛成一份。
zod_override=${DSH_ZOD_OVERRIDE:-4.6.6}
cache=${CACHE_DIR:-.runtime-cache}
python=${PYTHON:-python3}
here=$(cd "$(dirname "$0")" && pwd)
lock="$here/../src-tauri/runtime.lock"

host_os=$(uname -s | tr "[:upper:]" "[:lower:]")
case "$host_os" in
  darwin) default_os=darwin ;;
  linux) default_os=linux ;;
  mingw*|msys*|cygwin*) default_os=win ;;
  *) echo "无法识别的系统: $host_os" >&2; exit 2 ;;
esac
node_os=${NODE_OS:-$default_os}

host_arch=$(uname -m)
case "$host_arch" in
  arm64|aarch64) default_arch=arm64 ;;
  x86_64|amd64) default_arch=x64 ;;
  *) echo "无法识别的架构: $host_arch" >&2; exit 2 ;;
esac
node_arch=${NODE_ARCH:-$default_arch}

dist="node-v$node_version-$node_os-$node_arch"
case "$node_os" in
  win) tarball="$dist.zip" ;;
  linux) tarball="$dist.tar.xz" ;;
  *) tarball="$dist.tar.gz" ;;
esac
base_url="https://nodejs.org/dist/v$node_version"

mkdir -p "$cache"
# npm 的 --cache 与 pnpm 的 --store-dir 都按**当前目录**解析相对路径：本脚本后面会 cd 进
# dsh-prefix/lib 做项目安装，相对路径会把缓存写到产物里（review #12 的同类问题）。
cache=$(cd "$cache" && pwd)
if [ ! -f "$cache/$tarball" ]; then
  echo "下载 $tarball"
  curl -fsSL -o "$cache/$tarball" "$base_url/$tarball"
fi

# 信任链钉在仓库里的 src-tauri/runtime.lock：只校验下载来的 SHASUMS256.txt 等于把信任交给
# TLS，清单被换掉时发现不了（review P2-12）。
echo "校验 ${tarball}（对照 src-tauri/runtime.lock）"
curl -fsSL -o "$cache/SHASUMS256-$node_os-$node_arch.txt" "$base_url/SHASUMS256.txt"
grep " $tarball$" "$lock" > "$cache/.locked" \
  || { echo "$lock 里没有 $tarball 的 SHA256，先补上再打包" >&2; exit 1; }
(cd "$cache" && grep " $tarball$" "SHASUMS256-$node_os-$node_arch.txt" > .downloaded \
  && cmp -s .locked .downloaded \
  || { echo "下载的 SHASUMS256.txt 与 runtime.lock 不一致：$tarball" >&2; exit 1; })
(cd "$cache" && (shasum -a 256 -c .locked 2>/dev/null || sha256sum -c .locked) && rm -f .locked .downloaded)

echo "组装 $out"
# 整体清空（只留 README.md 这个非空 marker）：只删四个已知子目录时，别的平台/上一次的残留
# 会被 bundle.resources 静默打进包（review P1-8）。
if [ -d "$out" ]; then
  find "$out" -mindepth 1 -maxdepth 1 ! -name README.md -exec rm -rf {} +
fi
rm -rf "$cache/unpacked" && mkdir -p "$cache/unpacked" "$out"
case "$node_os" in
  # Windows runner's Git Bash has no unzip (v0.5.5 died here with exit 127), and tar there
  # is GNU tar which cannot read zip. Python is already required below for prune and
  # notices, and zipfile handles the official Node zip without extra tools. Do not branch
  # on `command -v unzip`: MSYS may resolve a Windows unzip that mishandles POSIX paths.
  # Mode bits are not preserved, but Windows launches .exe/.cmd regardless.
  win) "$python" -m zipfile -e "$cache/$tarball" "$cache/unpacked" ;;
  *) tar -xf "$cache/$tarball" -C "$cache/unpacked" ;;
esac
# 下面要在 dsh-prefix/lib 里 cd 安装，$out 若是相对路径会指错地方。
out=$(cd "$out" && pwd)
mv "$cache/unpacked/$dist" "$out/node"

# 用自带 node 跑它自带的 npm：不依赖 PATH，也不依赖平台的 shim 脚本。
# python -m zipfile does not restore Unix mode bits, and Git Bash on Windows treats an extracted
# .exe without +x as non-executable ([ -x ] false), so check existence like check-runtime-stage.sh
# does for *.exe. Only the Windows archive takes this branch; Unix targets still require +x.
node_bin=$out/node/bin/node
if [ "$node_os" = win ]; then
  [ -f "$out/node/node.exe" ] && node_bin=$out/node/node.exe
else
  [ -x "$node_bin" ] || node_bin=$out/node/node.exe
  [ -x "$node_bin" ] || node_bin=""
fi
[ -n "$node_bin" ] && [ -f "$node_bin" ] || { echo "自带 node 不存在: $out/node" >&2; exit 3; }
npm_cli=$out/node/lib/node_modules/npm/bin/npm-cli.js
[ -f "$npm_cli" ] || npm_cli=$out/node/node_modules/npm/bin/npm-cli.js
[ -f "$npm_cli" ] || { echo "自带 npm 不存在: $out/node" >&2; exit 3; }

echo "安装 dsh $dsh_version 到 dsh-prefix（项目布局，overrides.zod=${zod_override}）"
# 项目布局（<prefix>/lib/node_modules）与原来的全局前缀一致：src-tauri/src/lib.rs 的
# DSH_JS_SUFFIXES 两项都认，check-runtime-stage.sh 检查的路径也不变。区别只是多了一个
# package.json，让 npm 能应用 overrides。
mkdir -p "$out/dsh-prefix/lib"
cat > "$out/dsh-prefix/lib/package.json" <<JSON
{
  "name": "dsh-bundled-runtime",
  "private": true,
  "version": "0.0.0",
  "dependencies": {
    "@deepseek-ai/dsh": "$dsh_version"
  },
  "overrides": {
    "zod": "$zod_override"
  }
}
JSON
(cd "$out/dsh-prefix/lib" && "$node_bin" "$npm_cli" install --omit=dev \
  --cache "$cache/npm" --no-fund --no-audit --loglevel=error)

echo "安装 pnpm $pnpm_version 到 tools"
"$node_bin" "$npm_cli" install -g --prefix "$out/tools" \
  --cache "$cache/npm" --no-fund --no-audit --loglevel=error "pnpm@$pnpm_version"

echo "生成 profile 模板（含插件市场 dshmarket@${dshmarket_version}）"
# `cache` defaults to the RELATIVE `.runtime-cache`, and make-profile-template.sh runs
# `pnpm install` from inside `$dest`. pnpm resolves a relative --store-dir against the project
# directory, so the store landed in `profile-template/.runtime-cache/pnpm-store`: shipped in the
# portable bundle, copied into the user profile on first seed, and never cached by CI (which
# caches the real `.runtime-cache`). Absolute, like the Makefile already passes.
mkdir -p "$cache"
store_dir="$(cd "$cache" && pwd)/pnpm-store"
# The tools prefix holds the pnpm this script just installed; passing it keeps the template on
# the same pnpm the bundle ships instead of whatever happens to be on PATH. npm puts the shim
# in the prefix root on Windows and in `bin/` elsewhere, and make-profile-template.sh accepts
# either as long as it can execute it.
tools_bin="$out/tools/bin"
[ -x "$tools_bin/pnpm" ] || tools_bin="$out/tools"
# pnpm is a `#!/usr/bin/env node` script: put the bundled node first, as the Makefile does, so the
# template is built by the node that ships rather than whatever happens to be on PATH.
node_dir=$(cd "$(dirname "$node_bin")" && pwd)
PATH="$node_dir:$PATH" PNPM_STORE_DIR="$store_dir" sh "$here/make-profile-template.sh" \
  "$out/profile-template" "$dshmarket_version" "$tools_bin"

echo "裁剪运行时不可达载荷（类型/源码/pdb/外平台 prebuild/node 头文件/pnpm 重复/LibreOffice wasm）"
prune_platform=$node_os
if [ "$prune_platform" = win ]; then
  prune_platform=win32
fi
"$python" "$here/prune-runtime.py" "$out" --platform "$prune_platform" --arch "$node_arch"

if command -v xattr >/dev/null 2>&1; then
  xattr -cr "$out" 2>/dev/null || true
fi
"$python" "$here/write_third_party_notices.py" \
  "$out" "$node_version" "$dsh_version" "$pnpm_version" "$dshmarket_version"
sh "$here/check-runtime-stage.sh" "$out"
du -sh "$out" 2>/dev/null || true
