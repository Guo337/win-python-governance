# Python 环境硬约束

> 本文件由 `AGENTS.md` / 用户级 `instructions` 引用。
> **改动机器上的 Python 环境前，必须先读这里。**

---

## 🛑 不要做的事

| 操作 | 后果 |
|---|---|
| 删 `HKCU\Software\Python\CPython\3.13` | `py -3.13` 立刻失效；报错会诱导后续操作**装第二份 Python** |
| 执行 `py install <版本>` | 会装官方 CPython，与现有桥接形成双匹配歧义 |
| 改 `CPython\3.13\InstallPath` 为**版本目录** | uv 升级后目录被删 → `py` 报 `0x80070003` |
| `pip install uv` | 让 `uv self update` 永久失效 |
| 删全局 `pip` | 报错从"明确拒绝"退化为"看起来像缺件" |
| 做 `pip` → `uv pip` 别名 | shim 会说谎（`pip --version` / `pip download` 都会报错） |
| 复制 `python.exe` 改名 `pythonw.exe` | PE 子系统不同（CONSOLE vs GUI），GUI 场景闪黑框 |
| 删 `%APPDATA%\uv\` 下任何东西 | 唯一解释器所在 |
| 删含 `pyvenv.cfg` 的目录 | 可能是用户在用的项目环境 |

---

## 环境事实

| 项 | 值 |
|---|---|
| 唯一解释器 | uv 托管的 CPython **3.13.18** |
| 解释器路径 | `%APPDATA%\uv\python\cpython-3.13.18-windows-x86_64-none\` |
| 稳定入口（junction） | `%APPDATA%\uv\python\cpython-3.13-windows-x86_64-none\` |
| 用户命令 | `%USERPROFILE%\.local\bin\{python,python3,python3.13,uv,uvx,uvw}.exe` |
| 启动器 | `%LOCALAPPDATA%\Microsoft\WindowsApps\{py,pyw,pymanager}.exe`（AppX 别名） |
| uv 配置 | `%APPDATA%\uv\uv.toml`（包索引镜像，按本机环境配置） |
| pymanager 配置 | `%APPDATA%\Python\pymanager.json`（`default_tag: "3.13"`，`automatic_install: false`） |
| 说明文档 | `%USERPROFILE%\.uv\README.md` |

**`HKLM\Software\Python` 必须保持为空**（没有机器级 Python）。

---

## 为什么 `CPython\3.13` 不是残留

`py` 用 PEP 514 注册表发现解释器，但**版本选择器（`-3`、`-3.13`）只匹配核心公司名**。

pymanager 源码 `src/manage/tagutils.py`：

```python
CORE_COMPANY_NAMES = frozenset(map(str.casefold, ["CPython", "PythonCore", ""]))
```

uv 注册在 `Astral` 下（符合 PEP 514 礼节，不占官方命名空间）→ 匹配不上。

所以我们手写了一个桥接：

| 决定 | 值 | 为什么 |
|---|---|---|
| 公司名 | `CPython` | 在核心名单里，且不被官方安装器占用 |
| 标签 | `3.13`（**无补丁号**） | uv 升级会删 `Astral\CPython3.13.18`，不会碰 `CPython\3.13` |
| `InstallPath` | 指向 **junction** | uv 升级是**重定向** junction，注册项零改动 |

**三项合起来 = Python 补丁升级后无需修改任何配置。**

删掉它之后：

```text
$ py -3.13 script.py
[ERROR] No runtime installed that matches 3.13.
        Try running "py install 3.13".
```

**这句提示是陷阱** —— 照做会装第二份 Python，破坏单运行时布局。

---

## 验证

```powershell
# 全部应输出 3.13.x
python -c "import sys;print(sys.version.split()[0])"
py     -c "import sys;print(sys.version.split()[0])"
py -3.13 -c "import sys;print(sys.version.split()[0])"

# 应显示 2 行，都指向同一解释器
py list

# 完整检查（17 项）
.\scripts\verify.ps1 -ExpectPyTag 3.13
```

### 健康判据

| 检查 | 期望 |
|---|---|
| `py list` | 2 行：`CPython\3.13`（带 `*`）和 `Astral\CPython3.13.18` |
| `CPython\3.13\InstallPath` 默认值 | 以 `cpython-3.13-windows-x86_64-none` 结尾（**无补丁号**） |
| `py -3.13.18` | **应报错**（有意设计：若可用，升级后会跑新版却声称旧版） |
| 全局 `pip install x` | 报 `externally-managed-environment` |
| 全局 site-packages | 只有 `pip` / `pip-*.dist-info` / `README.txt` |

---

## 自愈机制

`%USERPROFILE%\.uv\update-uv.ps1` 每周日 03:30 由计划任务 `uv Self Auto Update` 运行：

1. 从 PyPI 更新 uv 二进制（轮子走镜像，不依赖 GitHub）
2. **升级 Python 补丁版**（如 3.13.17 → 3.13.18），升级前先扫描是否有 venv
   把补丁号写死；有就跳过并列出来，不硬升
3. 清理被取代的旧补丁版（`uv python uninstall`，每个约 60 MB）
4. **校验 `CPython\3.13` 桥接**，断链自动重建、悬空自动删除
5. 检查 `py` 解析出的路径是否在 uv 目录内（防官方 CPython 混入）

日志：`%USERPROFILE%\.uv\logs\auto-update.log`

**镜像不在脚本里**。`-IndexUrl` 默认留空时用 pip.ini 的 `index-url`，
两者都没配会 `WARN`。手动跑要带镜像：

```powershell
%USERPROFILE%\.uv\update-uv.ps1 -IndexUrl https://<your-pypi-mirror>/simple
```

**不要**往脚本里硬编码镜像地址 —— 那是环境配置，应放在计划任务参数或 pip.ini。

如果桥接被误删，**等一次周任务**或手动跑：

```powershell
.\scripts\setup-py-bridge.ps1 -MajorMinor 3.13
```

如果日志出现 `SKIP  interpreter upgrade: N venv(s) pin a patch version`，
说明有 venv 把补丁号写死了，需要你确认后跑：

```powershell
%USERPROFILE%\.uv\update-uv.ps1 -RepairVenvHome
```

---

## 更多

| 想了解 | 看 |
|---|---|
| 完整机制、反模式、实测证据 | `%USERPROFILE%\.uv\README.md` |
| 从零治理环境 | 本仓库 `docs/02-治理教程.md` |
| 长期维护、更新策略 | 本仓库 `docs/04-更新策略.md` |

**更新原则**：基础设施自动更新，行为相关的更新手动。

| 对象 | 谁管 |
|---|---|
| uv 二进制、Python 补丁版（3.13.x） | 周任务自动 |
| Python 次版本（3.14）、项目依赖 | 人工，**不要**主动跑 |

**不要**主动跑 `uv lock --upgrade` 或 `uv python install 3.14`——
会改代码行为，需人看 diff。
