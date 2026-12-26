# 拍板台（待维护者拍板事项的唯一入口）

所有需要维护者拍板的事项（外部 PR 的取舍、PR 评论 / review 里的方向建议、issue、应用内反馈、审查发现里要人定的、设计取舍），**一律写进拍板台**，不在对话里长篇列清单、不另做清单页面。

- 网页：<https://rank.fushi.moe/dev/decisions>，开发者处理台（`/dev`）顶栏的「拍板」。开发者账户邮箱验证码登录，只有 `role = dev` 的账户能进。
- 代理读写：`services/leaderboard/scripts/decisions.mjs`，两种后端、命令完全一样：
  - **HTTP（没有 Cloudflare 凭据的开发者用这个）**：开发者登录处理台，在顶栏「密钥」（<https://rank.fushi.moe/dev/keys>）给自己签发个人密钥（明文只显示一次，每人最多 5 把，可单把吊销；账户被撤开发者后全部失效），在代理那台机器上设环境变量 `FUSHI_DECISIONS_TOKEN=fdk_…`，脚本就走 HTTPS 调 `/v1/decisions/**`。密钥只能读写拍板台，碰不到反馈和账户数据（回包按字段白名单：反馈类事项不带关联反馈的标题 / 正文 / 附件，不带账户 id；没写 `original` 的反馈原文在 HTTP 模式下看不到，要看走 wrangler 或网页）。HTTP 模式的 `add` 不收迁移字段 `verdict` / `notes`。
  - **wrangler**（没设密钥，或带 `--wrangler` / `--local`）：本机 wrangler 直连线上 D1，与 `feedback.mjs` 同一套 Cloudflare 凭据。
- 命令在 `services/leaderboard/` 下执行，`node scripts/decisions.mjs` 不带参数打印用法。新 worktree 没有 `node_modules`（`setup_worktree.ps1` 不装 npm 依赖），首次使用前先在 `services/leaderboard/` 下跑一次 `npm ci` 装上 wrangler；缺了脚本会直接报「缺 wrangler：先 npm ci」。
- 代码：`services/leaderboard/src/decisions.js`（SQL、校验、页面）、`src/decisions_client.js`（网页的无刷新提交 / 撤销 / 快捷键 / 自动同步），`src/decisions_api.js`（个人密钥与 `/v1/decisions/**` JSON API），迁移 `0020_decisions.sql` / `0024_decision_api_keys.sql` / `0025_decision_file_shares.sql`（附件公开分享），测试 `test/decisions.test.js` / `test/decisions_api.test.js`。

## 反馈里要问维护者的，一律上拍板台

（用户 2026-11-27 拍板）分诊应用内反馈时，凡是要**维护者本人**回答或动手的追问，写成拍板台事项，**不用 `feedback.mjs reply` 回在反馈里**（维护者不在 App 里翻自己的反馈时间线，回在那里就没人看）。包括：

- 反馈人是开发者账户（处理台标「开发者自己提的」）时，补复现路径 / 截图 / 文件等一切追问；
- 要维护者代为转达给第三方用户的问题（维护者转来的「用户反馈的」），或要维护者去外部操作的事（提误报、找人要样本）。

写法：`id` 用反馈 id，`kind: "feedback"`，标题以「追问：」或「要你转达 / 要你操作：」开头，`ask` 写清已查到什么、还缺哪几点；答案是几选一时给 `choices`，要文件的写「拖进本卡附件」。同时在 AI 总结里写「处置：已上拍板台追问」，以后巡检不重复问。维护者的留言 / 附件就是答复：拿到后按普通反馈继续修，修完照常走 `Feedback: <id>`，再 `close` 本条。问普通用户（非开发者）的追问仍用 `reply`。

## 维护者的七个决定

| 决定 | Claude 要做的 |
|---|---|
| 做 / 选某个方案（`do` / `choice:<key>`） | 按建议（或选中的方案）实现，走正常 worktree → PR 流程 |
| 不做（`skip`） | 外部 PR 礼貌关闭、反馈 / issue 回复不做的理由，然后结单 |
| 以后（`later`） | 不动，挂着；不要反复再问 |
| 永远不做（`never`） | 同「不做」处理，**并且**在 [feature-blacklist.md](feature-blacklist.md) 加一行（一句话写清范围；不要写进 `CLAUDE.md`，那里每轮都读），以后同类建议直接不提 |
| 没看懂（`explain`） | 不实现。读维护者在该条下的留言（问的是哪里），先查清现状再用 `note` 写解释。解释写完后这条自动回到「待拍」 |
| 要设计图（`mockup`） | 不实现。维护者想象不出交互 / 界面长什么样。读该条留言（想看哪部分），画自包含的 html 设计图（有几个方案就每个方案一张，文件名带方案名，和 `choices` 对应），`attach <id> …` 附上，再 `note` 一句说明每张图看什么。留言写完后这条自动回到「待拍」 |
| 你定（`delegate`） | 维护者授权「该怎么做就怎么做」。按根因与仓库规则选最好的方案直接做，结单时写清选了什么、为什么 |

维护者常常只留言不点按钮（「做」「a」「不做，拉黑」）。留言和按钮冲突、或只留言没点按钮时，**以留言为准**：执行前先 `verdict <id> <决定>` 把决定改成与留言一致。

## 写入事项

```bash
node scripts/decisions.mjs add --json items.json
```

`items.json` 是数组，每条：

```json
{
  "id": "pr3162a",
  "kind": "pr | feedback | issue | review | design | other",
  "title": "一句话标题",
  "ask": "要拍的问题本身 + Claude 的建议，维护者只读这一段也能拍",
  "pros": "可选：好处",
  "cons": "可选：代价 / 风险",
  "choices": [{"key": "a", "label": "a 中键跳句"}, {"key": "b", "label": "b 做成开关"}],
  "source": "PR / issue 完整 URL 或反馈 id；多个用 ' · ' 连接",
  "original": "可选：来源原文摘录（PR 正文 / issue / 评论 / 第三方意见原话），≤8000 字",
  "rec": "do | skip | never | later | weigh"
}
```

- `id`：PR 用 `pr<号>`（同一 PR 多个取舍用 `pr3162a` / `pr3162b`），反馈用反馈 id，issue 用 `issue<号>`，其余用 `<kind>-<短 slug>`；只允许字母数字 `_` `-`，最长 40。**同 id 已存在的跳过、不覆盖**，可以放心重复跑。
- `original`：页面在卡片里默认展开显示（可收起），让维护者直接对照原话。反馈类事项不用填，页面按 id / source 联表取用户的标题与正文；PR / issue / 评论类尽量贴原话（外文照贴，不必翻译）。图片：反馈截图自动显示；`original` 里的 `![](url)` / `<img src>` 若是 GitHub 附件（`github.com/user-attachments/assets/…`、`*.githubusercontent.com`）会直接显示在原文下方，所以贴 PR / issue 原文时保留图片标记；其他图床不显示。
- `choices` 只在有两个以上互斥方案时给；给了就没有「做」按钮，改成每个方案一个按钮。
- `ask` 要自洽：说清现状、诉求、建议。维护者点「没看懂」最常见的原因是缺上下文（例如「咱们不是自己有了吗」），写之前先查清现有实现，把「已有什么、差什么」写进去。
- **降低决策负担**：凡是涉及交互 / 界面 / 布局的取舍（新按钮放哪、手势怎么触发、几种布局选哪个），写入时就先画好设计图 `attach` 上去，别让维护者对着文字想象；不确定画不画就画。纯后端 / 策略类的不用画。
- 写之前先查 [feature-blacklist.md](feature-blacklist.md)，命中就不写。

### 附设计图

```bash
node scripts/decisions.mjs attach <id> design-a.html design-b.html spec.md shot.png
node scripts/decisions.mjs detach <id> <序号>   # 序号从 0 数，show 里能看到
```

- 收 html / htm / md / markdown / txt / png / jpg / jpeg / webp / gif / svg，单个 ≤ 10 MB，每条最多 10 个；文件传到 R2，卡片里直接预览：html 默认展开 iframe 预览（sandbox，页面脚本能跑、拿不到处理台会话），图片出缩略图，md / txt 给打开链接（纯文本显示）。
- 要维护者在几个设计里挑一个时，每个方案一个文件 + `choices` 一一对应，标题写进文件名（如 `a-卡片式.html`）。
- 维护者也会在网页上把设计图 / 截图拖进卡片（或粘贴、点「上传附件」），这类附件标「开发者上传」，并自动留一条「上传了附件：…」。巡检看到后用 `node scripts/decisions.mjs files <id> [--out <目录>]` 下到本地再看（默认 `./decision-files/<id>/`）；开发者上传的是可信的维护者输入。
- html 要自包含（CSS / 图片内联，外部脚本只用 CDN）；同目录的相对路径资源不会跟着上传。
- **公开分享链接**：维护者可在网页附件旁点「分享」，生成不登录可看的只读链接 `https://rank.fushi.moe/share/f/<token>`（自动复制；同一附件重复点回同一条），点「撤销分享」后原链接立刻 404；附件被删、或签发人不再是开发者，链接同样失效。代理只在维护者要求时才分享：HTTP 模式 `node scripts/decisions.mjs share <id> <序号>` 打印链接、`unshare <id> <序号>` 撤销（wrangler 模式不支持，链接要记在开发者名下）。

## 巡检与执行

维护者说「看拍板台」「按拍板结果做」，或接手相关工作时：

```bash
node scripts/decisions.mjs list               # 默认 = 等解释 + 待执行（代理该动手的）
node scripts/decisions.mjs list --stage todo  # 还没拍的；其余：explain / exec / later / never / closed / all；--raw 出 JSON
node scripts/decisions.mjs show <id>
```

1. **开工先留言**：多个会话可能同时巡检。开始处理某条前 `note <id> --text "开始处理（分支 xxx）"`，看到别人已经留了就跳过。
2. **没看懂**：`note <id> --text "<解释>"`（或 `--file`）。
3. **要设计图**：画 html 设计图 → `attach <id> a-xxx.html b-yyy.html` → `note <id> --text "<每张图看什么>"`；附件要先于留言（留言一写这条就回到待拍）。
4. **结单**：做完（含「不做」已回复）`close <id> --text "<做了什么 / 为什么不做，附 PR 链接或提交哈希>"`；不再需要拍的 `close <id> --dropped --text "<原因>"`。不要删条目，「永远不做」那一栏是长期黑名单的来源。

## 历史

- 2026-11-10 之前用过两个 claude.ai artifact 清单（「Fushi 待拍板清单」`KF2W1fiXwwZKXWA2jZqhzA`、「Fushi 拍板台」`MJokFt6ZkHmtpZpJ129zKv`），都已冻结；未定条目连同维护者留言迁进了这里，留言里能读出决定的已预填。
- **Twitch 播放源（官方嵌入播放器默认 + 内置可选第三方代理预设）** — 来源：用户请求 2026-12-22（fork `arrow-poppa/Fushi` 分支 `feat/twitch-native-client`）；拍板结果：**做（`do`）**。
  - 默认播放源为 Twitch 官方嵌入播放器（`player.twitch.tv`，WebView 不注入 OAuth token / cookie，保持 live chat 查词与制卡可用），取代原先「添加授权 HTTPS 端点」死胡同页。
  - 同时提供内置可选第三方代理预设（Luminous 与 PerfProd 节点，参照 PurpleTV `ProxyImpl` / `PublicProxyDataSource.buildPPUrl`；ReYohoho 因实为 OkHttp 拦截器而非 `/live/{channel}` HLS 接口故不纳入），以及既有自定义 HTTPS 端点；解析仍完全留在 Rust `CustomEndpointResolver`（仅传频道名、不传 token/cookie），解析失败自动回退到官方嵌入播放器。
  - 本决定仅针对此功能覆盖早前「源码不写代理预设字面量」约束：预设域名严格收口到唯一文件 `fushi/lib/src/media/video/twitch/twitch_proxy_presets.dart`，守卫 `twitch_gate_test.dart` 与 `twitch_settings_schema_test.dart` 仅豁免该文件并继续全仓禁写其余主机与凭据；iOS 合规门不变。
- **Twitch 直播默认改回 Fushi libmpv 播放器（Automatic 代理故障切换默认，官方嵌入降为最终兜底）** — 来源：用户请求 2026-12-22 Round 2（fork `arrow-poppa/Fushi` 分支 `feat/twitch-native-client`）；拍板结果：**做（`do`），取代上条「官方嵌入默认」决定**。
  - 默认播放源改为 `Automatic`：直播优先通过 Rust `CustomEndpointResolver` 走 Fushi 自带 libmpv 播放器（`VideoFushiPage`）。用户若选了偏好代理预设则先试该预设，未选则按快速顺序（短超时、零单节点重试）自动切换内置代理预设，并记住上次成功的预设下次优先尝试；自定义 HTTPS 端点同样走 libmpv。
  - 官方嵌入播放器（`player.twitch.tv` WebView）降为所有代理均失败时的最终兜底（展示明确失败原因与「Retry with proxy」操作），以及非直连模式下的 VOD / 剪辑播放。安全边界与单一预设注册表守卫保持不变。
- **Twitch 内部 API 直连播放（可选开关，默认关闭）** — 来源：用户请求 2026-12-22 Round 3（fork `arrow-poppa/Fushi` 分支 `feat/twitch-native-client`，经架构评审转述）；拍板结果：**做（`do`）**，**只对一个模块覆盖早前「不使用 Twitch 私有 API」约束**。
  - 设置里新增运行时开关「Use Twitch's internal API」（偏好键 `twitch.use_internal_api.v1`，默认关闭，附简短警告：该接口不对第三方应用开放、Twitch 可随时变更或封禁、Twitch 自家广告仍在流内）。它取代原来的编译期开关 `FUSHI_TWITCH_DIRECT_PLAYBACK`（已删除，不再有任何编译期入口）；开关关闭时原生核心在发出任何请求之前就返回 `authorization_required`，零请求。
  - 开关打开后的来源顺序：用户代理（Automatic 预设 / 自定义端点）→ 内部 API 直连 → 官方嵌入兜底；顺序由 Rust 解析器（`resolver: auto`）决定。直播与点播（VOD，可拖动）走 libmpv，剪辑走签名 MP4；选择 Official 时仍只打开官方嵌入，不碰任何其他来源。
  - 收口：所有 GraphQL / usher 主机、操作名、持久化查询哈希与公开 client id 只出现在 `native/fushi_twitch/src/gql.rs`（含其测试夹具），守卫 `fushi/test/media/video/twitch/twitch_private_api_confinement_guard_test.dart` 禁止其余 Rust / Dart 文件出现；Rust 测试对本地 mock 服务验证 token → usher URL、错误码、凭据不外泄到非 Twitch 主机、开关关闭时零请求。
  - 安全边界不变：不发送 OAuth token / cookie / 用户标识（匿名请求，同官方网页播放器）；不跟随重定向；保持 crate 诚实的 User-Agent（不伪装浏览器）；遇到完整性校验返回 `integrity_required` 并回退官方播放器，不做任何绕过；不处理广告。
- **Twitch 视频源改为唯一事实来源（默认直连 Twitch，代理须用户在设置里选定才启用）** — 来源：用户请求 2026-12-22 Round 4（fork `arrow-poppa/Fushi` 分支 `feat/twitch-native-client`，经架构评审转述）；拍板结果：**做（`do`）**，**取代上面 Round 2「Automatic 代理故障切换默认」与 Round 3「内部 API 可选开关、默认关闭」两条**。
  - 设置项「Video source」（偏好键 `twitch.playback_source.v1`）四选一：`twitch`（默认：直播 / 点播 / 剪辑直接从 Twitch 进 libmpv，不联系任何第三方；失败回退官方嵌入，给出原因与「Retry」）、`proxyPreset`（仅在选定服务器之后生效：直播先问该代理，再 Twitch 直连，再嵌入；点播与剪辑直连）、`customEndpoint`（用户启用的端点 → Twitch 直连 → 嵌入）、`officialPlayer`（只用嵌入，原生核心拒绝直连请求）。
  - 选定的服务器就只问这一台；「Automatic (try in order)」保留为显式选项（存储值 `automatic`），只有它使用预设链和「上次成功」记忆。设置页展开代理列表既不保存也不联系任何服务器；点选某一行才同时写入服务器和视频源。
  - 删除「Use Twitch's internal API」开关和偏好键 `twitch.use_internal_api.v1`（带该键的版本从未出过 APK）。核心整体替换解析器列表，空列表 / 被拒列表都会丢掉旧解析器，切换视频源立即生效、无需重启，也不会再问旧代理。
  - 迁移：已存 `automatic` / `proxyPreset` 且选过服务器 → 代理（该服务器）；没选过 → `twitch`；`customEndpoint`、`officialPlayer` 不变；缺失或未知值 → `twitch`。
  - 不变：匿名请求（不发送 OAuth token / cookie / 用户标识）、诚实 User-Agent、不跟随重定向、`integrity_required` 直接回退不做绕过、GraphQL 只在 `gql.rs`、预设主机只在 `twitch_proxy_presets.dart`、iOS 合规门。
  - 已知残留：播放中改视频源时，正在播的流保持到下一次解析；若自定义端点还中转媒体，这期间仍会向它取数据（内置代理只提供 master playlist）。
- **Twitch 直连「用我的 Twitch 账号观看」（订阅 / Turbo 频道无广告，可选）** — 来源：用户请求 2026-12-22 Round 5（fork `arrow-poppa/Fushi` 分支 `feat/twitch-native-client`，经架构评审转述）；拍板结果：**做（`do`）**，2026-12-22 放行开工，按下面的设计实施；APK 等架构评审看过 diff 后再出。
  - 进度（2026-12-26）：代码全部写完，在 `feat/twitch-personal-main` 上：
    - 日志脱敏（`c974e41e74`）；原生核心（`a224d7c67b`：下面的 `auth.rs` / `web_session.rs` / `gql.rs` 部分，含 Rust 测试）；包 `fushi_twitch` 与 `TwitchSessionHub`（`f8c329e5a6`、`8cc3c15931`、`eee1290f67`）；登录页与 cookie 清理（`ff20fa8df2` 及其后的修正）。
    - 播放提示（`e77b535a8c`）、诊断（`2cd608b8d8`）、设置项（`4e3c52523d`）、Dart 泄漏测试（`1c2d23b9d3`）。这四个提交还没跑过 CI，也还没经架构评审。
    - 功能说明见 [twitch.md 第 5 节](../twitch.md#5-authorization-boundary-playback-sources-and-networking-ownership)。
  - **只有 Android 真机能确认，目前都未验证**：Twitch 是否接受应用内浏览器里的登录页；从该页拿到的会话能否换到播放 token；订阅频道 / Turbo 是否真的没有广告；登录后 cookie 是否清得干净。Twitch 拒绝内嵌登录页，或订阅频道仍有广告，就删掉这个功能，不找变通办法。
  - 功能：Twitch 直连视频源下的可选项，让订阅的频道（或 Turbo 账号）播放不带广告。
  - 现有登录做不到的原因：`gql.twitch.tv` 对本应用自己的 Client ID 返回 HTTP 400 `The "Client-ID" header is invalid`（与随便编的 id 一样；架构评审 2026-12-22 匿名实测），只接受 Twitch 自家 id，所以需要 twitch.tv 网页会话。「认证请求对订阅者无广告」出自第三方项目 StreamNook 的源码（PolyForm Noncommercial，与 GPL-3.0 不兼容，不得复制其代码、文字或常量），**未经我们验证**，只有用户手机能确认。
  - 规则：默认关闭，附明确警告（该会话等同于在浏览器里登录 twitch.tv，Twitch 不向其他应用提供此能力）。用户在 WebView 里的 Twitch 真实登录页登录，不注入脚本、不读取表单、不改 User-Agent；登录完成后只读取 twitch.tv 的会话 cookie，随后把 twitch.tv 的 cookie 从共享 WebView 容器删除，官方嵌入保持登出。单独一条安全存储，绝不进偏好、备份、同步、导出、日志、诊断或错误文本。只发给 `gql.twitch.tv` 换播放 token（以及 Twitch 自家 validate 接口核对账号归属），绝不发给代理、自定义端点、usher、Helix、CDN 或嵌入。关闭功能、登出或收到 401 即删除。失败或 `integrity_required` 回退匿名请求并给一句简短提示，不做任何完整性 token 生成。
  - 不启用关注（follow）功能；关注维持现状（见下一条，用户已拍）。
  - 设计（模块归属）：
    - 核心 `auth.rs`：会话（`Secret` token、validate 得到的 `user_id` 与 login）和账号会话放在同一把锁里，登出、刷新失败清会话、换账号登录时一起丢弃；只在已登录且 `user_id` 相同时交出 token。新登录先整体重置账号会话，旧 `user_id` 不会与新 token 配对。
    - 核心 `web_session.rs`：记录格式与命令 `web_session_link`（经 `{oauth}/validate` 核对 `user_id`，不跟随重定向）、`web_session_restore`、`web_session_clear`；不进 `configure`，不可取消。token 只从 Dart 进核心，核心不回传；直连播放关闭时 `web_session_link` 返回 `authorization_required`（零请求），账号不符返回 `account_mismatch`；核心丢掉会话时，命令回复的信封带 `webSessionDropped`（`rejected` / `account` / `removed`）。
    - `gql.rs`：唯一发送处。`Authorization: OAuth`（标记 sensitive）只挂在换播放 token 的 GraphQL 请求上；带会话的整次尝试最多占 10 秒的一半，之后匿名尝试一次，不循环；匿名结果的 `recovery_metadata.warnings` 带 `web_session_rejected` 或 `web_session_failed:<错误码>`。
    - 包 `fushi_twitch`：第二个 vault，与账号记录共用同一套写入 / 重试实现。删除时机：核心回传清除、关闭功能、登出（即使核心调用失败）、账号记录清除或换人、启动时未登录或换人（离线启动不删）。
    - 应用：vault 键 `fushi.twitch.web_session.v1`（条目存在即开启，不另设偏好）；登录步骤与 cookie 规则 `twitch_web_sign_in.dart`（不依赖插件，`TwitchSessionHub.webSignIn` 持有，一次只跑一个），登录页 `twitch_web_sign_in_page.dart`；设置项在「播放」区（`twitch_settings_playback.dart`），需先在 Fushi 登录 Twitch 账号；官方播放器下不能开始、仍可移除；登录状态未知时如实说「还不知道」，可以先检查，也可以直接移除已存的会话。开页前先弹确认框，说明会清掉内置浏览器里的 twitch.tv 登录。界面文字按 Twitch 设置的惯例只有英文（`TwitchText`）。
    - 提示：`twitch_playback_launcher.dart` 的 `TwitchPlaybackNotices` 把「代理没应答」和「没用上会话」合成一条，直播、点播、剪辑的播放器都用；会话被拒每次都说，其余失败每个播放器只说一次。剪辑翻页器和预览不提示。`TwitchSessionHub` 分开记两件事：「会话被拒过」（设置页一直显示，直到用户重新登录、移除、关掉提示或应用重启；只在内存里，不落盘）和「还没跟用户说过」（播放器取一次就清），这样播放器上一闪而过的提示不会让设置页失去说明。
    - 诊断：是否已链接、上次登录走到哪一步、错误码、剩几个 cookie；不含会话，也不含是谁的。
  - 登录与 cookie：现有 `InAppWebView` 打开 `https://www.twitch.tv/login`，主框架限 https 的 twitch.tv 主机，页头显示主机名，不设 UA、不注入脚本、不挂 handler；WebView 与 `CookieManager` 绑同一环境。顺序：确认可用 → 清 twitch.tv cookie（不静默沿用已有登录）→ 置非机密标记 `twitch.web_sign_in_pending.v1`（设备本地，不进 Profile / 备份 / 同步）→ 开页 → 页面路由彻底消失后读 `auth-token` → 再清 → 撤标记 → 链接。页面加载 / 换址事件与「完成」按钮查 cookie，不用定时器。进程中途被杀时标记还在，下次启动清理。
    - 删除：各端都只删「名字 + path + domain 完全对得上」的那一条，对不上也不报错。所以依次试：容器报的 domain、不带 domain（只有 Android 能这么指「仅本主机」的 cookie；苹果端不带 domain 会从容器里随便取一个站点的，绝不传）、主机名、`.twitch.tv`，每轮只删还列得出来的，最后以回读为准。
    - 回读还有 `auth-token` → 报 `cookies_not_cleared`、不链接、标记保留；其余删不掉的只计数。苹果端按主机名后缀列 cookie（`itch.tv` 会混进 `twitch.tv`），列出后按 twitch.tv 主机再过滤，读会话也只认过滤后的那条。
    - 每步各有错误码（`TwitchWebSignInStep` + code）。只清 cookie，不清 twitch.tv 的 localStorage。Linux 需系统装有 WPE WebKit。
  - 失败表：

    | 场景 | 结果 | 已存会话 |
    |---|---|---|
    | 未开启 | 请求与现状逐字节相同 | 无 |
    | 官方播放器 | 不发送任何东西 | 保留不用 |
    | 代理 / 自定义端点 | 其请求从不带会话；失败后的直连步同直连 | 保留 |
    | 带头的 GQL 请求返回 401 / Unauthenticated | 匿名重试一次，提示重新登录 | 删除 |
    | integrity（含 401 + integrity 文案）、超时、网络、5xx、429、403、结构异常、usher 拒绝 | 匿名重试一次，提示一次 | 保留 |
    | 频道 / 视频不存在、未开播、名称无效、被过滤器拦 | 原样返回，不重试 | 保留 |
    | 两次都失败 | 报匿名那次的错（走现有嵌入兜底） | 同上 |
    | 链接时 validate 不通过、账号不符、Fushi 未登录 | 拒绝并说明 | 不存 |
    | 链接时安全存储写失败 | 清掉核心里的会话并报错 | 不存 |
    | 启动时读安全存储失败 | 匿名播放，报 storage 事件 | 条目保留 |
    | 关闭功能、登出、换账号、改 Client ID | 不发送（移除只删本机，不调 revoke） | 删除 |

  - 已知残留与限制：
    - `flutter_inappwebview` 给每个页面注入它自己的 JS 桥（现有官方嵌入也一样），6.1.5 没有开关。
    - 带会话换到的播放 token 带账号身份，播放本身要求把它发给 usher（剪辑则在媒体 URL 里发给 CDN）；会话 token 本身不发。
    - 播放器错误日志可能带播放 URL，同时给日志脱敏补 `sig` / `nauth` / `nauthsig` 并用于播放器错误。
    - 登录会连带清掉 Fushi 内置浏览器里的 twitch.tv 登录（共享容器）。
    - Twitch 是否接受内嵌登录页、移动版页面拿到的 token 能否配网页 client id，只能真机确认；每一步给不同的错误码。
- **Twitch 频道页「关注 / 取关」要不要在应用内完成** — 来源：架构评审转述的第三方信息（fork `arrow-poppa/Fushi` 分支 `feat/twitch-native-client`，2026-12-22）；拍板结果：**选 A，暂时保持现状**（`choice:A`；用户 2026-12-22，经架构评审转述；用户以后提出时可重开）。
  - 现状：Helix 没有关注 / 取关接口。频道页按钮写明「Follow on Twitch」/「Following on Twitch」，点了打开 `https://www.twitch.tv/<频道>`；两种文案取哪个仍经 Helix（`user:read:follows`）读取。应用内不发任何关注请求。
  - 已实测（架构评审 2026-12-22 匿名）：`gql.twitch.tv` 对本应用自己的 Client ID 返回 HTTP 400（`The "Client-ID" header is invalid`），现有登录在该接口上用不了。
  - 第三方项目 StreamNook 源码的说法（**未经我们验证**）：它用 Twitch 官方 Android 应用的 Client ID 另做一次设备码登录来关注（据称该客户端不被要求完整性 token），另在隐藏的 twitch.tv 页面里为网页端生成完整性 token。两种做法都是把应用冒充成 Twitch 自家客户端。StreamNook 是 PolyForm Noncommercial，与本仓库 GPL-3.0 不兼容，不得复制其代码、文字或常量。
  - 已拍：A. 保持现状，关注在 Twitch 上做：频道页按钮文案和打开频道页的行为都不变，不做应用内关注，不做第二次登录。未选的 B：做应用内关注，接受以 Twitch 自家应用身份另登录一次（需另立凭据规则；账号与服务条款风险，Twitch 随时可改）。
- **Twitch 客户端换到新基线 `personal/main`** — 来源：用户请求 2026-12-22（经架构评审转述）；拍板结果：**做（`do`）**。
  - 新分支 `feat/twitch-personal-main` 从 `personal/main`（`9141da3680`）分出，`git merge --no-ff` 合入旧分支的 `58c5866a2e`（合并提交 `f98341d9fe`），之后的改动只提交到新分支；旧分支保留不动。
  - 基线本身编不出 Android（缺三个快捷方式图标，已在新分支补上），且自带分析与测试失败，清单见 [twitch-test-baseline.md](../twitch-test-baseline.md)。
  - Stremio 的三棵目录树（`native/fushi_stremio`、`packages/fushi_stremio`、`fushi/lib/src/media/video/stremio`）与基线保持一致。
