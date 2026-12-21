#!/bin/sh
# check-runtime-stage.sh 的自检：用假目录验证闸门本身有效。
#
# 用法: sh scripts/tests/check-runtime-stage-test.sh
#
# 闸门失效是无声的 —— 校验通过、发布照常，问题要等到用户那里才出现（review P0-1 / P1-9 都是
# 这一类）。所以每条实测过的失效路径都在这里造一个反例。
set -eu

here=$(cd "$(dirname "$0")" && pwd)
gate=$(cd "$here/.." && pwd)/check-runtime-stage.sh
[ -f "$gate" ] || { echo "找不到被测脚本: $gate" >&2; exit 2; }

# 两条实测过的失效路径各造一个反例，避免闸门再被无声地绕过（review P0-1 / P1-9）。
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
# 固定成 darwin（宿主相关判断不参与），平台相关的 LibreOffice 分支另外用 DSH_RUNTIME_PLATFORM 显式覆盖。
loose="DSH_RUNTIME_MIN_FILES=0 DSH_RUNTIME_MAX_FILES=99999999 DSH_RUNTIME_MAX_MB=99999 DSH_RUNTIME_PLATFORM=darwin"

mkdir -p "$tmp/missing/node/bin"
printf '#!/bin/sh\necho v0.0.0\n' > "$tmp/missing/node/bin/node"
chmod +x "$tmp/missing/node/bin/node"
status=0
env $loose sh "$gate" "$tmp/missing" >/dev/null 2>&1 || status=$?
if [ "$status" = "0" ]; then
  echo "自检失败：缺少必需内容的目录没有让校验失败" >&2
  exit 1
fi

full="$tmp/full"
mkdir -p "$full/node/bin" "$full/node/lib/node_modules/npm/bin" \
  "$full/dsh-prefix/lib/node_modules/@deepseek-ai/dsh/lib" \
  "$full/tools/bin" "$full/profile-template/node_modules/dshmarket"
printf '#!/bin/sh\necho v0.0.0\n' > "$full/node/bin/node"
chmod +x "$full/node/bin/node"
: > "$full/node/lib/node_modules/npm/bin/npm-cli.js"
: > "$full/dsh-prefix/lib/node_modules/@deepseek-ai/dsh/package.json"
printf '#!/bin/sh\n' > "$full/dsh-prefix/lib/node_modules/@deepseek-ai/dsh/lib/bin.js"
: > "$full/tools/bin/pnpm"
: > "$full/profile-template/package.json"
: > "$full/profile-template/node_modules/dshmarket/package.json"
: > "$full/profile-template/pnpm-lock.yaml"
: > "$full/THIRD-PARTY-NOTICES.md"
chmod +x "$full/tools/bin/pnpm"
# P1+P2 之后 staging 的最低要求：单份 zod、走原生 LibreOffice 引擎（dsh rc.4 起所有平台都不再装 wasm）。
mkdir -p "$full/dsh-prefix/lib/node_modules/zod" \
  "$full/dsh-prefix/lib/node_modules/@deepseek-ai/libreoffice-kit-darwin-arm64"
: > "$full/dsh-prefix/lib/node_modules/zod/package.json"
: > "$full/dsh-prefix/lib/node_modules/@deepseek-ai/libreoffice-kit-darwin-arm64/package.json"

# 每条闸门各造一个反例：闸门失效是无声的，只有"必须失败"的用例能证明它还在工作。
# $1 是反例名称，$2 是造出该状态后必须让闸门失败的说明。
expect_fail() {
  status=0
  env $loose sh "$gate" "$full" >/dev/null 2>&1 || status=$?
  if [ "$status" = "0" ]; then
    echo "自检失败：$1 没有让校验失败（$2）" >&2
    exit 1
  fi
}

expect_pass() {
  status=0
  env $loose sh "$gate" "$full" >/dev/null 2>&1 || status=$?
  if [ "$status" != "0" ]; then
    echo "自检失败：$1 让校验失败了（$2）" >&2
    exit 1
  fi
}

expect_pass "干净的假目录" "闸门本身失效：连正常 staging 都通不过"

# 1) 可执行位：node / pnpm 丢 +x 后仍能"存在"，这一条曾完全放行（review A2）。
chmod -x "$full/node/bin/node"
expect_fail "node 没有可执行位" "丢 +x 的 node 会被打进包，用户那里一拉 harness 就失败"
chmod +x "$full/node/bin/node"
chmod -x "$full/tools/bin/pnpm"
expect_fail "pnpm 没有可执行位" "插件安装会以 127 退出"
chmod +x "$full/tools/bin/pnpm"

# 2) 绝对符号链接：会被解引用，把宿主机文件复制进包。
ln -s /usr/bin/true "$full/node/bin/absolute-link"
expect_fail "绝对符号链接" "宿主文件会被复制进包"
rm -f "$full/node/bin/absolute-link"

# 3) 悬空符号链接：tauri build 直接失败。
ln -s "$full/does-not-exist" "$full/node/bin/dangling-link"
expect_fail "悬空符号链接" "tauri build 会在资源路径上失败"
rm -f "$full/node/bin/dangling-link"

# 4) profile 模板里混进 pnpm store：会被打进包并播种进用户 profile。
mkdir -p "$full/profile-template/.runtime-cache/pnpm-store"
expect_fail "模板内的 pnpm store" "构建缓存会进包并进用户 profile"
rm -rf "$full/profile-template/.runtime-cache"

# 5) 文件数闸门：这一项此前被 loose 变量绕开，从没有任何反例。
counted=$(find "$full" -type f | wc -l | tr -d " ")
env DSH_RUNTIME_MIN_FILES=$((counted + 1)) DSH_RUNTIME_MAX_FILES=99999999 DSH_RUNTIME_MAX_MB=99999 \
  sh "$gate" "$full" >/dev/null 2>&1 && {
  echo "自检失败：文件数低于下限没有让校验失败" >&2
  exit 1
}

# 6) 体积闸门：同上。先放一个 2 MB 的文件，否则小目录的 MB 取整后是 0。
dd if=/dev/zero of="$full/node/bin/ballast" bs=1024 count=2048 >/dev/null 2>&1
env DSH_RUNTIME_MIN_FILES=0 DSH_RUNTIME_MAX_FILES=99999999 DSH_RUNTIME_MAX_MB=0 \
  sh "$gate" "$full" >/dev/null 2>&1 && {
  echo "自检失败：体积超过上限没有让校验失败" >&2
  exit 1
}
rm -f "$full/node/bin/ballast"

# 7) 裁剪规则（docs/design-task-fix-bundled-runtime-size.md P1+P2）：规则失效时体积会静默
#    回到 1.2 GB，而这几个检查是唯一能拦住它的地方。
mkdir -p "$full/dsh-prefix/lib/node_modules/@deepseek-ai/dsh/node_modules/zod"
: > "$full/dsh-prefix/lib/node_modules/@deepseek-ai/dsh/node_modules/zod/package.json"
expect_fail "第二份 zod" "override 失效会重新带回 393 MB 副本"
rm -rf "$full/dsh-prefix/lib/node_modules/@deepseek-ai/dsh/node_modules"

mkdir -p "$full/dsh-prefix/lib/node_modules/@deepseek-ai/libreoffice-kit-wasm"
expect_fail "macOS 仍带 wasm 引擎" "wasm 与原生引擎同时随包会多 145 MB"
rm -rf "$full/dsh-prefix/lib/node_modules/@deepseek-ai/libreoffice-kit-wasm"

mv "$full/dsh-prefix/lib/node_modules/@deepseek-ai/libreoffice-kit-darwin-arm64" "$tmp/native-lo"
expect_fail "缺原生 LibreOffice 引擎" "删了 wasm 又没有原生包时 office 全坏"
mv "$tmp/native-lo" "$full/dsh-prefix/lib/node_modules/@deepseek-ai/libreoffice-kit-darwin-arm64"

# LibreOffice 平台分支（dsh 0.3.0-rc.4 / libreoffice-kit 0.2.5 起）：三个目标都必须带本平台的原生
# 引擎，且不得带走任何 wasm 或别的平台的原生包。v0.5.5 的 Linux 构建就是死在这一段：旧闸门要求
# Linux 必须带 wasm、不得带原生包，而上游已经反过来只装原生包。
expect_platform_fail() {
  platform=$1
  status=0
  env $loose DSH_RUNTIME_PLATFORM="$platform" sh "$gate" "$full" >/dev/null 2>&1 || status=$?
  if [ "$status" = "0" ]; then
    echo "自检失败：$platform 的 $2 没有让校验失败" >&2
    exit 1
  fi
}
expect_platform_pass() {
  platform=$1
  status=0
  env $loose DSH_RUNTIME_PLATFORM="$platform" sh "$gate" "$full" >/dev/null 2>&1 || status=$?
  if [ "$status" != "0" ]; then
    echo "自检失败：$platform 的 $2 让校验失败了" >&2
    env $loose DSH_RUNTIME_PLATFORM="$platform" sh "$gate" "$full" >&2
    exit 1
  fi
}
# 同一条闸门按平台断言：参数为 平台、目录树、期望 pass|fail、用例说明。
expect_gate() {
  platform=$1
  tree=$2
  want=$3
  label=$4
  status=0
  env $loose DSH_RUNTIME_PLATFORM="$platform" sh "$gate" "$tree" >/dev/null 2>&1 || status=$?
  if [ "$want" = pass ] && [ "$status" != 0 ]; then
    echo "自检失败：$label 应通过却失败了" >&2
    env $loose DSH_RUNTIME_PLATFORM="$platform" sh "$gate" "$tree" >&2 || true
    exit 1
  fi
  if [ "$want" = fail ] && [ "$status" = 0 ]; then
    echo "自检失败：$label 没有让校验失败" >&2
    exit 1
  fi
}
# 以 $full 为模板克隆一份只含指定 LibreOffice 包的 staging 树（默认的 darwin 原生包会被移除，避免混淆）。
make_lo_tree() {
  dest=$1
  shift
  cp -R "$full" "$dest"
  rm -rf "$dest/dsh-prefix/lib/node_modules/@deepseek-ai/libreoffice-kit-darwin-arm64"
  for pkg in "$@"; do
    mkdir -p "$dest/dsh-prefix/lib/node_modules/@deepseek-ai/$pkg"
  done
}
add_lo() {
  mkdir -p "$1/dsh-prefix/lib/node_modules/@deepseek-ai/$2"
}

# 1. 基线（只有 darwin-arm64 原生包）在三个平台上的结果。
expect_gate darwin "$full" pass "darwin 带本机原生包"
expect_gate linux "$full" fail "只有 darwin 包（缺 linux 原生包）"
expect_gate win32 "$full" fail "只有 darwin 包（缺 win 原生包）"

# 2. 还原 rc.4 在 Linux 上实际得到的形状：只有本平台的 linux-arm64-glibc 原生包、没有任何 wasm → 必须通过。
linux_tree="$tmp/linux-tree"
make_lo_tree "$linux_tree" libreoffice-kit-linux-arm64-glibc
expect_gate linux "$linux_tree" pass "Linux 带本机原生引擎 linux-arm64-glibc"
# 同一棵树按别的平台判定：缺本平台原生包且混入外平台原生包 → 必须失败。
expect_gate darwin "$linux_tree" fail "darwin 环境里只有 Linux 原生包"
expect_gate win32 "$linux_tree" fail "win32 环境里只有 Linux 原生包"

# 3. Linux 原生包缺失（即使还带着 wasm）必须失败：旧闸门只查 wasm，恰好会放行这种情况。
mv "$linux_tree/dsh-prefix/lib/node_modules/@deepseek-ai/libreoffice-kit-linux-arm64-glibc" "$tmp/lo-moved"
add_lo "$linux_tree" libreoffice-kit-wasm
expect_gate linux "$linux_tree" fail "Linux 缺原生包、只剩 wasm"
rm -rf "$linux_tree/dsh-prefix/lib/node_modules/@deepseek-ai/libreoffice-kit-wasm"
mv "$tmp/lo-moved" "$linux_tree/dsh-prefix/lib/node_modules/@deepseek-ai/libreoffice-kit-linux-arm64-glibc"

# 4. Linux 同时带原生包与 wasm 必须失败（dsh rc.4 已不再依赖 wasm，残留会多出约 145 MB）。
add_lo "$linux_tree" libreoffice-kit-wasm
expect_gate linux "$linux_tree" fail "Linux 仍带 libreoffice-kit-wasm"
rm -rf "$linux_tree/dsh-prefix/lib/node_modules/@deepseek-ai/libreoffice-kit-wasm"

# 5. 外平台 / 外架构的原生包混入必须失败（缓存残留 / 交叉污染）。
add_lo "$linux_tree" libreoffice-kit-win32-x64
expect_gate linux "$linux_tree" fail "Linux 混入 win32 原生包"
rm -rf "$linux_tree/dsh-prefix/lib/node_modules/@deepseek-ai/libreoffice-kit-win32-x64"
add_lo "$linux_tree" libreoffice-kit-linux-x64-glibc
expect_gate linux "$linux_tree" pass "Linux 同时带 arm64 与 x64 原生包（同平台不同架构不判为外平台）"
rm -rf "$linux_tree/dsh-prefix/lib/node_modules/@deepseek-ai/libreoffice-kit-linux-x64-glibc"

# 6. Windows / macOS 同理：本机原生包通过，缺包或混入 wasm 失败。
win_tree="$tmp/win-tree"
make_lo_tree "$win_tree" libreoffice-kit-win32-x64
expect_gate win32 "$win_tree" pass "Windows 带本机 win32-x64 原生引擎"
expect_gate darwin "$win_tree" fail "darwin 环境里只有 Windows 原生包"
add_lo "$win_tree" libreoffice-kit-wasm
expect_gate win32 "$win_tree" fail "Windows 仍带 wasm"
rm -rf "$win_tree/dsh-prefix/lib/node_modules/@deepseek-ai/libreoffice-kit-win32-x64"
expect_gate win32 "$win_tree" fail "Windows 缺本机原生引擎"
rm -rf "$win_tree" "$linux_tree"

mkdir -p "$full/node/include/node"
expect_fail "node/include 仍在" "C 头文件会让包大 58 MB"
rm -rf "$full/node/include"

: > "$full/dsh-prefix/lib/node_modules/@deepseek-ai/dsh/leftover.pdb"
expect_fail "残留 *.pdb" "Windows 调试符号会让包大 20 MB"
rm -f "$full/dsh-prefix/lib/node_modules/@deepseek-ai/dsh/leftover.pdb"

mkdir -p "$full/tools/lib/node_modules/pnpm/node_modules/@pnpm/exe.darwin-arm64"
expect_fail "@pnpm/exe 重复载荷" "同一份 33.8 MB 二进制会进包两次"
rm -rf "$full/tools/lib/node_modules/pnpm"

i=0
while [ "$i" -lt 25 ]; do
  : > "$full/dsh-prefix/lib/node_modules/@deepseek-ai/dsh/src-$i.ts"
  i=$((i + 1))
done
expect_fail "未裁剪的类型/TS 源码" "prune 没跑时体积会回到 1.2 GB"
rm -f "$full/dsh-prefix/lib/node_modules/@deepseek-ai/dsh/src-"*.ts

# 8) quarantine：只在有 xattr 的平台上可造（macOS）。
if command -v xattr >/dev/null 2>&1; then
  xattr -w com.apple.quarantine "0081;00000000;test;" "$full/node/bin/node" 2>/dev/null || true
  if xattr "$full/node/bin/node" 2>/dev/null | grep -q quarantine; then
    expect_fail "quarantine 属性" "属性会被原样复制进 .app，触发 Gatekeeper"
    xattr -c "$full/node/bin/node" 2>/dev/null || true
  fi
fi

echo "check-runtime-stage.sh 自检通过"
