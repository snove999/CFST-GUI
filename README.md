# CFST-GUI（iOS 原生版）

Cloudflare 优选 IP 测速工具的原生 SwiftUI iOS 应用：导入候选 IP 清单，
经延迟 + 下载两级探测，输出最优 IP 列表。独立重写，未使用上游失败代码。

- 上游归属与致谢见 [致谢](#致谢)。
- 许可证：GPL-3.0-only，见 [LICENSE](LICENSE)。

## 功能

- 导入 IP 清单：文件导入（UIDocumentPickerViewController）、
  其它 App 分享导入（Share Extension，经 App Group `group.06889f83758db2d2.1`）。
- 探测流程：1034/域名先过滤 → 延迟（w204 热连接默认，TCP/TLS/TTFB 可选）→ 多流下载取中位数 → 过滤排序。
- 测速结果只本地保存 / 导出 CSV，**不回写**任何远端服务。
- 历史记录本地保存 30 天；支持 WebDAV / GitHub 导出结果 CSV。
- 金丝雀巡检：L1 轻量巡检 / L2 有限探测 / L3 全量测速走后台，
  L3 也可手动执行（Settings → 金丝雀 → 手动执行 L3 全量测速），
  晚高峰期间（19:30–次日 01:00）手动执行需两次确认；状态存
  Documents/canary-state.json（见已知限制）。
- 深紫主题。

## 4 个 Tab

| Tab | 内容 |
| --- | --- |
| Dashboard | 测速总览、开始测速、最佳 IP |
| Results | 测速结果列表、排序、导出 CSV |
| Sources | IP 来源管理（内置库：Cloudflare 官方 IPv4/IPv6）、导入文件 |
| Settings | 配置、Worker 端点查看/复制/分享、诊断 |

无 DNS 功能：本 App 不含 DNS Tab，不读取、不自测、不推送任何 DNS 记录。

## CFIP 测速引擎

测速方法按 xinerqu/CFIP（v2.2）README 实现，Swift 原生重写：

- **延迟**：默认走 Worker 端点 `/__gen204`（热连接，Worker 代请求
  `https://www.gstatic.com/generate_204`，与代理工具测延迟的地址一致），
  响应头 `X-G204-Status` / `X-Upstream-Ms`；也可切换 TCP / TLS / TTFB。
- **下载**：Worker 端点 `/__speed?mb=1-200`（默认 50），回源 Google 视频 CDN
  （gvt1，3 个地址轮换）或 `dl.google.com`（`u=dl`），多流并发（1–16，默认 4），
  响应头 `X-Speed-Bytes` / `X-Upstream-Mode` / `X-Upstream-Landed`；
  可选 `token=SPEED_TOKEN`（Worker 设了 `SPEED_TOKEN` 环境变量时必填）。
- 默认参数：首次过滤不服务该域名的 IP（Cloudflare 错误 1034），单 IP 限 8 秒 / 200 MB，超时 1000 ms
  （realpath 5000 ms），可接受状态码 200/301/302/400/403/404，
  TLS 开启、按域名校验（最低 TLS 1.2），重复测速取中位数（默认 1 次，排序 3 次），
  线程 32（排序 1）。
- Worker 端点脚本在 `CFST-GUI/Resources/worker_endpoint.js`
  （取自 CFIP v2.2 发布包，原样 4994 字节，未改动）。

## Worker 端点安装步骤

1. 在 App 内打开 **Settings → 诊断**，查看 / 复制 / 分享
   `worker_endpoint.js` 的内容。
2. 打开你的 Cloudflare Worker 代码，在 `async fetch(request, env, ctx) {`
   的下一行粘贴整段脚本（包括首尾注释和最外层大括号）。
3. 保存并部署 Worker。
4. 验证：
   ```sh
   curl -i "https://你的域名/__speed?mb=1"   # 看响应头 X-Speed-Bytes
   curl -i "https://你的域名/__gen204"        # 看响应头 X-G204-Status
   ```

## 构建

GitHub Actions 自动构建未签名 IPA（见 `.github/workflows/ios.yml`）：

- Runner：`macos-15`，Xcode 锁定 26.6（`xcode-select` + `xcodebuild -version` 断言）。
- 触发：`workflow_dispatch` 或 push 到 `main`。
- 产物：artifact `CFST-GUI-iOS-unsigned`（`CFST-GUI.ipa` +
  `CFST-GUI.ipa.sha256` + `BUILD_LOG.txt`），保留 30 天。
- 本地构建（需 Xcode 26.6）：
  ```sh
  xcodebuild -project CFST-GUI.xcodeproj -target CFST-GUI \
    -configuration Release -destination 'generic/platform=iOS' \
    CODE_SIGNING_ALLOWED=NO build
  ```

固定规格：Xcode 26.6 / SDK 26.5 / Swift 6.3 / Swift Language Mode 6，
iOS 18.0+，Bundle ID `com.ios.cfst-gui`，应用名 CFST-GUI，版本 1.0.0。

## 已知限制

- 未签名安装时 App Group（`group.06889f83758db2d2.1`）可能不生效，
  Share Extension 分享导入、主 App 与扩展之间的共享容器随之不可用。
- iOS 后台受限：金丝雀巡检依赖 BGAppRefreshTask，由系统择机执行、
  不保证准时，单次执行时间有限（约 30 秒量级），超时会被系统中断。
  三级全量下载在后台很可能被系统中断：L3 到时以后台整轮为主，完不成的
  发本地通知请用户打开 App 补跑；不要声称后台能保证全量测速。
  金丝雀用 3 个独立后台任务 identifier（canary-l1/l2/l3），各级
  cadence 不同，各设 earliestBeginDate；单 identifier 会互相覆盖调度。
  通用后台刷新（com.ios.cfst-gui.refresh）是 BackgroundTasks 的机制，
  与金丝雀互不干扰。
- 无通用定时任务：通用定时测速已删除（2026-12-09 用户决定），
  不留定时开关；但后台刷新机制保留，金丝雀 L1/L2/L3 后台巡检保留，
  L3 手动执行是新增，不是替代后台。
- 内置 IP 库：Cloudflare 官方段，IPv4 15 条 CIDR、IPv6 7 条 CIDR，可随机采样；也可自行导入 IP 清单文件。
- TLS 仅探测连接用：测速时对 IP 直连做 TLS 握手探测，按域名校验（最低 TLS 1.2）；
  App 内其它网络请求仍走系统默认校验。
- 无 App 图标：占位图标已删除，未放图片文件，装机后显示系统默认图标。

## 致谢

- [axuitomo/CFST-GUI](https://github.com/axuitomo/CFST-GUI)：本 App 的产品思路与探测流程参考——四级漏斗（池 → TCP → Trace → 下载）、配置结构 `cfst-gui-config-v2`、金丝雀巡检与 GitHub 导出编排。代码为独立 Swift 重写，未复制上游实现。
- [xinerqu/CFIP](https://github.com/xinerqu/CFIP)：测速方法来源——Worker `/__gen204` 延迟与 `/__speed` 多流下载，`CFST-GUI/Resources/worker_endpoint.js` 取自 CFIP v2.2 发布包，原样 4994 字节，未改动。

上游更新由 `.github/workflows/upstream-sync.yml` 每天检查一次，有新提交时开 issue 列出改动，适配后合入，不自动改代码。
