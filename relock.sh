#!/usr/bin/env bash
# Regenerates the lock file of the Python project in the current directory, or the
# nearest one above it: uv.lock or poetry.lock, whichever the project uses.
#
# Usage: relock [--mac] [--tool uv|poetry] [--no-host-certs] [lock options]
#
#   --mac              lock on this Mac instead of in a linux/amd64 container
#   --tool uv|poetry   use this tool instead of the one detected from the project
#   --no-host-certs    don't give the lock this machine's trusted certificates
#
# Every other option goes to `uv lock` or `poetry lock`, for example:
#   --upgrade               uv: move every dependency to its newest allowed version
#   --upgrade-package NAME  uv: upgrade one package
#   --regenerate            Poetry 2: move every dependency to its newest allowed version
#   --no-update             Poetry 1: keep locked versions (Poetry 1 updates them by default)
#
# The Linux lock runs in python:<version>-slim. The Python version comes from the
# Dockerfile, .python-version or pyproject.toml. Poetry's version comes from the
# Dockerfile or the poetry.lock header; uv's is the one installed here, if any.
# Private Artifact Registry indexes (*-python.pkg.dev) get a gcloud access token.
# The trusted certificates include the root CA of HTTPS-intercepting proxies such
# as Cloudflare WARP, which a container would otherwise reject.
#
# Needs Docker (uv instead, with --mac), and a logged-in gcloud for private indexes.

set -euo pipefail

usage() { sed -n '2,/^$/s/^# \{0,1\}//p' "$0"; }
die() {
  echo "relock: $*" >&2
  exit 1
}

mac=false
tool=
host_certs=true
lock_args=()
while [ $# -gt 0 ]; do
  case $1 in
    --mac) mac=true ;;
    --tool)
      [ $# -ge 2 ] || die "--tool needs uv or poetry."
      tool=$2
      shift
      ;;
    --tool=*) tool=${1#--tool=} ;;
    --no-host-certs) host_certs=false ;;
    -h | --help)
      usage
      exit 0
      ;;
    *) lock_args+=("$1") ;;
  esac
  shift
done

case $tool in
  "" | uv | poetry) ;;
  *) die "--tool must be uv or poetry, not '$tool'." ;;
esac
if $mac && [ "$(uname -s)" != Darwin ]; then
  die "--mac only works on a Mac."
fi

repo_root=$(git rev-parse --show-toplevel 2>/dev/null || :)

find_up() {
  local dir=$1
  while :; do
    if [ -e "$dir/$2" ]; then
      echo "$dir"
      return 0
    fi
    if [ "$dir" = "${repo_root:-/}" ] || [ "$dir" = / ]; then
      return 1
    fi
    dir=$(dirname "$dir")
  done
}

project_python_version() {
  local v=
  if [ -r "$project_dir/Dockerfile" ]; then
    v=$(sed -nE 's/^FROM[[:space:]]+python:([0-9]+\.[0-9]+).*/\1/p' "$project_dir/Dockerfile" | head -1 || :)
  fi
  if [ -z "$v" ] && [ -r "$project_dir/.python-version" ]; then
    v=$(grep -oE '^[0-9]+\.[0-9]+' "$project_dir/.python-version" | head -1 || :)
  fi
  if [ -z "$v" ]; then
    v=$(grep -m1 -E '^(requires-python|python)[[:space:]]*=' "$project_dir/pyproject.toml" |
      grep -oE '(<|<=|>|>=|~=|==|!=|\^|~)?[[:space:]]*[0-9]+\.[0-9]+' |
      grep -vE '^(<|>[^=]|!)' | head -1 | grep -oE '[0-9]+\.[0-9]+' || :)
  fi
  echo "${v:-3.12}"
}

poetry_version() {
  local v=
  if [ -r "$project_dir/Dockerfile" ]; then
    v=$(sed -nE 's/.*poetry==([0-9][0-9.]*[0-9]).*/\1/p; s/.*POETRY_VERSION[=[:space:]]+"?([0-9][0-9.]*[0-9]).*/\1/p' \
      "$project_dir/Dockerfile" | head -1 || :)
  fi
  if [ -z "$v" ] && [ -r "$project_dir/poetry.lock" ]; then
    v=$(sed -nE '1s/.*by Poetry ([0-9][0-9.]*[0-9]).*/\1/p' "$project_dir/poetry.lock")
  fi
  echo "$v"
}

project_dir=$(find_up "$(pwd -P)" pyproject.toml) || die "No pyproject.toml in this directory or above it."

if [ -z "$tool" ]; then
  if [ -e "$project_dir/poetry.lock" ]; then
    tool=poetry
  elif find_up "$project_dir" uv.lock >/dev/null; then
    tool=uv
  elif grep -qE '^\[tool\.poetry\]|poetry\.core\.masonry' "$project_dir/pyproject.toml"; then
    tool=poetry
  else
    tool=uv
  fi
fi

if [ "$tool" = uv ]; then
  lock_dir=$(find_up "$project_dir" uv.lock || echo "$project_dir")
  version=$(uv --version 2>/dev/null | awk '{print $2}' || :)
else
  lock_dir=$project_dir
  version=$(poetry_version)
fi
spec=$tool${version:+==$version}
python_version=$(project_python_version)
where=${project_dir#"${repo_root:-}"/}

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

private_hosts=$(cat "$project_dir/pyproject.toml" "$lock_dir/pyproject.toml" "$lock_dir/$tool.lock" 2>/dev/null |
  grep -oE '[a-z0-9-]+-python\.pkg\.dev' | sort -u || :)
if [ -n "$private_hosts" ]; then
  command -v gcloud >/dev/null || die "gcloud is not installed, and the project uses $private_hosts."
  token=$(gcloud auth print-access-token 2>/dev/null) || die "gcloud has no active login. Run: gcloud auth login"
  for host in $private_hosts; do
    printf 'machine %s\nlogin oauth2accesstoken\npassword %s\n' "$host" "$token"
  done >"$work/netrc"
fi

if $host_certs; then
  if [ "$(uname -s)" = Darwin ]; then
    {
      security find-certificate -a -p /System/Library/Keychains/SystemRootCertificates.keychain
      security find-certificate -a -p
    } >"$work/certs.pem"
  else
    for bundle in /etc/ssl/certs/ca-certificates.crt /etc/pki/tls/certs/ca-bundle.crt; do
      if [ -r "$bundle" ]; then
        cat "$bundle" >"$work/certs.pem"
        break
      fi
    done
  fi
fi

if $mac; then
  command -v uv >/dev/null || die "uv is not installed."
  cd "$project_dir"
  if [ -s "$work/certs.pem" ]; then
    export SSL_CERT_FILE="$work/certs.pem" REQUESTS_CA_BUNDLE="$work/certs.pem" UV_NATIVE_TLS=true
  fi
  if [ -s "$work/netrc" ]; then
    export NETRC="$work/netrc"
  fi
  echo "Locking $where with $spec on this Mac"
  if [ "$tool" = uv ]; then
    uv lock ${lock_args[@]+"${lock_args[@]}"}
  else
    POETRY_VIRTUALENVS_PATH="$work/venvs" POETRY_VIRTUALENVS_USE_POETRY_PYTHON=true \
      uvx --python "$python_version" --from "$spec" poetry lock ${lock_args[@]+"${lock_args[@]}"}
  fi
  exit
fi

command -v docker >/dev/null || die "docker is not installed."
mount_root=${repo_root:-$lock_dir}
image=python:$python_version-slim
docker_args=(
  --rm --init --interactive
  --platform linux/amd64
  --user "$(id -u):$(id -g)"
  -e HOME=/tmp
  -e POETRY_VIRTUALENVS_CREATE=false
  -v "$mount_root:/work"
  -w "/work${project_dir#"$mount_root"}"
)

# The certificates and the netrc reach the container on stdin, as a tar of $work.
# A bind mount needs the path on the machine that runs the container engine, and
# that machine may not share this folder (a VM such as colima, or a remote engine).
echo "Locking $where with $spec in $image (linux/amd64)"
COPYFILE_DISABLE=1 tar -C "$work" -cf - . |
  docker run "${docker_args[@]}" "$image" sh -c '
  set -e
  mkdir -p /tmp/relock-in
  tar -xf - -C /tmp/relock-in --warning=no-unknown-keyword
  if [ ! -e pyproject.toml ]; then
    echo "relock: the container cannot see $3. Share that folder with your container engine." >&2
    exit 1
  fi
  if [ -s /tmp/relock-in/certs.pem ]; then
    cat /etc/ssl/certs/ca-certificates.crt /tmp/relock-in/certs.pem >/tmp/ca-bundle.pem
    export SSL_CERT_FILE=/tmp/ca-bundle.pem REQUESTS_CA_BUNDLE=/tmp/ca-bundle.pem
    export PIP_CERT=/tmp/ca-bundle.pem UV_NATIVE_TLS=true
  fi
  if [ -s /tmp/relock-in/netrc ]; then
    export NETRC=/tmp/relock-in/netrc
  fi
  tool=$1
  spec=$2
  shift 3
  pip install --quiet --user --no-warn-script-location --disable-pip-version-check "$spec"
  exec "/tmp/.local/bin/$tool" lock "$@"
' sh "$tool" "$spec" "$project_dir" ${lock_args[@]+"${lock_args[@]}"}
