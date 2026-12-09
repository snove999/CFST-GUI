# CFST-GUI（iOS）

测 Cloudflare 优选 IP 的工具：导入一批候选 IP，测延迟和下载速度，挑出最快的。

## 安装

下载 Releases 里的 `CFST-GUI.ipa`，自签后安装。

## 第一次用：先装 Worker 端点

测速要走你自己的 Cloudflare Worker 域名，没有它测不了。

1. 在 App 里打开 **Settings → 诊断**，复制 `worker_endpoint.js` 的内容。
2. 打开你的 Cloudflare Worker，把这段代码粘到 `fetch` 处理函数里，保存并部署。
3. 在 **Settings → 测速**里填你的 Worker 域名，比如 `wks.snove.us.ci`。

验证：浏览器打开 `https://你的域名/__gen204`，返回 204 就是通了。

## 怎么测

1. **Sources** 里导入 IP 清单：选文件导入，或者从别的 App 分享到 CFST-GUI；也可以直接用内置的 Cloudflare 官方 IP 段。
2. 回到 **Dashboard**，点开始测速。
3. 测完看 **Results**，最快的 IP 在最上面，点导出可以存成 CSV。

默认设置就能用，不用改。

## 四个页面

| 页面 | 能干什么 |
| --- | --- |
| Dashboard | 开始测速，看最优 IP |
| Results | 看全部结果、排序、导出 CSV |
| Sources | 管 IP 来源，导入文件 |
| Settings | 改设置、看 Worker 端点、诊断 |

## 设置里常用的

- **绕过代理直连测速**（Settings → 网络，默认开）：开着代理时也用本机网络直接测，不走代理。如果你的代理是全量隧道还绕不过，就先关代理再测。
- **金丝雀巡检**（Settings → 金丝雀）：后台定期抽查已测过的 IP；晚高峰（19:30–次日 01:00）手动跑全量要确认两次。

## 注意

- 未签名安装时，分享导入可能用不了。
- 后台巡检由系统决定什么时候跑，不保证准时。
- 本 App 没有 DNS 功能。
