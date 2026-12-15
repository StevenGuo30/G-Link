# 手动更新与发布

G-Link 使用 Sparkle 2.10.1。用户点击帮助页、应用菜单或菜单栏中的“检查更新”才启动更新器。
自动检查、自动下载安装和系统信息收集均关闭。设计预览不会启动更新器。

更新清单地址是 `https://github.com/StevenGuo30/G-Link/releases/latest/download/appcast.xml`，
安装包和清单均作为同一 GitHub Release 的附件发布，不需要单独部署服务器或启用 Pages。
已有的 0.1.5 及更早版本没有更新器，需要手动安装一次 0.1.6 或更新版本。

## 安装行为

下载期间继续使用现有连接。Sparkle 完成签名验证和解压后，请求应用退出；
G-Link 的 `applicationShouldTerminate` 先恢复系统代理，再停止自己的 sing-box，最后允许退出。
网络恢复失败或用户取消网络授权时，应用拒绝退出，保留恢复记录和引擎供用户重试。
安装失败由 Sparkle 报错，不通过自行覆盖可执行文件或按进程名强杀来绕过失败。

OTA ZIP 只包含 `G-Link.app`，不含配置或教程文件夹；应用内仍有离线教程。
用户数据保留在应用包外的 `~/Library/Application Support/QingLink/`。
应用应从本机可写位置运行，推荐首次设置后放入用户的“应用程序”文件夹。
App Translocation、只读卷或写入权限不足可能阻止更新；按系统提示安装到正常位置后重试。
更新包签名与 Apple Developer ID 签名、公证不是同一回事，本项目仍使用本地 ad-hoc 应用签名。

## 签名密钥

官方发行的 Ed25519 私钥由 Sparkle 存入维护者的登录钥匙串，account 为 `G-Link`。
仓库只保存 `gui/Info.plist` 的 `SUPublicEDKey` 公钥。不得把私钥、钥匙串导出文件或私人配置提交到仓库。
更新 ZIP 和 appcast 都必须签名，应用在解压前验证更新包。

首次配置自己的发行渠道（fork）时：

```bash
bash gui/scripts/prepare-sparkle.sh
gui/.build/sparkle/bin/generate_keys --account YourProject
```

将生成的公钥和自己的 `SUFeedURL` 写入 `gui/Info.plist`，之后通过
`GLINK_SIGNING_ACCOUNT=YourProject` 和 `update-feed.py --repo owner/repository` 发布。
原有安装只能接受其内嵌公钥认可的更新；不要直接换掉已发行应用的公钥。
保管好钥匙串及加密备份。丢失私钥可能需要用户重新手动安装，不能用新密钥冒充旧密钥。

## 发行步骤

1. 同时提高 `CFBundleShortVersionString` 和递增的 `CFBundleVersion`。
2. 完成构建、引擎与更新测试；把版本说明写入 UTF-8 文本文件。
3. 打包并签名。`GLINK_DIST_DIR` 可指向独立目录，避免覆盖正在运行的应用。

```bash
export GLINK_DIST_DIR="$PWD/dist/v0.1.10"
bash gui/scripts/build.sh
python3 gui/tests/engine.py
python3 gui/tests/connection-policy.py
python3 gui/tests/diagnostics.py
python3 gui/tests/updates.py
bash gui/scripts/package.sh public
bash gui/scripts/package.sh update
cp "$GLINK_DIST_DIR/G-Link-公开应用.zip" "$GLINK_DIST_DIR/G-Link-v0.1.10-macOS.zip"
python3 gui/scripts/update-feed.py --notes /path/to/release-notes.txt \
  --delta-from /path/to/previous-release/G-Link.app
python3 gui/scripts/export-public.py
python3 gui/tests/artifacts.py
```

更新签名脚本会检查钥匙串公钥与应用公钥一致，并验证归档内容和生成的签名。
它会生成 `appcast.xml` 和包含公开安装包、OTA 包及清单的 `SHA256SUMS-v版本.txt`。
源码清单 `SOURCE-MANIFEST.json` 应同步为公开源码 ZIP 内生成的版本，然后提交代码。

`--delta-from` 可省略或重复指定多个保留的正式旧版应用。脚本会在临时目录中生成增量包，
实际应用补丁、比较全部文件内容与权限、验证应用签名后再签名；不会修改传入的旧版或新版应用。
增量包命名为 `G-Link-v版本-from-旧构建号.delta`，同样列入 SHA256 清单。
旧版匹配且权限正确时，Sparkle 优先下载增量包；不匹配或补丁应用失败时回退到完整 ZIP。

将以下四个文件上传至同一个 Release，确认全部上传完成后再正式发布并设为 latest：

- `G-Link-v版本-macOS.zip`：首次手动下载使用。
- `G-Link-v版本-update.zip`：Sparkle 使用的应用包。
- `appcast.xml`：已签名版本清单。
- `SHA256SUMS-v版本.txt`：供人工验证下载文件。

私人分享包不能上传 Release。不要在签名后编辑清单或重新压缩 OTA 包；任何修改都需要重新签名。
发布前验证新版本可从旧版本更新；发布后验证 latest 清单和附件可访问，且远端 SHA256 与本地相同。

若提供增量更新，还要上传对应的 `.delta` 文件。先上传并校验增量文件，最后发布重新签名的清单，
避免旧客户端先看到尚未上传的下载地址。为已有版本补增量包时，完整 ZIP 的字节保持不变。

### 旧包权限与下载中断

最初的 0.1.6 / 0.1.7 构建可能继承 `umask 077`，使 Sparkle 可执行文件权限为 0700。
Sparkle 会因此跳过增量更新。构建脚本现固定使用公开应用资源所需的 `umask 022`；
这不改变用户配置、恢复记录和日志的私有权限。

维护者修复已安装的旧包时，先核对实际运行路径并执行 `codesign --verify --deep --strict`，
只把 `Contents/Frameworks/Sparkle.framework/Versions/B/Sparkle` 的权限改为 0755，再验证签名。
不要替换正在运行的二进制或改写配置。增量生成器只在隔离副本中进行同样的权限归一化；
未修复的旧包仍会安全回退到完整 ZIP，不应宣称它们都能立即使用增量更新。

遇到下载报错，先检查系统日志中的错误域、错误码及实际接收长度。
`NSURLErrorDomain -1005` 表示传输连接中断；收到的字节少于清单长度时不能归因于签名错误。
增量更新通过减少下载量降低长连接中断的影响，不提供断点续传，也不保证消除网络掉线。

## 回归验证

`gui/tests/updates.py` 使用一次性签名密钥、本地 HTTP 服务、独立应用和配置目录，测试无更新、
用户取消、篡改清单、篡改安装包、真实替换重启及网络恢复失败阻止退出后重试。
它不会读取私人节点或修改系统代理。真实管理员授权取消、Gatekeeper 与不同安装目录需在目标 Mac 验证。
`gui/tests/artifacts.py` 另行验证签名、ZIP 解压后的框架符号链接，以及公开包不含私人配置。
更新测试还覆盖增量安装重启、旧包内容变化后回退完整包，以及旧权限跳过增量包。

## 诊断的隐私与兼容边界

从 0.1.7 起，原始导入配置仍为 `config.json`；启动时生成 0600 的 `engine-runtime.json`，
管理引擎日志输出与本机诊断接口设置。0.1.8 起还应用下述连接保持策略；原始文件、节点与路由不变。
接口只监听回环地址，使用每次引擎启动生成的随机认证，不加载或下载控制面板。
正常运行不向文件或 GUI 管道写原始引擎日志，GUI 通过接口采集有限分类计数；采集停止不会关闭引擎。
旧版 `config.json` 和新版运行配置启动的自有进程都必须能找回；恢复失败时保留配置、运行配置和恢复记录。

`Logs/` 使用固定分片：应用 5×2 MiB、引擎分类 5×4 MiB、采样 5×1 MiB、现场 3×5 MiB，
合计不超过 50 MiB，按容量和七天期限淘汰。首次成功启动新引擎才删除旧版两份原始日志。
导出只重新编码枚举、时间、会话编号与白名单数值；拒绝任意错误文字、节点标签、域名、地址和配置内容。
文件写入失败、轮换、超长响应、取消、符号链接、真实引擎错误流与旧进程找回均须回归。
私享服务器采集与 SSH 部署资料保存在公开仓库外，不进入源码白名单、应用、OTA 或 Release。

## 0.1.8 连接保持策略

每次启动新引擎时，在运行配置中将所有 `urltest` 和 `selector` 的
`interrupt_exist_connections` 设为 `false`。现有用户无需重新导入配置；OTA 退出清理后，
用户重新点击“开启”即可生效。找回仍在运行的旧引擎时不热改配置或强制重启，正常关闭再开启后生效。

`urltest` 的检测间隔下限为 3 分钟、切换容差下限为 150 毫秒；原有更长间隔、更大容差保留。
短于新间隔的非零 `idle_timeout` 同步提高，避免引擎拒绝配置。缺省或零值按引擎默认值处理。
诊断报告的 `configuration` 记录实际运行的 `interrupts`、`interval_seconds`、`tolerance_ms`，
只包含数值与组代号，不附带节点标签、地址或凭据。

已有用户连接继续使用建立连接时的节点，新连接使用新选择的节点；引擎内部连接仍按其自身规则处理。
原节点真正失效时，已有连接仍可能失败并由浏览器重试，不能把这一改动描述为无缝迁移 TCP 连接。
仍使用 sing-box 原生检测与选节点机制，没有加入额外的连续失败判定或冷却状态机。
检测间隔延长会影响故障发现时间，不承诺秒级切换；后续根据实际卡顿报告再调整。

`gui/tests/connection-policy.py` 检查旧配置保留、实际参数、重复启动和权限，
再用本机模拟节点与真实引擎复现旧策略中断，对照验证小幅延迟变化不切换、自动及外层切换保留下载、
新连接使用新节点和检测失败后选择可用节点。行为测试只在临时配置中缩短计时，不改生产默认值或系统代理。

参考：[Sparkle 接入文档](https://sparkle-project.org/documentation/)、
[发布更新](https://sparkle-project.org/documentation/publishing/)。
[增量更新与权限要求](https://sparkle-project.org/documentation/delta-updates/)。

## 0.1.9 诊断体验与报告

诊断窗口默认只展示记录卡顿、检查连接和导出报告；后台检查开关与原始内容预览收入「更多选项」。
移除容量、保留期限与采样策略等实现说明，导出仍由用户手动发起。
测试请求全部成功但任一请求总耗时达到 2 秒时，显示「测试网站可访问，响应较慢」。
这是小请求的响应时间提示，不是带宽测速、视频质量保证或故障定位结论；慢响应本身不触发失败退避。

报告 schema 2 增加 currentSession，新记录的 numbers.build 写入采集时构建号。
旧记录不补写新版本号；顶层 appVersion 仅代表导出版本。recent 与 incidents 可能包含同一条记录，分析需去重。
captureGap 的 gapReason 区分 sleep、wake、engineConnection、poll、logStream。
唤醒后重新建立流量采样基线，避免将跨休眠的累计流量解释为持续速率。
DNS 阶段错误优先保留超时、拒绝、重置、TLS 或取消的具体分类，不保留域名和原始错误文字。
这些改动不重启代理、不清理用户连接、不改变 DNS、路由或选节点策略。

## 0.1.10 节点显示与固定

连接页和菜单栏显示默认出站链的实际节点。每轮本机采样沿引擎返回的选择组逐层读取，未取得结果时不假定已连接。
勾选表示所选策略，「当前」表示当前默认代理节点。延迟使用已有检测记录。界面使用本机配置的节点标签，诊断报告仍只记录节点代号。

运行配置复用最终选择组，允许固定到该组可达的具体代理节点。独立自动组或简单多节点列表在运行副本中增加选择组。
只有默认目标为自动组时才显示「自动选择」。原配置、独立分流规则与已有连接保留。实时切换通过已有的本机认证接口执行并回读确认。
本机的 node-selection.json 保存配置摘要和出站序号。配置内容变化后旧偏好失效。下次启动先恢复并核实选择，再设置系统代理。

connection-policy.py 使用本地模拟节点与真实引擎，验证自动选择、在线固定、手动切回、重启恢复、替换配置、越界拒绝与实际转发。
