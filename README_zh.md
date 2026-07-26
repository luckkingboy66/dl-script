# dl-script

[English](README.md) | **中文**

Linux 深度学习环境一键配置脚本 — 基于 [uv](https://docs.astral.sh/uv/)。

## 特性

- **uv 管理 Python** — 项目式布局（`pyproject.toml` + `uv.lock` + `.venv`），可复现、可版本控制，不依赖 conda、不污染系统 Python
- **Jupyter 开箱即用** — 自动注册命名内核，在 JupyterLab 与 VS Code 的内核选择器中直接可见
- **系统层 GPU 检测** — 通过 `lspci`/sysfs 扫描 PCI 总线识别 NVIDIA GPU（即使驱动尚未安装也能检测到）
- **只装驱动的 CUDA 策略** — 检测到 GPU 但缺驱动时，只安装 NVIDIA 驱动；CUDA 运行时由框架 wheel 自带，无需安装臃肿的 CUDA Toolkit
- **CUDA 口味自动匹配** — 解析 `nvidia-smi`，自动选择匹配的 PyTorch wheel 源（`cu130` / `cu126` / 旧驱动 `cu118` / `cpu`）
- **框架可选** — 默认 PyTorch，交互式菜单可选 TensorFlow / JAX / 仅基础环境
- **发行版尽量通用** — Ubuntu、Debian、Fedora、RHEL/Rocky/Alma、openSUSE、Arch（其余发行版给出手动指引，驱动以外的步骤照常执行）
- **国内镜像自动检测** — pypi.org 不可达时自动启用 TUNA PyPI 源、阿里云 PyTorch wheel 镜像、`hf-mirror.com`、ghproxy 加速下载
- **可安全重跑** — 每一步均幂等；装完驱动后的标准流程就是 *重启 → 原命令重跑一遍*
- **WSL2 / 容器感知** — 绝不在不该装驱动的地方装驱动

## 快速开始

无需 clone 仓库，直接下载执行：

```bash
curl -fsSL https://raw.githubusercontent.com/luckkingboy66/dl-script/main/setup.sh -o setup.sh
sudo bash setup.sh
```

> 建议以 `sudo` 启动，以便在需要时安装 NVIDIA 驱动；不用 sudo 时驱动步骤会被跳过，其余步骤均为用户级安装。通过 `sudo` 启动时，uv、环境目录、Jupyter 内核等用户级内容仍会安装到*你自己*的家目录，不会落到 root 名下。

国内网络加速下载：

```bash
curl -fsSL https://ghproxy.cn/https://raw.githubusercontent.com/luckkingboy66/dl-script/main/setup.sh -o setup.sh
sudo bash setup.sh
```

非交互模式（服务器 / 自动化部署）：

```bash
sudo bash setup.sh --yes --framework pytorch --python 3.12
```

### 参数说明

| 参数 | 取值 | 默认 | 说明 |
|---|---|---|---|
| `--framework` | `pytorch` `tensorflow` `jax` `none` | `pytorch` | 要安装的框架 |
| `--python` | `3.10`–`3.13` | `3.12` | Python 版本（由 uv 安装） |
| `--dir` | 路径 | `~/dl-env` | 环境目录 |
| `--name` | 名称 | `dl-env` | 项目名 / Jupyter 内核名 |
| `--cuda` | `auto` `cu130` `cu126` `cpu` | `auto` | CUDA 口味（按驱动自动选择） |
| `--mirror` | `auto` `cn` `off` | `auto` | 国内镜像（自动探测网络） |
| `--install-driver` / `--skip-driver` | — | 询问 | 强制安装 / 跳过 NVIDIA 驱动 |
| `--yes`, `-y` | — | — | 非交互，所有询问取默认值 |
| `--dry-run` | — | — | 只打印命令，不做任何更改 |
| `--verbose` | — | — | 输出调试信息 |

## 安装后的目录结构

```
~/dl-env/
├── pyproject.toml      # 依赖 + PyTorch wheel 源配置（锁定，可复现）
├── uv.lock
├── .venv/              # 实际的虚拟环境
├── env.sh              # 国内镜像环境变量（仅启用镜像时生成）
└── projects/
    └── example/
        └── hello.py    # 设备检测示例
```

### 在子文件夹中开展项目（推荐工作流）

在 `projects/` 下为每个项目建一个子文件夹即可，**不需要**每个项目单独建虚拟环境。uv 会沿目录树向上查找 `pyproject.toml`，所以在*任意*子文件夹中：

```bash
cd ~/dl-env/projects/my-experiment
uv run python train.py        # 自动使用 ~/dl-env/.venv 环境
uv add timm                   # 向共享环境添加依赖（写入 uv.lock）
```

也可以手动激活：`source ~/dl-env/.venv/bin/activate`。
VS Code 中选择解释器 `~/dl-env/.venv/bin/python` 即可。

需要项目级依赖隔离的高级用户可以把布局改造成 [uv workspace](https://docs.astral.sh/uv/concepts/projects/workspaces/)。

### Jupyter

```bash
cd ~/dl-env
uv run jupyter lab --ip=0.0.0.0
```

内核选择 **`Python 3.12 (dl-env, PyTorch-cu130)`**（名称随参数变化）。该内核注册在 `~/.local/share/jupyter/kernels/`，VS Code 的 "Select Kernel" 列表中同样可见。

## GPU 与驱动说明

- **为什么只装驱动？** `torch`、`tensorflow[and-cuda]`、`jax[cuda*]` 的 wheel 包自带 CUDA 运行时库，系统层面只需要 NVIDIA 内核驱动。完整 CUDA Toolkit（`nvcc`）仅在编译自定义算子（如从源码编译 flash-attn）时才需要，届时按需单独安装即可。
- **装完驱动请重启，然后重跑脚本。** 已完成的步骤会自动跳过，并自动切换到 GPU 版 wheel。
- **`Driver/library version mismatch`** — 驱动升级了但旧内核模块仍在运行。重启即可，不要重装。
- **Secure Boot** — DKMS 编译的模块需要 MOK 签名，重启时按提示完成 MOK 注册，否则驱动无法加载。
- **WSL2** — 请在 *Windows* 侧安装常规 NVIDIA 驱动，绝不要在 WSL 内装驱动。脚本会自动检测并处理。
- **容器** — 在宿主机装驱动，容器以 `--gpus all` 启动。

## 国内镜像

当 `pypi.org` 不可达（或指定 `--mirror cn`）时，脚本使用：

- PyPI：`pypi.tuna.tsinghua.edu.cn`
- PyTorch wheel：`mirrors.aliyun.com/pytorch-wheels`（对应口味未镜像时回退官方源）
- Python 发行包：ghproxy 加速的 `python-build-standalone`
- Hugging Face：`HF_ENDPOINT=https://hf-mirror.com`

镜像变量写入 `~/dl-env/env.sh`；写入 `~/.bashrc` 前脚本会先询问。用 `--mirror off` 可关闭。

## 常见问题

- **没有 sudo？** 除驱动外全部可用：`bash setup.sh --skip-driver`。
- **重复运行是安全的** — 已存在的 `pyproject.toml`、驱动、内核、uv 都会被检测并跳过。
- **安装后 `uv: command not found`** — 确认 `~/.local/bin` 在 `PATH` 中（重开一个终端）。

## 卸载

```bash
uv run jupyter kernelspec uninstall dl-env   # 移除 Jupyter 内核
rm -rf ~/dl-env                              # 删除环境目录
```

NVIDIA 驱动（如果安装过）是普通的发行版软件包，需要时用包管理器卸载即可。

## 开发者

```bash
git clone https://github.com/luckkingboy66/dl-script.git
cd dl-script
bash setup.sh --dry-run --yes    # 预览全部命令，不做任何更改
shellcheck setup.sh
```

## 许可证

[MIT](LICENSE)
