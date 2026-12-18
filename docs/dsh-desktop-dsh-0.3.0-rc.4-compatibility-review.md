# dsh-desktop 对 dsh 0.3.0-rc.4 的兼容性审查

审查对象：`@deepseek-ai/dsh@0.3.0-rc.4`（npm dist-tag `next`，是 2026-12-18 三个默认跟踪 tag 中最新的）  
审查仓库：`dsh-desktop`  
审查日期：2026-12-18  
审查环境：macOS 27.3（arm64）、随包 Node `24.24.0`、系统 WebView

## 1. 总体结论

**兼容，但 0.3.0 带来两处必须的壳侧适配。**

- 未认证 `GET /` 的 401 从纯文本围栏改为 HTML 登录页（`<title>Connect to this Host</title>`），
  `harness::probe` 改为同时识别新旧两种 401。
- `engines.node` 要求升到 `^24.22.3 || >=26.13.1`，随包 Node 升到 24 线最新 LTS `24.24.0`，
  `runtime.lock` 的五个平台 SHA256 随之更新。
- 壳的已测试版本区间上界升到 `< 0.3.0`（`0.3.0-rc.4` 在区间内）；插件市场升到 `1.88.4`。

## 2. 版本与契约

- 版本线：`latest = 0.3.0-rc.3`、`next = 0.3.0-rc.4`、`alpha = 0.3.0-alpha.1`。
  `default_tags()` 会从三个 tag 中取最高版本，所以选 `0.3.0-rc.4`。
- dshmarket `1.88.4`（npm `latest`，2026-12-17）。它的 peer 依赖
  `@deepseek-ai/dsh-settings`（范围到 `^0.3.0-alpha.1`）/ `@deepseek-ai/cordis ^4.0.1` /
  `@deepseek-ai/schemastery ^3.18.1`，由树内 `0.3.0-rc.4` / `4.2.1` / `3.20.1` 满足
  （`includePrerelease: true`，已用 semver 实测）。
- Node `24.24.0`（2026-12-07 LTS）满足 `engines.node`；`otool -l` 的 `minos` 仍是 13.5。
  `runtime.lock` 的五条 SHA256 来自 `https://nodejs.org/dist/v24.24.0/SHASUMS256.txt`。
- pnpm 仍为 `12.3.4`；`DSH_ZOD_OVERRIDE` 仍为 `4.6.6`（裁剪后 zod 恰 1 份）。

## 3. 逐项结论

| 检查项 | 结论 | 证据 |
|---|---|---|
| `--profile web --patch … --no-open --port N` 参数顺序 | 通过 | `0.3.0-rc.4` 真实启动成功；`--dump-config` 退出 0 |
| `web-runtime` overlay | 通过 | `--dump-config` 显示该行被 `force-print-url.yml` patch；`openBrowser` / `printUrl` / `surfaceContext` 生效 |
| stdout 启动行 | 通过 | `dsh web: http://127.0.0.1:<port>/?token=…`（43 字符 token），只有一条 `dsh web` entry |
| 无 token 的 `GET /` | **变化并已适配** | `401 text/html` 登录页 13,527 字节，`<title>Connect to this Host</title>`；不再含旧文案 |
| 0.2.x 的文本 401 围栏 | 保持通过 | `probe` 同时接受旧文案与新 HTML 标题（单测覆盖两种） |
| token URL / cookie / 页面 | 通过 | `303` + `Set-Cookie: dsh-auth-…; Max-Age=2592000; HttpOnly; SameSite=Strict`；带 cookie `200`，51,718 字节，`<title>DeepSeek Harness</title>` |
| 旧 cookie 兼容 | 通过（源码） | 0.3.0 的 `decodeCookie` 对 0.2.x 的 v1 载荷（缺 `deviceKind` / `nonce`）仍接受并回退到 legacy nonce；签名密钥仍是同一 credentials 记录 |
| 插件市场 | 通过 | `/dsh-market/status` 自报 `version: 1.88.4`、`installed.dshmarket: 1.88.4`；`/dsh-market/api/v1/capabilities` 200，features `check/update/progress/rollback/restart/updatesSummary/agentDrain` 全为 true |
| 市场模板 | 通过 | `profile-template/package.json` 依赖 dshmarket 1.88.4；`pnpm-lock.yaml` 存在；peer 满足 |
| 自带运行时 staging | 通过 | 19,692 文件 / 591 MB 文件字节 / 622 MB du 块占用；最长路径 211 字符；闸门 12,000–40,000 / 700 MB |
| WebView 兼容层 | 通过 | 128 个 client bundle + dist 用 acorn 以 ES2022 解析 0 错误；未新增无兜底的高版本 API |

## 4. 关键适配：0.3.0 的 401 登录页

0.3.0 把浏览器认证迁移到 `@deepseek-ai/dsh-host-authentication-token`，并由
`dsh-client-remote-connection` 的 `readRoot` 渲染未认证根请求。`GET /`（无 cookie）仍返回
`401`，但 body 变成 `renderAuthenticationPage()` 的 HTML（13,527 字节）。壳原来只用
`dsh web authentication required` 判别 Harness：`probe(port)` 会把它判成 `Probe::Other`，
导致端口占用检测、接管确认以及更新前的停止路径都识别不了 Harness。

修改：

- `src-tauri/src/harness.rs:506` 新增 `AUTH_LOGIN_TITLE = "<title>Connect to this Host</title>"`，
  `is_auth_fence()`（`:509`）同时接受旧文本与新 HTML 标题；`read_verdict` 在 `:593` 调用它。
- `src-tauri/src/harness/tests.rs:784` 的 `the_auth_fence_identifies_a_harness` 同时覆盖
  0.2.x 纯文本与 0.3.0 HTML；其他 401 / 200 仍归 `Probe::Other`。
- 用户文案（`takeover.rs`、`lib.rs`、README）同步为 0.3.0 的登录页，同时保留对更早版本的提示。

## 5. 规模与版本变化

- staging：19,033 → 19,692 个文件（+659），文件字节 591 MB，du 块占用 622 MB；
  最长路径 224 → 211 字符（`dsh-cua-macos` 的带哈希原生目录比旧的稍短）；仍远低于闸门。
- 包清单：旧 339 → 新 389 个 `@deepseek-ai/*` 包，新增 59、移除 9
  （`dsh-cua-bundle`、`dsh-experimental-cua-macos`、`dsh-personalized-recommendations` 等退役；
  `dsh-host-authentication-token`、`dsh-client-remote-connection`、`dsh-cua-macos`、`dsh-client-ui-react` 等新增）。
- 相关包版本：`cordis 4.2.1`、`schemastery 3.20.1`、`dsh-settings 0.3.0-rc.4`。

## 6. 本次改动

- 版本默认值：`Makefile` / `scripts/stage-runtime.sh` / `.github/workflows/windows-portable.yml`
  （两处 workflow 默认值）：dsh → `0.3.0-rc.4`，dshmarket → `1.88.4`，Node → `24.24.0`。
- `src-tauri/runtime.lock`：Node 24.24.0 五平台 SHA256 与注释。
- `src-tauri/src/update.rs:278`：`TESTED_MAX_EXCLUSIVE` `0.2.3` → `0.3.0`；同步 `update/tests.rs`。
- `src-tauri/src/harness.rs` / `harness/tests.rs`：401 登录页识别与测试。
- `README.md`、`scripts/check-runtime-stage.sh` 注释、release notes 与用户提示同步。
- `src-tauri/runtime/THIRD-PARTY-NOTICES.md` 由 staging 重新生成（dsh 0.3.0-rc.4 / dshmarket 1.88.4 / Node 24.24.0）。
- `docs/dsh-desktop-dsh-0.3.0-rc.4-compatibility-review.md`（本文件）。

## 7. 验证记录（2026-12-18，macOS arm64）

| 验证 | 结果 |
|---|---|
| `make runtime-stage` | 通过；`dsh --version` = `0.3.0-rc.4`；`node --version` = `v24.24.0`；dshmarket 1.88.4 |
| `--dump-config` + overlay | 退出 0；`web-runtime` 行被 `force-print-url.yml` patch，三个键都在 |
| 全新 DSH_HOME 起 `dsh web` | 401 登录页 → token → 303 → cookie → 200；页面 51,718 字节；status / capabilities 200；日志无 error |
| `cargo test` | 319 passed / 1 ignored（含 webkit_compat_shim 5 条） |
| `make fmt-check` / `make clippy` / `make test` | 全部通过；`make test` 319 passed / 1 ignored；`make test-scripts` 通过 |
| `sh scripts/stage-runtime.sh /tmp/...` | 通过：19,691 文件 / 620 MB（差 1 文件是 runtime README marker）；dsh `0.3.0-rc.4` / Node `24.24.0` |
| release preflight 版本一致性 | `NODE_VERSION` / `DSH_VERSION` / `DSHMARKET_VERSION` 三处一致 |

## 8. 未验证项

- 未做 GUI 实机启动；只验证到 `dsh web` 的 HTTP 契约与市场接口。
- 未做 Linux / Windows 实机和 staging 冒烟；未做 macOS 13.3 / Safari 16.4 老 WebKit 实机。
- 0.3.0 起 Web 组合默认启用 `ui-cua`，其 macOS helper 的 `LSMinimumSystemVersion` 是 14.0；本机 macOS 27.3 启动正常，但 13.5 上默认启用 CUA 的可用性未验证。
- 插件市场更新 / 回滚 / 重启等写操作未实测（只验证了 status 与 capabilities 读接口）。
- 未打包 .app、未验证签名 / 公证。
- 未验证 dsh 0.3.0 正式版（它仍在已测试区间之外）。

## 9. 复现要点

```sh
# registry 版本
curl -s https://registry.npmjs.org/@deepseek-ai%2Fdsh | jq '."dist-tags"'
curl -s https://registry.npmjs.org/dshmarket | jq '."dist-tags"'

# staging + 冒烟（profile 必须放在 DSH_HOME/profiles/web）
make runtime-stage
export DSH_HOME=$(mktemp -d) && mkdir -p "$DSH_HOME/profiles/web"
cp -R src-tauri/runtime/profile-template/. "$DSH_HOME/profiles/web/"
src-tauri/runtime/node/bin/node src-tauri/runtime/dsh-prefix/lib/node_modules/@deepseek-ai/dsh/lib/bin.js --profile web --no-open --port 3999
# 然后带 cookie curl /dsh-market/status 与 /dsh-market/api/v1/capabilities
```
