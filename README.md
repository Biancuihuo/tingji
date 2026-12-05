# 听记（Tingji）

![听记封面](docs/images/00-cover.png)

在 Mac 上从零复刻的本地版「心力球」：全天听你说话、没人说话什么都不留，有人说话就转成带毫秒时间戳的逐句原文，自动整理成事件、跨天项目、每日总结和每周觉察，通过本地只读 **MCP** 直接喂给 **Claude Code / Codex** 等本地 Agent。

数据、音频、原文与 SQLite 数据库 **100% 留在你自己的 Mac**，不走第三方云盘或飞书，同时支持接入 **soundcore Work 录音豆** 实现室内桌面麦 + 出门录音豆双源融合。

![听记本地四层闭环架构](docs/images/01-architecture.png)

---

## v0.2 更新亮点（连续实跑 42 天后）

- **soundcore Work 录音豆双源接入**：集成开源 [OpenBean](https://github.com/imraywang/openbean) 的纯 Swift 驱动 `OpenBeanKit`（只走蓝牙，不抢占 Mac Wi-Fi），回家自动连上、对时、2–3 倍速回传解密，过 **4 道完整帧校验** 才安全删除豆内旧件，并靠「前后 3 秒 + 50% 双字重合」与电脑麦自动去重。
- **独立签名钥匙串（防重装丢权限）**：新增 `app/make-signing-cert.sh`，给听记建独立专用签名钥匙串并移出默认搜索列表，从此每次改代码重装不再丢麦克风/蓝牙权限，也不弹钥匙串密码框。
- **默认放声音照录 + 外放归类**：去掉了容易误停漏话的“放声音自动暂停”默认逻辑，改由大模型在切事件时将视频/音乐自动标为「媒体外放」并打最低重要度，不再漏录正常说话或 Mac 接听的 iPhone 电话。
- **双源多向量声纹认人**：单人声纹支持最多存 12 个样本向量（比对取最高分），补采录音豆短句样本后可把跨麦克风短句识别分从 0.42 拉回 0.69。
- **MCP 防幻觉水位线 + 录音豆待同步提示**：`list_records` / `get_transcript` / `recorder_status` 返回 `processed_until` 水位线，`recorder_status` 同步汇报录音豆未同步条数，防止 Agent 把“还在转写/还没回传”误判成“没聊过”。
- **长对话稳定性补丁**：DeepSeek 推理耗尽 16k 输出截断时自动关思考重试；SQLite 进程内共享单只读连接 + WAL 模式；长音频走 `ffmpeg` + `numpy memmap` 流式进 VAD。

---

## 它会做什么

![双端采集、语音过滤与本地声纹认人链路](docs/images/04-dual-capture.png)

- **全天听，没人说话不留**：原生 Swift 菜单栏 App 每分钟切一片 16 kHz / 32 kbps AAC，本机跑 Silero VAD，没人说话的分片直接删掉。
- **精准转写 + 声纹只分「我」和「其他人」**：有效人声传到阿里云百炼临时存储（48 小时自动销毁），用 Fun-ASR（¥0.79/小时）做精准断句和说话人分离；本机跑 3D-Speaker CAM++ 中文声纹识别哪句是你说的。
- **四层自动沉淀**：实时全时记事件 → 跨天项目档案 → 每晚 23:30 每日总结 → 每周日 23:45 每周觉察。
- **本地只读时间线网页**：浏览器打开 `http://127.0.0.1:7788/`（仅监听本机），有今日、项目、觉察、搜索四页，点任意一句可从那一秒直接回听原声。
- **导入 iPhone 语音备忘录**：支持把 iCloud 同步到 Mac 的语音备忘录一条命令导入同一条时间线。

![今日时间线](docs/images/day.png)

<table>
<tr>
<td width="50%"><img src="docs/images/event.png" alt="一件事的要点、待办和逐句原文"></td>
<td width="50%"><img src="docs/images/project.png" alt="项目：现在到哪一步、风险、该追问什么"></td>
</tr>
<tr>
<td align="center">一件事：要点、待办、决定，下面是逐句原文</td>
<td align="center">项目：跨天串起来，记着谁答应过什么</td>
</tr>
</table>

> 上方界面截图里的人和事均为 `scripts/demo.py` 生成的演示数据。

---

## 给 Agent 用：11 个本地只读 MCP 工具

![四层结构化记忆沉淀与只读 MCP 防幻觉设计](docs/images/05-memory-mcp.png)

装好后注册一个 MCP（见「安装」第 3 步），Claude Code / Codex 就能直接查你的真实上下文：

| 工具 | 做什么 |
|---|---|
| `list_records` | 查一段时间内的全时记事件（`E` 开头）与随口记（`N` 开头），附 `processed_until` 水位线与未归事件句数 |
| `get_record` | 按编号取单件事全部字段，可带逐句原文；`P` 开头为项目 |
| `get_transcript` | 拉逐句原文（含毫秒时间戳和说话人），附 `processed_until` 水位线 |
| `search` | 基于 SQLite FTS5 在原话、摘要和随口记里全文搜索 |
| `todos` | 查最近几天口头冒出来的待办与承诺 |
| `list_projects` / `get_project` | 跨天项目列表与单项目现状、风险、待追问问题、承诺和时间线 |
| `day_summary` | 查某一天的早/中/晚每日总结 |
| `insights` | 查每周深度觉察与原话依据 |
| `memories` | 查从各件事中提炼的长期记忆事实（带出处） |
| `recorder_status` | 查录音器状态、处理水位线 `processed_until` 及录音豆连接/待同步条数 |

---

## 42 天实跑账单与踩坑复盘

![连续实跑 42 天真实数据与成本账单](docs/images/02-42days-ledger.png)

- 42 天沉淀 **48.2 小时** 有效人声（其中 47.97 小时来自 Mac 桌面麦连续长跑，录音豆已完成全链路联调验收）、4.1 万句带毫秒时间戳原话、4,814 条结构化事件、26 个跨天项目档案、40 份每日总结、21 条每周觉察。
- 全部静音都在本地 VAD 剔掉，42 天 Fun-ASR 云端转写总费 **约 ¥38（日均不到 ¥1）**，全程不消耗 Claude 额度。

![跑满 42 天踩出的 6 个硬核工程坑与解法](docs/images/03-pitfalls.png)

---

## 安装

环境要求：

- macOS 15 或更高
- 麦克风（MacBook / iMac 自带；Mac mini / Studio 接外置麦）；如需户外补充，可选配 **soundcore Work 录音豆（固件 04.82，请勿随意在官方 App 升级固件）**
- Homebrew 安装的 `ffmpeg`、`python@3.13`（Python 3.11+）、Xcode 命令行工具
- 两个 API Key：[阿里云百炼](https://bailian.console.aliyun.com/)（Fun-ASR 转写）和 [DeepSeek](https://platform.deepseek.com/)（结构化整理）

```bash
brew install ffmpeg python@3.13
xcode-select --install        # 装过就跳过
git clone https://github.com/Biancuihuo/tingji.git
cd tingji
./install.sh
```

`install.sh` 会自动完成：创建 `.venv`、下载本地 VAD 与中文声纹模型（约 28 MB）、保存权限 `600` 的 `secrets.json`、创建专用本地代码签名钥匙串并编译安装菜单栏 App、用 `launchd` 启动后台 Worker 和时间线网页。

装完以后三步上手：

**1. 允许麦克风（与可选蓝牙权限）。** 菜单栏出现波形图标即正在录音。

**2. 注册你的声纹。** 对着电脑一个人说 30 秒左右，等一两分钟后执行：

```bash
.venv/bin/tingji pieces                 # 找到刚才那段的编号
.venv/bin/tingji enroll --piece 编号     # 记下你的声纹（可多次补充，最多 12 个样本）
.venv/bin/tingji relabel                # 把已有句子重新认一遍
```

**3. 接入 Claude Code / Codex。**

```bash
claude mcp add tingji -s user -- "$PWD/.venv/bin/tingji-mcp"
```

---

## 先看效果（零录音、零 Key）

```bash
./install.sh --python-only      # 问 Key 时直接回车跳过
.venv/bin/python scripts/demo.py
```

浏览器打开 `http://127.0.0.1:7799/` 即可体验完整时间线网页，示例数据写在 `demo-home/`，不碰真实目录。

---

## 日常命令与设置

命令行入口 `.venv/bin/tingji`：

| 命令 | 做什么 |
|---|---|
| `status` | 查录音、后台、整理进度与录音豆同步状态 |
| `events --day 2026-12-05` | 看某天全部结构化事件 |
| `pieces` / `enroll --piece N` / `relabel` | 查看录音段、补充多向量声纹样本、重标说话人 |
| `flush` / `redo --day D` | 立即触发整理 / 按新提示词重跑某天事件 |
| `import-memos --dry-run` | 预览并导入 iPhone 语音备忘录 |
| `digest --day D` / `insights` | 立即生成每日总结 / 每周觉察 |

配置文件位于 `~/Library/Application Support/Tingji/settings.json`（改完每 3 秒自动热加载）：

| 设置 | 默认 | 说明 |
|---|---|---|
| `owner` | `"用户"` | 声纹主人的称呼 |
| `keep_audio_days` | `30` | 有人声录音保留天数（`0` = 永久保留，文字永久留） |
| `bean_raw_keep_days` | `7` | 录音豆同步回来的原始音频保留天数 |
| `event_gap_s` | `300` | 两段话隔开多少秒以上强制切分为两件事 |
| `voice_match` | `0.6` | CAM++ 余弦相似度阈值 |
| `llm_model` / `llm_fast_model` | `deepseek-v4-pro` / `deepseek-v4-flash` | 事件/项目/总结整理模型 |
| `mic_device_uid` | 空 | 指定麦克风 UID（`--probe` 可查） |
| `web_port` | `7788` | 本地只读时间线网页端口 |

---

## 数据位置与边界

所有本地数据均在 `~/Library/Application Support/Tingji/`（`tingji.db`、`audio/`、`bean/`、`settings.json`、`secrets.json`），日志在 `~/Library/Logs/Tingji*.log`。

当前已知边界：

- 为了保持菜单栏只有一个总开关的极简形态，未接入系统音频采集，戴耳机开会时只能录到自己这边（外放通话无影响）。
- 录音豆社区逆向协议基于固件 `04.82` 验证，仅走蓝牙传输（约 2–3 倍速），长录音同步需几十分钟。
- 目前为纯单机个人版，未接日历校正或团队多端共享。

## 卸载

```bash
./uninstall.sh
```

停掉三个 `launchd` 服务并删除 `/Applications/听记.app`，个人数据目录保留不删。

## 致谢

- OPPO 心力球的产品思路
- [OpenBean](https://github.com/imraywang/openbean)（`OpenBeanKit` soundcore Work 录音豆蓝牙驱动）
- [sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx)、[Silero VAD](https://github.com/snakers4/silero-vad)、[3D-Speaker](https://github.com/modelscope/3D-Speaker)
- 阿里云百炼 Fun-ASR、DeepSeek

## License

MIT · 作者边淬火，X：[@Biancuihuo](https://x.com/Biancuihuo)
