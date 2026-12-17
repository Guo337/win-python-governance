# Windows Python 环境治理

一套可复用的 Windows Python 环境整理方案：**贯通的单入口（可按需要自行整改）、设有护栏、自动化配置**。来自一份 2026-12 的实战记录，含实测坑点。

从 uv 0.8.0 开始，uv python install 安装的解释器会自动向 Windows 注册表注册（遵循 PEP 514），这使得 旧版py 启动器能够发现并调用它们。你可以直接用 py --list 看到 uv 管理的版本，甚至能用 py -V:Astral/CPython3.13.1 这种精确格式来指定运行（这也说明两者的集成是原生且有意为之的）

然而当我前不久卸载掉旧版启动器，迁移至新的Python Install Manager时，出现了一些问题，比如最关键的分歧在于版本发现机制：Python Install Manager只认 CPython、PythonCore 等官方公司名下的注册表项，而 uv 安装的解释器注册在 Astral 公司名下。结果就是，即使 uv 装好了 Python，py -3.13 依然会报错说找不到运行时，并误导你去再装一份官方 CPython，造成环境膨胀。这也是我对它最大的不满。相对旧版的py.exe，它的新职能已经被我用包管理器uv的注册表特性解决了，对我而言是这是凭空创造了一个不存在的需求（虽然旧版启动器也不是十全十美，而且终究是被舍弃的项目）

可能出于路径依赖，但也是出于简化管理，我向AI大致描述了我的构思，做出了这样一版依托uv做包管理的治理方案。你可以自己看着部署，或许能发现什么可改进之处；也可以试着让Agent自动部署，已有过一定的实测。

PS.此Readme基于上一版AI原稿，我稍微改了一下。虽然是我指挥它完成的项目，但我自己也没看不明白上一版它的各种自说自话，真是不好意思

**包含一套uv的自动更新策略**，通过pip下载uv包，但仍采用原生安装机制，避免后续的牵扯麻烦以及Agent部署可能造成的不可预测的降级后果

---

## 一次性配置

```powershell
# 只读诊断，不改任何东西
.\scripts\diagnose.ps1

# 配置 pymanager（避免自动安装官方 CPython）
.\scripts\configure-pymanager.ps1 -MajorMinor 3.13

# 建立 py 桥接（让 py -3.13 可用）
.\scripts\setup-py-bridge.ps1 -MajorMinor 3.13

# 验证 17 项
.\scripts\verify.ps1 -ExpectPyTag 3.13
```

四个脚本幂等，重复运行安全。

> ⚠️ 执行前先看 [`docs/02-治理教程.md`](docs/02-治理教程.md) 第 4.0 节：
> **Agent动手前必须问用户哪些 venv 还在用、哪些 Python 可以卸载。**

---

## 维护

[`docs/04-更新策略.md`](docs/04-更新策略.md) 里的
`update-uv.ps1` 由计划任务 `uv Self Auto Update`
每周日 03:30 执行一次，一个任务按固定顺序做四件事：

```text
uv 本体更新  →  Python 补丁版升级（含 venv 守卫）  →  旧补丁版清理  →  桥接自愈并验证
```

**边界**：uv 本体、Python 补丁版、桥接自愈 —— **自动**。
Python 次版本、项目依赖 —— **手动**，因为必须有人看 diff。

**唯一的健康判据**：任务 `LastTaskResult = 0`，且日志里没有 `FAIL`。
怎么查任务状态见 [04 第 6.4 节](docs/04-更新策略.md#64-怎么确认任务健康)；
`SKIP` / `WARN` 各是什么意思见 [04 第 2.7 节](docs/04-更新策略.md#27-怎么确认它真的在工作)。

---

## 核心问题

Windows 上共有或有过三类 Python 入口：

```mermaid
graph TB
    subgraph L1["第一类：解释器本体"]
        A["python.exe"]
    end
    subgraph L2["第二类：旧版启动器"]
        B["py.exe（Legacy Python Launcher）"]
    end
    subgraph L3["第三类：安装管理器"]
        C["py.exe（Python Install Manager）"]
    end

    A --> D["你的代码"]
    B -->|"选择并启动"| A
    C -->|"选择并启动"| A
    C -.->|"安装 / 更新 / 卸载"| A
    C -.->|"复用 py 命令名；官方计划弃用旧启动器"| B
```

**Python Install Manager沿用了 `py` 这个命令名，但内部匹配规则和旧版不一样。** 很多困惑源于此。

具体地：`py` 用 PEP 514 注册表发现解释器，但**版本选择器只匹配核心公司名**。

```python
# pymanager/src/manage/tagutils.py
CORE_COMPANY_NAMES = frozenset(map(str.casefold, ["CPython", "PythonCore", ""]))
```

而 uv 注册在 `Astral` 公司下（符合 PEP 514 礼节，不占官方 `PythonCore` 命名空间）。
于是开箱状态：

```text
$ py -3.13 script.py
[ERROR] No runtime installed that matches 3.13.
        Try running "py install 3.13".
```

**这句提示是陷阱** —— 照做会装第二份 Python。解法见教程第 5 节（三个关键决定）。

---

## 脚本清单

| 脚本 | 作用 | 会改东西吗 |
|---|---|---|
| [`diagnose.ps1`](scripts/diagnose.ps1) | 采集 12 类环境事实 | ❌ 只读 |
| [`configure-pymanager.ps1`](scripts/configure-pymanager.ps1) | 写 `pymanager.json` | ✅ 配置文件 |
| [`setup-py-bridge.ps1`](scripts/setup-py-bridge.ps1) | 建 PEP 514 桥接 | ✅ 注册表 `HKCU` |
| [`verify.ps1`](scripts/verify.ps1) | 15 项健康检查 | ❌ 只读（临时建 venv 后删） |
| [`update-uv.ps1`](scripts/update-uv.ps1) | **长期维护**：uv + Python 补丁版 + 桥接自愈 | ✅ 二进制与解释器 |

`update-uv.ps1` 是交给计划任务的，支持：

| 参数 | 作用 |
|---|---|
| （无） | 完整跑一遍：uv → 补丁版 → 旧版清理 → 桥接验证 |
| `-DryRun` | 只报告将要做什么，不动任何东西 |
| `-NoUvUpdate` / `-NoPythonUpgrade` | 单独跳过某一项 |
| `-RepairVenvHome` | 把写死补丁号的 venv 改回 junction |
| `-IndexUrl` | PyPI 镜像。**默认留空** → 用 pip.ini 的 `index-url`；两者都没有时日志会 `WARN` |
| `-PythonMirror` | 解释器补丁的下载源。留空 = 官方 python-build-standalone（国内常不可达） |
| `-PythonUpgradeTimeoutSec` | 升级超时，默认 180 秒 |

镜像**不写死在脚本里**，因为每个人的可达源不同。三种传法：

```powershell
# 1) 命令行
.\scripts\update-uv.ps1 -IndexUrl https://<your-pypi-mirror>/simple

# 2) 计划任务动作里带上（推荐，改脚本不用重配）
#    经 wscript + run-hidden.vbs 隐藏启动（见 win-pi-maintenance 仓库）：
#    -WindowStyle Hidden 是"先建窗再隐藏"，会闪窗抢焦点；VBS 的 Run(cmd,0,True)
#    让控制台从创建起就隐藏，且透传退出码。
wscript.exe //B //Nologo "<仓库>\run-hidden.vbs" powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden `
  -File "%USERPROFILE%\.uv\update-uv.ps1" -IndexUrl https://<your-pypi-mirror>/simple

# 3) 都不传，靠 pip.ini
#    [global]
#    index-url = https://<your-pypi-mirror>/simple
```

国内环境**必须**至少配一种 —— 官方 PyPI 可达性差，脚本会在日志里
`WARN  no package index configured` 提醒。

## 文档清单

| 文档 | 内容 |
|---|---|
| [`docs/01-让智能体看见你的文档.md`](docs/01-让智能体看见你的文档.md) | 提醒文档该放哪、怎么写才会被读到 |
| [`docs/02-治理教程.md`](docs/02-治理教程.md) | 完整教程：诊断 → 决策 → 执行 → 验证 → 反模式 |
| [`docs/03-验收报告.md`](docs/03-验收报告.md) | 一台真实机器的前后对比 |
| [`docs/04-更新策略.md`](docs/04-更新策略.md) | 长期维护：五类对象各自的更新策略与编排 |
| [`templates/AGENTS.md`](templates/AGENTS.md) | 可直接放进项目根的智能体指令模板 |

### 治理 vs 维护

| | 解决什么 | 何时做 |
|---|---|---|
| [`02-治理教程.md`](docs/02-治理教程.md) | 从乱到整齐（**一次性**） | 环境已经乱了 |
| [`04-更新策略.md`](docs/04-更新策略.md) | 保持整齐（**长期**） | 治理完成之后 |

---

## 关键结论速览

| 结论 | 证据 |
|---|---|
| uv 的 `Astral` 注册名与 pymanager 的版本匹配规则错配 | `tagutils.py` 的 `CORE_COMPANY_NAMES` |
| 桥接必须指向 **junction** 而非版本目录 | uv 升级时重定向 junction，删除版本目录 |
| `automatic_install: false` 是必须的 | 实测：零运行时状态下任何启动命令都会自动装最新版 |
| 不要删全局 pip | 报错语义从"明确拒绝"退化为"像缺件" |
| 不要做 `pip` → `uv pip` 别名 | 实测 `pip --version` / `pip download` 都会失败 |
| `pythonw` 不能靠复制/改名 | PE 子系统不同；DLL 搜索基于 exe 目录 |
| `uv cache size` 数字偏高 | uv 用硬链接把文件接进 venv，同一份字节多个名字 |
| `uv self update` 没有 `--mirror`，`uv.toml` 的 `[[index]]` 也管不到它 | 实测其完整参数列表（见 [`docs/04-更新策略.md`](docs/04-更新策略.md) 第 2.1 节） |
| `uv python upgrade` 会**并排安装**新补丁版并重指 junction，**不删旧版** | 实测升级后 `3.13.17` 仍占 63 MB |
| venv 的 `pyvenv.cfg` 可能写死补丁号，导致升级后静默停滞 | 实测 7 个 venv 中 1 个写死（在无版本号 junction 存在之前创建） |
| 基础设施自动更新，行为相关的更新手动 | 补丁版含安全修复该自动；次版本和依赖必须人看 diff |
| 提醒文档放在用户目录 = 智能体读不到 | 实测 `%APPDATA%\Code\User\prompts` 为空时无人加载 |
| PowerShell 脚本必须存 UTF-8 **with BOM** | 无 BOM 时中文被按 GBK 解码，破坏引号配对 |

---

## 这份仓库回答什么问题

| 问题 | 去哪看 |
|---|---|
| 我怎么知道自己的 Python 环境乱不乱？ | [`scripts/diagnose.ps1`](scripts/diagnose.ps1) |
| 怎么整理？ | [`docs/02-治理教程.md`](docs/02-治理教程.md) |
| 为什么 `py -3.13` 在 uv 环境里用不了？ | [`docs/02-治理教程.md`](docs/02-治理教程.md) 第 5 节 |
| 整理好之后长期怎么维护、要不要自动更新？ | [`docs/04-更新策略.md`](docs/04-更新策略.md) |
| 我写的提醒文档为什么智能体读不到？ | [`docs/01-让智能体看见你的文档.md`](docs/01-让智能体看见你的文档.md) |
| 具体这台机器做了什么？ | [`docs/03-验收报告.md`](docs/03-验收报告.md) |
| 给智能体的指令模板？ | [`templates/AGENTS.md`](templates/AGENTS.md) |

---

## 适用性

- ✅ Windows 10（实测 22H2 / Build 19045）
- ✅ uv 0.13.x + Python Install Manager 26.x
- ⚠️ 脚本用 Windows PowerShell 5.1 语法编写，PowerShell 7 也能跑
- ⚠️ `setup-py-bridge.ps1` 只处理 `x86_64` 平台；ARM64 需改路径模板
- ⚠️ `update-uv.ps1` 覆盖 7 个 venv 的实测，`pyvenv.cfg` 扫描深度为 4 层

---

## 许可证
本项目采用 [MIT License](LICENSE) 开源。

## 声明

### 关于 AI 生成

本仓库的除Readme外的**全部内容**（文档、脚本、分析、结论）由 **AI 助手生成**，
基于 2026-12-10 在**一台真实 Windows 10 22H2（Build 19045.7940）机器**上的实操记录整理。

- 所有"实测"结论都来自真实的命令输出，不是推测
- **没有在其他机器、其他版本组合上验证过**
- 涉及注册表、卸载、删除的操作，**执行前请自行审查脚本**

### 无担保

脚本按"原样"提供，不提供任何明示或暗示的担保。

`setup-py-bridge.ps1` 和 `configure-pymanager.ps1` 会**修改 Windows 注册表和配置文件**。
虽然都做了幂等和备份设计，但**请务必**：

1. 先跑 `diagnose.ps1` 了解现状
2. 读懂脚本要做什么
3. 在可以回滚的环境中先试

因使用本仓库内容造成的任何损失，作者不承担责任。

### 第三方提及

文中引用了 `astral-sh/uv` 和 `python/pymanager` 的源码片段与 issue，
用于说明技术原理，遵循其各自许可（Apache-2.0 / MIT）。
本项目与 Astral、Python Software Foundation、Microsoft 均无关联。

---

*基于 Windows 10 22H2 (19045.7940) + uv 0.13.13 + pymanager 26.5 的实测 · 2026-12*
