# Codex 图片 → Studio 素材库与画布

本功能从 Kaki Tools 1.5.18 和 Studio main `07c859c6` 实现，不改变即梦设备协议、供应商任务队列、积分账本或数据库结构。源码参考本机 FrameDock 的 `apps/server/src/codex.ts` 的 CLI 参数、事件与产物路径约定；Swift 执行器及浏览器连接为独立实现，没有复制第三方实现代码。

## 使用

1. 安装支持 `image_generation`、`--ephemeral` 与 `--ignore-user-config` 的 Codex CLI，在终端执行 `codex login`。
2. 在 Tools 登录 `https://kakitv.com` 正式站，选择与网页一致的账号和工作区。新安装默认正式站；旧测试入口已停用，测试凭据与关联不迁移到正式环境。
3. 设置 → 账号与连接 → Codex → 重新检查 → 启用画布连接。
4. 在 Studio 可编辑画布左侧点击「Codex 生图」，输入图片描述并点击「生成并保存」。首次连接在 Tools 的系统对话框允许该站点使用本机 Codex。
5. 出图后，网页上传文件、保存数字资产和本画布素材、插入一张图片节点，并等待原有画布保存流程确认成功。

Studio 配套前端改动位于 `src/features/canvas/codex-local.ts`、`codex-image-import.ts` 和 `components/codex-image-dialog.tsx`，由 `canvas-rail.tsx` 提供入口。两个仓库都需要构建；只升级 Tools 不会使线上旧版 Studio 出现入口。没有自动安装、提交、发布或部署。

## 执行边界

- Tools 只在明确启用后监听 `127.0.0.1:19826`，不接受局域网连接。正式身份仅允许 `https://kakitv.com` 和 `https://www.kakitv.com`；旧 `kakiai.xin` 来源已移除。仅隔离测试注入保留本地开发来源，正常应用不能选择已停用的测试环境。
- 配对核验 Tools 当前 Studio 身份与工作区，经本机确认签发仅内存保存的 15 分钟能力令牌。令牌限定站点、身份和会话；换账号、工作区、环境或退出会撤销连接。不会向本机服务发送 Studio Cookie 或 API Key。
- 只开放状态、配对、生图、取消四个固定接口。HTTP 请求拒绝重复头、分块正文、其他 Host 和过量正文；CORS 不使用通配来源，不允许携带浏览器凭据。浏览器可能要求本地网络访问授权；需在目标浏览器实测。
- CLI 使用独立临时工作目录、只读沙箱、忽略用户配置，关闭 shell 与查看本机图片工具，只启用图片生成。它复用 CLI 自己保存的登录，Tools 不读取登录文件。单个任务最多20分钟，可取消，最多返回一张32MiB、1亿像素以内的图片。
- 按本次 JSON 事件中的 UUID 定位 `CODEX_HOME/generated_images/<thread_id>`，不扫描其他会话。只读取本次新生成的普通图片文件，拒绝符号链接和陈旧图片。产物目录是当前 CLI 的实现约定，升级 CLI 后应回归验证。
- 网页捕获当前账号、工作区、画布激活、所属项目及编辑凭据；每个写入步骤重新检查。同一图片依次上传、数字资产登记、本画布素材登记、节点插入、云端保存，全部使用现有授权接口与编辑保护，不修改其契约。
- 数字资产登记沿用 UUID `clientToken` 幂等，本画布素材沿用 `(projectId,url)` 去重。失败后「继续保存」复用已生成的文件和已完成步骤；画布保存失败不重复插入节点。生成响应丢失时，Tools 在本次连接内保留最近一次结果供相同任务重取。没有自动生图重试。
- 生成文件暂存于对话框内存，失败可下载。关闭/刷新网页或退出 Tools 会丢失尚未完成的导入状态；用户可使用下载文件手动上传。上传结果不做跨请求原子事务，失败可能已完成部分入库。

## 验证与限制

原生测试使用合成 CLI/图片、隔离会话和真实随机端口回环 HTTP，浏览器测试使用合成图片与接口回执。覆盖来源/身份/令牌限制、路径边界、重复生成响应、完整入库、分阶段重试、账号/工作区/编辑会话切换。验证不等于真实账号的生图或线上入库验收。

### 实机核查（2026-10-31）

- 使用当前 `CodexCLI.swift` 与 `DreaminaProcessRunner` 编译独立探针，真实调用本机 `codex-cli 0.166.0-alpha.5.1`。沿用开发版相同的 CLI 参数与图片读取代码，真实生成并读回一张 1536×1024、817852 字节的 PNG。探针使用简单无隐私测试描述，结果在本工作树 `dist/codex-review/real-codex-image.png`，未自动写入线上项目。
- `/Applications/Kaki Tools.app` 与正在运行的安装版为 1.5.18，二进制尚不含 `/codex/generate`；本工作树构建的开发版含该接口。检查时 19826 与 17371 都没有监听进程。
- 当前浏览器打开的是 `https://kakitv.com/frame-canvas`。线上 Frame 的本地 Agent 默认地址为 `http://127.0.0.1:17371`，使用协议 v6 的 `/config`、`/events`、`/agent/codex/*` 与画布工具回调；本次开发版为 19826 上的协议 v1 图片接口。这两个协议不能直接互连。
- 本次配套前端入口位于创意画布 `src/features/canvas`，尚未接入线上独立的 Frame 模块；核查时发现的域名白名单问题，已按用户要求改为 `kakitv.com`。线上 Frame 的实际模块为 `/frame-original/f4e4b5fdf38810dbb2cd/entry.js`，该 Frame 版本不在本工作树所基于的 GitHub main `07c859c6` 中。
- 匿名健康检查：`kakitv.com/healthz` 与 `kakiai.xin/healthz` 返回200，旧测试站 `test.kakiai.xin/healthz` 返回410。不能沿用此前测试站可用的假设。
- **结论：真实 Codex 生图可用；域名迁移已修正，当前安装版与线上 Frame 的自动入库/插入链路尚未接通。** 后续需以实际目标画布与部署源码为基准统一本机协议，再验证真实账号入库、节点保存及重开画布恢复。此次核查没有安装替换应用、提交、推送或部署。

正式对外提供基于用户 ChatGPT 额度的服务，还需遵守 OpenAI 当前的授权范围；本次实现不代用户申请商业接入，也不转发或托管用户的 Codex 登录凭据。参考 [Codex 非交互模式](https://learn.chatgpt.com/docs/non-interactive-mode)、[图片生成](https://learn.chatgpt.com/docs/image-generation) 和 [Sign in with ChatGPT](https://developers.openai.com/siwc)。
