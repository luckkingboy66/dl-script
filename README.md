# dl-script

**English** | [中文](README_zh.md)

One-click deep learning environment setup for Linux — powered by [uv](https://docs.astral.sh/uv/).

## Features

- **uv-managed Python** — reproducible project layout (`pyproject.toml` + `uv.lock` + `.venv`), no conda, no system Python pollution
- **Jupyter ready** — registers a named kernel that shows up in JupyterLab and the VS Code kernel picker
- **System-level GPU detection** — finds NVIDIA GPUs via `lspci`/sysfs (works even when no driver is installed)
- **Driver-only CUDA strategy** — if a GPU is present but the driver is missing, the script installs *just the driver*; the CUDA runtime ships inside the framework wheels, so no CUDA Toolkit bloat
- **Automatic CUDA flavor matching** — parses `nvidia-smi` and picks the right PyTorch wheel index (`cu130` / `cu126` / legacy `cu118` / `cpu`)
- **Framework choice** — PyTorch by default; interactive menu for TensorFlow / JAX / base-env-only
- **Broad distro support** — Ubuntu, Debian, Fedora, RHEL/Rocky/Alma, openSUSE, Arch (others get manual pointers and everything except the driver still works)
- **China mirror auto-detection** — TUNA PyPI index, Aliyun PyTorch wheels, `hf-mirror.com`, ghproxy-accelerated downloads when pypi.org is unreachable
- **Safe to re-run** — every step is idempotent; the intended flow after a driver install is *reboot → run the same command again*
- **WSL2 & container aware** — never installs a driver where it shouldn't

## Quick start

No need to clone this repository — just download and run:

```bash
curl -fsSL https://raw.githubusercontent.com/luckkingboy66/dl-script/main/setup.sh -o setup.sh
sudo bash setup.sh
```

> Run with `sudo` so the NVIDIA driver can be installed when needed. Without sudo, the driver step is skipped and everything else installs at user level. When launched via `sudo`, user-level artifacts (uv, the environment, the Jupyter kernel) are still installed into *your* home directory, not root's.

Behind the GFW? Use the accelerated download:

```bash
curl -fsSL https://ghproxy.cn/https://raw.githubusercontent.com/luckkingboy66/dl-script/main/setup.sh -o setup.sh
sudo bash setup.sh
```

Non-interactive (servers / provisioning):

```bash
sudo bash setup.sh --yes --framework pytorch --python 3.12
```

### Options

| Option | Values | Default | Description |
|---|---|---|---|
| `--framework` | `pytorch` `tensorflow` `jax` `none` | `pytorch` | framework to install |
| `--python` | `3.10`–`3.13` | `3.12` | Python version (installed by uv) |
| `--dir` | path | `~/dl-env` | environment directory |
| `--name` | name | `dl-env` | project & Jupyter kernel name |
| `--cuda` | `auto` `cu130` `cu126` `cpu` | `auto` | CUDA flavor (auto-picked from your driver) |
| `--mirror` | `auto` `cn` `off` | `auto` | China mirrors (auto-probed) |
| `--install-driver` / `--skip-driver` | — | ask | force / skip NVIDIA driver installation |
| `--yes`, `-y` | — | — | non-interactive, accept all defaults |
| `--dry-run` | — | — | print commands without executing anything |
| `--verbose` | — | — | debug output |

## After installation

```
~/dl-env/
├── pyproject.toml      # dependencies + PyTorch wheel index (locked, reproducible)
├── uv.lock
├── .venv/              # the actual environment
├── env.sh              # China mirror env vars (only when mirrors are enabled)
└── projects/
    └── example/
        └── hello.py    # device check example
```

### Working in subfolders (recommended workflow)

Create one subfolder per project under `projects/` — you do **not** need a venv per project. uv walks up the directory tree to find `pyproject.toml`, so from *any* subfolder:

```bash
cd ~/dl-env/projects/my-experiment
uv run python train.py        # automatically uses ~/dl-env/.venv
uv add timm                   # adds a dependency to the shared env (recorded in uv.lock)
```

Alternatively, activate manually: `source ~/dl-env/.venv/bin/activate`.
In VS Code, select the interpreter `~/dl-env/.venv/bin/python`.

Advanced users who want per-project dependency isolation can convert the layout into a [uv workspace](https://docs.astral.sh/uv/concepts/projects/workspaces/).

### Jupyter

```bash
cd ~/dl-env
uv run jupyter lab --ip=0.0.0.0
```

Pick the kernel named **`Python 3.12 (dl-env, PyTorch-cu130)`** (name varies with your options). The same kernel appears in VS Code's "Select Kernel" list because it is registered in `~/.local/share/jupyter/kernels/`.

## GPU & driver notes

- **Why driver-only?** `torch`, `tensorflow[and-cuda]` and `jax[cuda*]` wheels bundle the CUDA runtime libraries. The only system requirement is the NVIDIA kernel driver. The full CUDA Toolkit (`nvcc`) is needed only to compile custom ops (e.g. building flash-attn from source) — install it separately if you need that.
- **After a driver install, reboot and re-run the script.** Completed steps are skipped and the GPU wheel flavor is selected automatically.
- **`Driver/library version mismatch`** — the driver was upgraded but the old kernel module is still loaded. Reboot; do not reinstall.
- **Secure Boot** — DKMS-built modules must be MOK-signed; complete the MOK enrollment prompt at reboot or the driver won't load.
- **WSL2** — install the regular NVIDIA driver on *Windows*; never install a driver inside WSL. The script detects WSL and handles this.
- **Containers** — install the driver on the host and start the container with `--gpus all`.

## China mirrors

When `pypi.org` is unreachable (or with `--mirror cn`), the script uses:

- PyPI: `pypi.tuna.tsinghua.edu.cn`
- PyTorch wheels: `mirrors.aliyun.com/pytorch-wheels` (falls back to the official index if the flavor isn't mirrored)
- Python builds: ghproxy-accelerated `python-build-standalone`
- Hugging Face: `HF_ENDPOINT=https://hf-mirror.com`

Mirror env vars are written to `~/dl-env/env.sh`; the script asks before touching `~/.bashrc`. Disable with `--mirror off`.

## FAQ

- **No sudo?** Everything except the driver works: `bash setup.sh --skip-driver`.
- **Re-running is safe** — existing `pyproject.toml`, drivers, kernels and uv installs are detected and skipped.
- **`uv: command not found` after install** — ensure `~/.local/bin` is on your `PATH` (restart your shell).

## Uninstall

```bash
uv run jupyter kernelspec uninstall dl-env   # remove the Jupyter kernel
rm -rf ~/dl-env                              # remove the environment
```

The NVIDIA driver, if installed, is a regular distro package — remove it with your package manager if desired.

## For developers

```bash
git clone https://github.com/luckkingboy66/dl-script.git
cd dl-script
bash setup.sh --dry-run --yes    # preview every command without changing anything
shellcheck setup.sh
```

## License

[MIT](LICENSE)
