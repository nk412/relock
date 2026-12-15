# relock.sh

`relock` regenerates a Python project's lock file, `uv.lock` or `poetry.lock`.
By default it locks inside a Linux container, so dependencies resolve on the
same platform as your Docker images. It also works behind proxies that
intercept HTTPS, such as Cloudflare WARP, and it logs in to private Google
Artifact Registry indexes with your gcloud account.

- [Install](#install)
- [Use](#use)
- [What you need](#what-you-need)
- [How it chooses the tool and versions](#how-it-chooses-the-tool-and-versions)
- [Private indexes](#private-indexes)
- [Proxy certificates](#proxy-certificates)
- [Limits](#limits)

## Install

Clone the repo and link the script into a folder on your `PATH`:

```bash
git clone https://github.com/nk412/relock.git
ln -s "$PWD/relock/relock.sh" ~/bin/relock
```

## Use

Run `relock` in a project folder, or in any folder below it:

```bash
relock                          # lock in a linux/amd64 container
relock --mac                    # lock on this Mac instead
relock --upgrade                # uv: move every dependency to its newest allowed version
relock --upgrade-package NAME   # uv: upgrade one package
relock --regenerate             # Poetry 2: move every dependency to its newest allowed version
relock --no-update              # Poetry 1: keep locked versions
```

| Option | What it does |
|---|---|
| `--mac` | Locks on this Mac instead of in a container. |
| `--tool uv\|poetry` | Uses this tool instead of the one `relock` detects. |
| `--no-host-certs` | Doesn't give the lock this machine's trusted certificates. |
| `-h`, `--help` | Shows the usage text. |

Every other option goes to `uv lock` or `poetry lock` unchanged.

## What you need

- **Docker**, for the default Linux lock.
- **uv**, for `--mac`.
- **gcloud**, logged in, if the project uses a private Artifact Registry index.

You don't need Poetry installed: `relock` installs the version the project
uses each time it runs.

## How it chooses the tool and versions

`relock` looks for the nearest `pyproject.toml` at or above the current folder.
That folder is the project.

| What | Where it comes from, in order |
|---|---|
| Tool | Poetry if the project has a `poetry.lock`. uv if there's a `uv.lock` in the project or above it, as in a uv workspace. Otherwise, Poetry if `pyproject.toml` has a `[tool.poetry]` section or the Poetry build backend, and uv if not. |
| Python version | The project Dockerfile's `FROM python:X.Y` line, then `.python-version`, then the lowest version `pyproject.toml` allows. 3.12 if none of these say. |
| Poetry version | `poetry==X` or `POETRY_VERSION` in the project Dockerfile, then the `poetry.lock` header. The latest release if neither says. |
| uv version | The uv installed on this machine. The latest release if there's none. |
| Container image | `python:<Python version>-slim`, on `linux/amd64`. |

The container mounts the whole git repo, so path dependencies and uv workspace
members resolve. It runs as your user, so the lock file keeps your ownership.

## Private indexes

`relock` looks for Artifact Registry Python hosts (`*-python.pkg.dev`) in
`pyproject.toml` and the lock file. For each host it finds, it writes a
temporary netrc file with a `gcloud auth print-access-token` token. uv and
Poetry both read that file, so the index names in `pyproject.toml` don't
matter. `relock` deletes the file when it finishes.

## Proxy certificates

Proxies that intercept HTTPS, such as Cloudflare WARP, sign traffic with their
own root certificate. Your machine trusts it, but a container doesn't, so
downloads fail with `CERTIFICATE_VERIFY_FAILED`.

`relock` passes this machine's trusted certificates to the lock:

- **On macOS**, it exports the system root certificates and the certificates
  in your keychains.
- **On Linux**, it uses the system CA bundle.

Inside the container, it adds them to the image's own bundle. Without such a
proxy, this changes nothing. Use `--no-host-certs` to turn it off.

## Limits

- The container mounts the git repo, so your container engine must be able to
  see the repo folder. Docker Desktop and OrbStack share your home folder and
  more by default. colima, Lima and Rancher Desktop share only your home folder.
  `relock` stops with an error if the container can't see the project. The
  certificates and the netrc go to the container on stdin, so they need no
  shared folder.
- The Linux lock runs on `linux/amd64` only. On Apple silicon it runs under
  emulation, which is slower.
- The container is a plain `python:X.Y-slim` image, not your Dockerfile's base
  image. It has no compilers, so a package that ships only a source
  distribution may fail to build its metadata.
- `--mac` uses your local uv and Poetry caches. Poetry can then write file
  lists from stale cached metadata, so the lock can differ from a Linux lock.
- Poetry 1 updates every locked version by default. Pass `--no-update` to keep
  them.
