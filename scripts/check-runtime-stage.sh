#!/bin/sh
# staging 校验：实测会让发布失败 / 被 Gatekeeper 拦下 / 把宿主内容带进包的问题都在这里拦住。
#
# 用法: check-runtime-stage.sh <runtime 目录>
#
# 闸门自身的自检在 scripts/tests/check-runtime-stage-test.sh（用假目录验证本脚本仍然会失败）。
#
# 同时接受 Unix 与 Windows 的布局：
#   node  : node/bin/node        | node/node.exe（Windows 官方发行版是扁平布局）
#   npm   : node/lib/node_modules/npm | node/node_modules/npm
#   dsh   : <prefix>/lib/node_modules/... | <prefix>/node_modules/...
#   pnpm  : tools/bin/pnpm | tools/pnpm | tools/pnpm.cmd
#
# 闸门阈值可用环境变量覆盖（Makefile 在 macOS/Linux 上传更紧的区间）：
#   DSH_RUNTIME_MIN_FILES / DSH_RUNTIME_MAX_FILES / DSH_RUNTIME_MAX_MB
set -eu

# 规模随上游走，上限是"拦住混进来的东西"而不是"描述上游多大"：
#   2026-09-13  macOS arm64，干净 staging：31,069 个文件 / 520 MB（du 块占用）
#   0.2.0-rc.2  四个平台实测约 751–775 MB
#   0.2.1-rc.1  2026-10-17 本机重测（macOS arm64）：69,259 个文件 / 1087 MB —— 与同版本
#               的普通 `npm install -g` 逐项一致（63,612 个文件的 dsh 树 + 187 MB node），
#               即上游这版确实大了一圈，不是 staging 混进了别的平台
#   0.2.1-rc.4  2026-10-28 本机复测（macOS arm64）：69,400 个文件 / 1088 MB（dsh 树 63,754
#               个文件 / 856 MB + 188 MB node）；相对 rc.1 只是多出两个客户端插件，规模不变
#   0.2.1-rc.4 + dshmarket 1.73.1（同日）：69,333 个文件 / 1086 MB —— 市场这版自身小了约 2 MB
#   0.2.2-rc.2  2026-11-12 本机实测（macOS arm64，删除 dsh 树里的 *.map 后）：
#               90,492 个文件 / 1480 MB（dsh 树 1.2 GB + node 199 MB + tools 37 MB +
#               模板 6.6 MB）；map 是 rc.2 起随包发布的调试资源，运行时不需要。
#   2026-11-13  P1+P2（类型/源码/pdb/外平台 prebuild/node 头文件/pnpm 重复 + zod 去重）：
#               macOS arm64 实测 18,859 文件 / 537 MB（文件字节）/ 590 MB（du 块占用）。
#   0.2.2-rc.3  2026-11-13 同口径复测（macOS arm64）：18,881 文件 / 537 MB（文件字节）/
#               590 MB（du 块占用），相对 rc.2 只多出 22 个文件、体积不变；上游这版把客户端
#               bundle 解压后变大（前端 5.7 → 21 MB），裁剪后相互抵消。
#               Linux 必须保留 LibreOffice wasm（没有原生包），预计多约 145 MB，所以
#               Linux 的体积上限单独放宽到 800 MB；P3（office/语音/inspector 按需）未实施，
#               实施后按新实测值继续收紧。
#   0.2.2-rc.5  2026-11-25 同口径复测（macOS arm64）：19,033 文件 / 592 MB（文件字节）/
#               593 MB（du 块占用）；dshmarket 1.73.19 → 1.84.1 与 dsh rc.3 → rc.5 共同
#               推高约 152 文件 / 55 MB，最长路径仍 224 字符，闸门（12,000–40,000 / 700 MB）不变。
#   0.3.0-rc.4  2026-12-18 同口径复测（macOS arm64）：19,692 文件 / 591 MB（文件字节）/
#               622 MB（du 块占用）；dshmarket 1.88.4 + Node 24.24.0（dsh engines 要求）后
#               最长路径 211 字符，闸门（12,000–40,000 / 700 MB）不变。
#               该版 dsh-office-kit 升到 libreoffice-kit 0.2.5：原生引擎覆盖 macOS / Windows / Linux
#               （linux-x64-glibc、linux-arm64-glibc），不再安装 wasm。v0.5.5 的 CI 日志里 Linux x64
#               743 MB / 19,707 文件、arm64 724 MB / 19,707 文件（旧闸门的误报，不代表 staging 异常），
#               均低于 800 MB 上限。
# 上限的意义是"拦住混进来的东西"，不是"描述上游多大"：多一棵树（dsh-prefix 就一万多文件）
# 或多出一个平台的 payload 仍会明显偏出。换 dsh 大版本后按实测值重新收紧。
min_files=${DSH_RUNTIME_MIN_FILES:-12000}
max_files=${DSH_RUNTIME_MAX_FILES:-40000}

root=$1
[ -n "$root" ] || { echo "缺少 runtime 目录" >&2; exit 2; }

# 目标平台：staging 在哪台机器上跑就按哪台判定（交叉编译由调用方用 DSH_RUNTIME_PLATFORM 指定）。
platform=${DSH_RUNTIME_PLATFORM:-}
if [ -z "$platform" ]; then
  case "$(uname -s)" in
    Darwin) platform=darwin ;;
    Linux) platform=linux ;;
    MINGW*|MSYS*|CYGWIN*) platform=win32 ;;
    *) platform=unknown ;;
  esac
fi
case "$platform" in
  win|windows) platform=win32 ;;
esac

# Linux 的原生 LibreOffice 引擎解压后约 300+ MB（比 macOS / Windows 大），所以体积上限单独放宽到 800 MB。
if [ -n "${DSH_RUNTIME_MAX_MB:-}" ]; then
  max_mb=$DSH_RUNTIME_MAX_MB
elif [ "$platform" = "linux" ]; then
  max_mb=800
else
  max_mb=700
fi

fail=0
missing=""
first_of_result=""
# 结果通过全局变量返回：用 $(first_of ...) 的命令替换会开子 shell，函数里的 fail=1 会在
# 子 shell 结束时消失，于是"缺必需内容"永远不会让脚本失败（review P0-1）。
first_of() {
  first_of_result=""
  for candidate in "$@"; do
    if [ -e "$candidate" ]; then
      first_of_result=$candidate
      return 0
    fi
  done
  echo "  [缺]   $1" >&2
  missing="$missing $1"
  return 0
}

# 可执行内容与普通文件分开判：tauri 复制资源会保留 mode，所以丢可执行位的 node/pnpm 会一路
# 进包，而"存在"这一条完全看不出来（review A2：实测 chmod -x 后闸门仍 exit 0）。
# Windows 上可执行性不是 mode 位，退化为"存在且不是目录"。
first_exec_of() {
  first_of "$@"
  candidate=$first_of_result
  [ -n "$candidate" ] || return 0
  if [ -d "$candidate" ]; then
    echo "  [坏]   $candidate 是目录，不是可执行文件" >&2
    missing="$missing $candidate"
    first_of_result=""
    return 0
  fi
  if [ -x "$candidate" ]; then
    return 0
  fi
  # Git Bash 里 Windows 的 .exe 未必带执行位；只要不是目录就放行。
  case "$candidate" in
    *.exe | *.cmd | *.bat) return 0 ;;
  esac
  echo "  [坏]   $candidate 没有可执行位" >&2
  missing="$missing $candidate"
  first_of_result=""
  return 0
}

echo "必需内容："
first_exec_of "$root/node/bin/node" "$root/node/node.exe"; node_bin=$first_of_result
first_of "$root/node/lib/node_modules/npm/bin/npm-cli.js" "$root/node/node_modules/npm/bin/npm-cli.js"; npm_cli=$first_of_result
first_of "$root/dsh-prefix/lib/node_modules/@deepseek-ai/dsh/package.json" "$root/dsh-prefix/node_modules/@deepseek-ai/dsh/package.json"; dsh_pkg=$first_of_result
first_of "$root/dsh-prefix/lib/node_modules/@deepseek-ai/dsh/lib/bin.js" "$root/dsh-prefix/node_modules/@deepseek-ai/dsh/lib/bin.js"; dsh_js=$first_of_result
first_exec_of "$root/tools/bin/pnpm" "$root/tools/pnpm" "$root/tools/pnpm.cmd"; pnpm_bin=$first_of_result
first_of "$root/profile-template/package.json"; template=$first_of_result
first_of "$root/profile-template/node_modules/dshmarket/package.json"; market=$first_of_result
first_of "$root/profile-template/pnpm-lock.yaml"; lock=$first_of_result
first_of "$root/THIRD-PARTY-NOTICES.md"; notices=$first_of_result
for found in "$node_bin" "$npm_cli" "$dsh_pkg" "$dsh_js" "$pnpm_bin" "$template" "$market" "$lock" "$notices"; do
  [ -n "$found" ] && echo "  [ok]   $found"
done
[ -z "$missing" ] || fail=1

# 悬空符号链接会让 tauri build 直接失败（实测：resource path ... does not exist）
dangling=$(find -L "$root" -type l 2>/dev/null || true)
if [ -n "$dangling" ]; then
  echo "悬空符号链接（tauri build 会失败）：" >&2
  echo "$dangling" >&2
  fail=1
else
  echo "  [ok]   无悬空符号链接"
fi

# 绝对符号链接会被"解引用"复制，把宿主机的文件原样带进包（实测：宿主 node 的 67 KB 启动器，
# 哈希一致）；相对链接（node_modules/.bin/*）是正常布局，放行。
# 这里用 if 而不是 case：macOS 自带的 bash 3.2 解析不了 $( ) 里的 case（$(case …) 直接报语法错误）。
absolute_links=$(find "$root" -type l 2>/dev/null | while IFS= read -r link; do
  target=$(readlink "$link" 2>/dev/null || true)
  if [ "${target#/}" != "$target" ]; then
    printf '%s -> %s\n' "$link" "$target"
  elif printf '%s' "$target" | grep -qE '^[A-Za-z]:'; then
    printf '%s -> %s\n' "$link" "$target"
  fi
done)
if [ -n "$absolute_links" ]; then
  echo "绝对符号链接（会把宿主文件复制进包）：" >&2
  echo "$absolute_links" >&2
  fail=1
else
  echo "  [ok]   无绝对符号链接"
fi

# pnpm 的 store 属于构建缓存，不属于模板：它既会进便携包，又会在首启播种时被复制进用户的
# profile。stage-runtime.sh 曾把相对路径交给 pnpm，而 pnpm 相对**项目目录**解析它，于是 store
# 落在 profile-template/.runtime-cache 里（review #12）。
stray_store=$(find "$root/profile-template" -maxdepth 3 \( -name .runtime-cache -o -name pnpm-store \) 2>/dev/null || true)
if [ -n "$stray_store" ]; then
  echo "profile 模板里混进了 pnpm store（会被打进包并播种进用户 profile）：" >&2
  echo "$stray_store" >&2
  fail=1
else
  echo "  [ok]   模板内无 pnpm store"
fi

# macOS：quarantine xattr 会被原样复制进 .app，触发 Gatekeeper
if command -v xattr >/dev/null 2>&1; then
  quarantined=$(xattr -r "$root" 2>/dev/null | grep -c quarantine || true)
  if [ "$quarantined" != "0" ]; then
    echo "仍有 quarantine 属性（$quarantined 处）：先 xattr -cr $root" >&2
    fail=1
  else
    echo "  [ok]   无 quarantine 属性"
  fi
fi

# 裁剪规则闸门（docs/design-task-fix-bundled-runtime-size.md 第 5 节）：规则一旦失效，体积会
# 静默回到 1.2 GB，而"能启动"看不出来 —— 类型/源码文件运行时根本不会被加载。
echo "裁剪规则："
prune_ok() { echo "  [ok]   $1"; }
prune_bad() { echo "  [坏]   $1" >&2; fail=1; }

# 白名单：被运行时条件引用的少量 .ts 由 prune-runtime.py 保留（实测 5 个）。
types_count=$(find "$root" -type f \( -name '*.d.ts' -o -name '*.d.cts' -o -name '*.d.mts' \
  -o -name '*.ts' -o -name '*.mts' -o -name '*.cts' -o -name '*.tsx' \) 2>/dev/null | wc -l | tr -d ' ')
echo "类型/源码  : ${types_count} 个文件（白名单上限 20）"
if [ "$types_count" -le 20 ]; then
  prune_ok "类型声明与 TS 源码已裁剪"
else
  prune_bad "还有 ${types_count} 个类型/TS 源码文件：prune-runtime.py 没跑，或白名单失效"
fi

pdb_count=$(find "$root" -type f -name '*.pdb' 2>/dev/null | wc -l | tr -d ' ')
if [ "$pdb_count" = "0" ]; then
  prune_ok "无 *.pdb"
else
  prune_bad "仍有 ${pdb_count} 个 *.pdb（R3 未生效）"
fi

map_count=$(find "$root" -type f -name '*.map' 2>/dev/null | wc -l | tr -d ' ')
if [ "$map_count" = "0" ]; then
  prune_ok "无 *.map"
else
  prune_bad "仍有 ${map_count} 个 *.map（R8 未生效）"
fi

if [ "${DSH_RUNTIME_KEEP_NODE_HEADERS:-0}" = "1" ]; then
  echo "  [skip] node/include（DSH_RUNTIME_KEEP_NODE_HEADERS=1）"
elif [ -d "$root/node/include" ]; then
  prune_bad "node/include 仍在（R5 未生效）"
else
  prune_ok "无 node/include"
fi

if [ "$platform" = "win32" ]; then
  # Windows 的 pnpm 入口布局（.cmd shim 还是硬链接的 exe）没法在 macOS/Linux 上验证，
  # 删错会让插件安装直接 127。R6 只在检测到 >1 MB 启动器时才动手，这里也不做强求。
  echo "  [skip] @pnpm/exe-*（Windows 入口布局未验证，见方案 R6）"
else
  pnpm_dupes=$(find "$root/tools" -type d -name 'exe.*' 2>/dev/null | wc -l | tr -d ' ')
  if [ "$pnpm_dupes" = "0" ]; then
    prune_ok "无 @pnpm/exe-* 重复载荷"
  else
    prune_bad "仍有 ${pnpm_dupes} 个 @pnpm/exe-* 目录（R6 未生效）"
  fi
fi

zod_count=$(find "$root/dsh-prefix" -type d -name zod ! -path '*/zod/*' 2>/dev/null | wc -l | tr -d ' ')
echo "zod 副本   : ${zod_count} 份（必须为 1）"
if [ "$zod_count" = "1" ]; then
  prune_ok "zod 已去重（overrides 生效）"
else
  prune_bad "zod 副本 ${zod_count} 份：项目布局/overrides 未生效，或上游依赖树变了"
fi

# LibreOffice 引擎：dsh-office-kit 0.3.0-rc.4 起固定用 libreoffice-kit@0.2.5，它只声明原生引擎
# （Linux 是 libreoffice-kit-linux-<arch>-glibc，不再依赖 wasm）。三个平台都必须有属于本平台的
# 原生包、没有任何 wasm 残留：office 转换只认原生引擎，wasm 已没有解析方。
# 注意排除 libreoffice-kit 包自身内部可能命中的路径（! -path），只认 node_modules 下的并列包。
lo_root="$root/dsh-prefix/lib/node_modules/@deepseek-ai"
[ -d "$lo_root" ] || lo_root="$root/dsh-prefix/node_modules/@deepseek-ai"
wasm_count=$(find "$root/dsh-prefix" -type d -name 'libreoffice-kit-wasm' 2>/dev/null | wc -l | tr -d ' ')
case "$platform" in
  linux|darwin|win32)
    if [ "$wasm_count" = "0" ]; then
      prune_ok "未带 LibreOffice wasm（走原生引擎）"
    else
      prune_bad "${platform} 仍有 libreoffice-kit-wasm（R7 未生效）"
    fi
    # The expected directory name is per npm package naming: <prefix>-<platform>-<arch>[-glibc].
    # Any other libreoffice-kit-* directory is another target's payload that npm should never
    # have installed here (e.g. a warm cache from a foreign platform).
    native_pkgs=""
    native_pkgs=$(find "$lo_root" -maxdepth 1 -type d -name "libreoffice-kit-${platform}-*" 2>/dev/null)
    foreign_pkgs=$(find "$lo_root" -maxdepth 1 -type d -name 'libreoffice-kit-*' ! -name "libreoffice-kit-${platform}-*" ! -name 'libreoffice-kit-wasm' 2>/dev/null)
    if [ -n "$foreign_pkgs" ]; then
      prune_bad "${platform} 混入了其它平台的原生 LibreOffice 包："
      echo "$foreign_pkgs" >&2
    else
      prune_ok "无其它平台的原生 LibreOffice 包"
    fi
    if [ -n "$native_pkgs" ]; then
      prune_ok "原生 LibreOffice 引擎存在（${native_pkgs}）"
    else
      prune_bad "缺少原生 LibreOffice 引擎：期望 ${lo_root}/libreoffice-kit-${platform}-<arch>，office 转换全部不可用"
    fi
    ;;
  *)
    echo "  [skip] 未知平台 ${platform}，跳过 LibreOffice 检查"
    ;;
esac

# 文件数与体积闸门：staging 残留会被 bundle.resources 静默打进包（实测 20,000 个文件 / 78 MB
# 也不会报错），所以这里必须自己兜住。
files=$(find "$root" -type f 2>/dev/null | wc -l | tr -d ' ')
mb=$(du -sk "$root" 2>/dev/null | awk '{ printf "%d", $1 / 1024 }')
echo "文件数     : ${files}（闸门 ${min_files} - ${max_files}）"
echo "体积       : ${mb} MB（上限 $max_mb MB）"
if [ "$files" -lt "$min_files" ] || [ "$files" -gt "$max_files" ]; then
  echo "文件数 $files 超出闸门：staging 不完整，或混进了不属于本平台的残留" >&2
  fail=1
fi
if [ "$mb" -gt "$max_mb" ]; then
  echo "体积 ${mb} MB 超过上限 $max_mb MB：staging 不完整，或混进了不属于本平台的残留" >&2
  fail=1
fi

# Windows 的 MAX_PATH 是 260：包内路径越长，解压时越容易被资源管理器拒绝（0x80010135）
longest=$(cd "$root" && find . -type f | awk '{ print length($0), $0 }' | sort -rn | head -1)
longest_len=${longest%% *}
echo "最长路径   : $longest_len 字符（Windows MAX_PATH 260；解压目录还会再占一截）"
if [ "${longest_len:-0}" -gt 240 ]; then
  echo "  [警告] 超过 240：必须解压到短路径（如 D:\\dsh）或用 7-Zip / tar 解压" >&2
elif [ "${longest_len:-0}" -gt 200 ]; then
  echo "  [提示] 超过 200：解压目录请尽量短"
fi

if [ "$fail" = "0" ]; then
  echo "自带 node : $("$node_bin" --version)"
  echo "自带 dsh  : $("$node_bin" "$dsh_js" --version 2>/dev/null || echo "未知（当前平台无法执行该平台的 node）")"
  echo "staging 校验通过"
else
  echo "staging 校验失败" >&2
  exit 1
fi
