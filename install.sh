#!/usr/bin/env bash
#
# One-shot installer for PentestAI-Cage.
#
#   sudo ./install.sh                    # install the cage; asks which tools to set up
#   sudo ./install.sh --artex --cairn --strix --cyberstrike  # select tools (additive to what .env already enables)
#   sudo ./install.sh --tools artex,cairn,strix,cyberstrike
#   sudo ./install.sh --no-up            # install the cage only: daemon, config, .env.
#                                        # No tool prompts, no model provider prompts,
#                                        # no repository prompts, nothing built or started.
#   sudo ./install.sh --allow-model HOST:PORT  # allow a private model endpoint and recreate ARTEX
#   sudo ./install.sh --uninstall
#
# Tools: artex, cairn, strix, cyberstrike. Each runs on its own network and is isolated from the
# others. Without a tool switch an interactive run asks; a non-interactive run
# uses what .env enables, or ARTEX alone on a first install.
# --no-up never asks: it installs the cage alone and leaves COMPOSE_PROFILES alone.
# Safe to re-run: config, token and .env are only created when missing.

set -Eeuo pipefail

export PATH="/usr/local/sbin:/usr/sbin:/sbin:${PATH:-/usr/bin:/bin}"

LAB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ARTEX_REPO="https://github.com/LuemmelSec/ARTEX.git#main"
ARTEX_URL="http://127.0.0.1:8787"
TOKEN_WAIT="${ARTEX_TOKEN_WAIT:-300}"   # seconds to wait for ARTEX to print its setup token

info() { printf '\033[36m[*]\033[0m %s\n' "$*"; }
ok()   { printf '\033[32m[+]\033[0m %s\n' "$*"; }
warn() { printf '\033[33m[!]\033[0m %s\n' "$*"; }
die()  { printf '\033[31m[x]\033[0m %s\n' "$*" >&2; exit 1; }
section() { printf '\n\033[1m── %s ──\033[0m\n' "$*"; }

# Never die silently: say which command failed and where.
trap 'rc=$?; printf "\033[31m[x]\033[0m install.sh failed (exit %s) at line %s: %s\n" "$rc" "$LINENO" "$BASH_COMMAND" >&2' ERR

randstr() { python3 -c 'import secrets,string,sys;a=string.ascii_letters+string.digits;print("".join(secrets.choice(a) for _ in range(int(sys.argv[1]))))' "$1"; }

normalize_model_endpoint() {
  python3 - "$1" <<'PY'
import re
import sys
from urllib.parse import urlsplit

value = sys.argv[1]
try:
    if not value or any(c.isspace() for c in value):
        raise ValueError("enter a hostname or IPv4 address, optionally with a port")
    if "://" not in value:
        value = "http://" + value
    url = urlsplit(value)
    if (url.scheme not in ("http", "https") or not url.hostname or
            url.username is not None or url.password is not None or
            url.query or url.fragment or url.netloc.endswith(":") or
            not re.fullmatch(r"[a-zA-Z0-9.-]+", url.hostname) or
            not re.fullmatch(r"[a-zA-Z0-9._~/-]*", url.path)):
        raise ValueError("use an HTTP(S) URL or hostname:port without credentials, query, or fragment")
    port = url.port if url.port is not None else (443 if url.scheme == "https" else 80)
    if port < 1:
        raise ValueError("port must be between 1 and 65535")
    host = url.hostname.lower()
    authority = host + (":" + str(url.port) if url.port is not None else "")
    path = url.path.rstrip("/") or "/v1"
    print(url.scheme + "://" + authority + path)
    print("%s:%s" % (host, port))
except ValueError as exc:
    print("Invalid model endpoint: %s" % exc, file=sys.stderr)
    sys.exit(1)
PY
}

set_env_var() {
  local value
  value="$(printf '%s' "$2" | sed -e 's/[\\|&]/\\&/g')"
  if grep -Eq "^#? ?$1=" "$LAB_DIR/.env"; then
    sed -i -E "s|^#? ?$1=.*|$1=$value|" "$LAB_DIR/.env"
  else
    printf '%s=%s\n' "$1" "$2" >>"$LAB_DIR/.env"
  fi
}

env_value() { sed -n "s/^$1=//p" "$LAB_DIR/.env" 2>/dev/null | tail -n 1; }

ask_yes_no() {   # ask_yes_no "question" default(y|n)
  local answer
  while true; do
    read -r -p "$1 " answer || answer=""
    case "$answer" in
      y|Y|yes|YES) return 0 ;;
      n|N|no|NO) return 1 ;;
      "") [ "$2" = y ] && return 0 || return 1 ;;
      *) warn "please answer yes or no" ;;
    esac
  done
}

add_private_model_endpoint() {
  python3 - "$1" "$2" <<'PY'
import os
import re
import sys
import tempfile

path, endpoint = sys.argv[1:]
key = "ARTEX_LLM_PRIVATE_ENDPOINTS"
with open(path, "r", encoding="utf-8", newline="") as fh:
    lines = fh.readlines()
pattern = re.compile(r"^\s*(?:export\s+)?" + key + r"\s*=(.*?)(\r?\n)?$")
matches = [(i, pattern.match(line)) for i, line in enumerate(lines)]
matches = [(i, match) for i, match in matches if match]
if len(matches) > 1:
    sys.exit("Multiple %s entries in .env; resolve them before continuing" % key)
if matches:
    index, match = matches[0]
    value = match.group(1).strip()
    parsed = re.fullmatch(r'''(?:"([^"]*)"|'([^']*)'|([^#]*?))\s*(#.*)?''', value)
    if not parsed:
        sys.exit("Cannot safely update %s in .env; edit it manually" % key)
    entries = [item.strip() for item in (parsed.group(1) or parsed.group(2) or parsed.group(3) or "").split(",") if item.strip()]
    if any(re.search(r"""[\s#'"\\$]""", item) for item in entries):
        sys.exit("Cannot safely update %s in .env; edit it manually" % key)
    if endpoint.lower() in (item.lower() for item in entries):
        sys.exit(0)
    entries.append(endpoint)
    comment = " " + parsed.group(4) if parsed.group(4) else ""
    lines[index] = "%s=%s%s%s" % (key, ",".join(entries), comment, match.group(2) or "\n")
else:
    if lines and not lines[-1].endswith(("\n", "\r")):
        lines[-1] += "\n"
    lines.append("%s=%s\n" % (key, endpoint))
stat = os.stat(path)
fd, tmp = tempfile.mkstemp(prefix=".artex-env-", dir=os.path.dirname(os.path.abspath(path)))
try:
    os.fchmod(fd, stat.st_mode & 0o7777)
    os.fchown(fd, stat.st_uid, stat.st_gid)
    with os.fdopen(fd, "w", encoding="utf-8", newline="") as fh:
        fd = -1
        fh.writelines(lines)
        fh.flush()
        os.fsync(fh.fileno())
    os.replace(tmp, path)
finally:
    if fd != -1:
        os.close(fd)
    if os.path.exists(tmp):
        os.unlink(tmp)
PY
}

MODE="up"
TOOLS_ARG=""
ALLOW_ENDPOINT=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --up)        MODE="up" ;;
    --no-up)     MODE="no-up" ;;
    --uninstall) MODE="uninstall" ;;
    --allow-model)
      MODE="allow-model"
      if [ "$#" -gt 1 ] && [ "${2#--}" = "$2" ]; then ALLOW_ENDPOINT="$2"; shift; fi ;;
    --artex|--cairn|--strix|--cyberstrike) TOOLS_ARG="$TOOLS_ARG ${1#--}" ;;
    --tools)
      [ "$#" -gt 1 ] || die "--tools needs a comma-separated list (e.g. artex,cairn)"
      TOOLS_ARG="$TOOLS_ARG ${2//,/ }"; shift ;;
    -h|--help)   sed -n '3,17p' "$0"; exit 0 ;;
    *)           die "unknown option: $1 (see --help)" ;;
  esac
  shift
done

[ "$(uname -s)" = "Linux" ] || die "Linux only (nftables, conntrack, systemd)"
[ "$(id -u)" -eq 0 ] || die "run as root (sudo ./install.sh)"

# --------------------------------------------------------------------- remove
if [ "$MODE" = "uninstall" ]; then
  info "stopping and removing the egress daemon"
  for svc in cage-egressd artex-egressd; do
    systemctl disable --now "$svc.service" 2>/dev/null || true
    rm -f "/etc/systemd/system/$svc.service"
  done
  systemctl daemon-reload
  /usr/bin/python3 /opt/cage-egress/egressd.py --teardown 2>/dev/null || true
  /usr/bin/python3 /opt/artex-egress/egressd.py --teardown 2>/dev/null || true
  rm -rf /opt/cage-egress /var/lib/cage-egress /opt/artex-egress /var/lib/artex-egress
  ok "daemon removed. /etc/pentest-cage and the lab directory were kept."
  exit 0
fi

if [ "$MODE" = "allow-model" ]; then
  [ -f "$LAB_DIR/.env" ] || die ".env not found; run the installer first"
  command -v python3 >/dev/null || die "python3 not found; run the installer first"
  command -v docker >/dev/null || die "Docker not found"
  docker compose version >/dev/null 2>&1 || die "Docker Compose plugin is unavailable"
  systemctl is-active --quiet cage-egressd.service \
    || die "egress daemon is not running; start it before recreating ARTEX"
  endpoint="$ALLOW_ENDPOINT"
  if [ -z "$endpoint" ]; then
    [ -t 0 ] || die "provide the model endpoint as an argument when running non-interactively"
    read -r -p "ARTEX model provider hostname:port or URL: " endpoint || die "no model endpoint entered"
  fi
  normalized="$(normalize_model_endpoint "$endpoint")" || die "invalid model endpoint"
  model_hostport="${normalized#*$'\n'}"
  add_private_model_endpoint "$LAB_DIR/.env" "$model_hostport" \
    || die "could not update the private model endpoint list"
  info "authorized $model_hostport for ARTEX model listing; recreating ARTEX"
  ( cd "$LAB_DIR" && docker compose up -d --no-deps artex ) \
    || die "could not recreate ARTEX; the endpoint is saved in .env"
  ok "enter your model URL in ARTEX and approve its destination in the egress console"
  exit 0
fi

# ------------------------------------------------------------------ preflight
command -v systemctl >/dev/null || die "systemd is required"
command -v apt-get >/dev/null || die "apt-get not found — this installer targets Debian/Ubuntu"
[ -d /run/systemd/system ] || die "systemd must be running as the init system"
[ -r /etc/os-release ] || die "cannot identify the operating system (/etc/os-release missing)"
. /etc/os-release
case "${ID:-}" in
  debian|ubuntu) docker_distro="$ID" ;;
  *) die "automatic dependency installation supports Debian and Ubuntu, not ${ID:-unknown}" ;;
esac
docker_codename="${UBUNTU_CODENAME:-${VERSION_CODENAME:-}}"
[ -n "$docker_codename" ] || die "cannot determine the Debian/Ubuntu release codename"

export DEBIAN_FRONTEND=noninteractive
info "checking system packages"
apt-get update -qq || die "apt update failed; check the configured repositories and network"
missing=()
for package in nftables conntrack git curl python3 ca-certificates kmod procps; do
  if [ "$(dpkg-query -W -f='${db:Status-Status}' "$package" 2>/dev/null || true)" != "installed" ]; then
    missing+=("$package")
  fi
done
if [ "${#missing[@]}" -gt 0 ]; then
  info "installing missing packages: ${missing[*]}"
  apt-get install -y --no-remove --no-install-recommends "${missing[@]}" \
    || die "could not install required system packages"
fi
for dependency in nft:nftables conntrack:conntrack git:git curl:curl python3:python3 modprobe:kmod sysctl:procps; do
  executable="${dependency%%:*}"
  package="${dependency#*:}"
  if ! command -v "$executable" >/dev/null; then
    warn "$executable is missing; reinstalling $package"
    apt-get install -y --no-remove --no-install-recommends --reinstall "$package" \
      || die "could not reinstall $package"
    command -v "$executable" >/dev/null \
      || die "$executable is still unavailable after reinstalling $package; check PATH and package installation"
  fi
done

docker_candidate_available() {
  LC_ALL=C apt-cache policy "$1" | awk '$1 == "Candidate:" && $2 != "(none)" { found=1 } END { exit !found }'
}

install_docker_packages() {
  local package key_tmp
  for package in "$@"; do
    if ! docker_candidate_available "$package"; then
      info "configuring Docker's official apt repository"
      install -d -m 0755 /etc/apt/keyrings
      if [ ! -f /etc/apt/keyrings/artex-docker.asc ]; then
        key_tmp="$(mktemp /etc/apt/keyrings/artex-docker.asc.XXXXXX)"
        curl -fsSL "https://download.docker.com/linux/$docker_distro/gpg" \
          -o "$key_tmp" || {
            rm -f "$key_tmp"
            die "could not download Docker's repository signing key"
          }
        chmod 0644 "$key_tmp"
        mv "$key_tmp" /etc/apt/keyrings/artex-docker.asc
      fi
      if [ ! -f /etc/apt/sources.list.d/artex-docker.sources ]; then
        cat >/etc/apt/sources.list.d/artex-docker.sources <<EOF
Types: deb
URIs: https://download.docker.com/linux/$docker_distro
Suites: $docker_codename
Components: stable
Architectures: $(dpkg --print-architecture)
Signed-By: /etc/apt/keyrings/artex-docker.asc
EOF
      fi
      apt-get update -qq || die "could not update Docker's apt repository"
      break
    fi
  done
  info "installing Docker packages: $*"
  apt-get install -y --no-remove --no-install-recommends "$@" \
    || die "could not install Docker packages; resolve any package conflicts and retry"
}

if ! command -v docker >/dev/null || { ! docker info >/dev/null 2>&1 && ! command -v dockerd >/dev/null; }; then
  install_docker_packages docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
fi
command -v docker >/dev/null || die "Docker CLI is still unavailable after installation"
if ! docker info >/dev/null 2>&1; then
  info "starting Docker"
  systemctl start docker || die "could not start Docker; check systemctl status docker"
fi
docker info >/dev/null 2>&1 || die "Docker daemon is not responding"

docker_plugins=()
docker compose version >/dev/null 2>&1 || docker_plugins+=(docker-compose-plugin)
docker buildx version >/dev/null 2>&1 || docker_plugins+=(docker-buildx-plugin)
if [ "${#docker_plugins[@]}" -gt 0 ]; then
  install_docker_packages "${docker_plugins[@]}"
fi
docker compose version >/dev/null 2>&1 || die "Docker Compose plugin is unavailable"
docker buildx version >/dev/null 2>&1 || die "Docker buildx plugin is unavailable"

# gw_priority and DNS isolation require these versions.
engine="$(docker version --format '{{.Server.Version}}')" || die "cannot determine Docker Engine version"
compose="$(docker compose version --short)" || die "cannot determine Docker Compose version"
compose="${compose#v}"
dpkg --compare-versions "$engine" ge 28.0 \
  || die "Docker Engine $engine is too old; upgrade it to 28.0 or later before retrying"
dpkg --compare-versions "$compose" ge 2.33.0 \
  || die "Docker Compose $compose is too old; upgrade it to 2.33.0 or later before retrying"
if ! printf 'add table inet artex_check_%s\nadd chain inet artex_check_%s test { type filter hook forward priority -10 ; }\nadd rule inet artex_check_%s test ct state established accept\nadd table bridge artex_check_%s\nadd chain bridge artex_check_%s test { type filter hook forward priority -10 ; }\nadd rule bridge artex_check_%s test meta ibrname "lo" drop\n' \
    "$$" "$$" "$$" "$$" "$$" "$$" | nft -c -f -; then
  die "kernel nftables/conntrack or bridge support is unavailable, or CAP_NET_ADMIN is missing"
fi
ok "prerequisites installed (Docker $engine, Compose $compose)"

# --------------------------------------------------------------- conntrack io
# Byte/packet accounting is what makes the live view useful. The sysctls only
# exist once nf_conntrack is loaded.
modprobe nf_conntrack 2>/dev/null || true
echo nf_conntrack >/etc/modules-load.d/pentest-cage.conf
cat >/etc/sysctl.d/90-pentest-cage.conf <<'EOF'
net.netfilter.nf_conntrack_acct=1
net.netfilter.nf_conntrack_timestamp=1
EOF
rm -f /etc/modules-load.d/artex-lab.conf /etc/sysctl.d/90-artex-lab.conf
sysctl --system >/dev/null 2>&1 || warn "could not apply sysctl (conntrack counters may stay at 0)"

# ------------------------------------------------------- docker for your user
# Docker access is root-equivalent; on a dedicated playground VM that is the
# same power you already have via sudo, and it makes `docker compose` usable.
if [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != "root" ]; then
  if ! id -nG "$SUDO_USER" | grep -qw docker; then
    usermod -aG docker "$SUDO_USER"
    warn "added $SUDO_USER to the docker group — log out and back in for it to apply"
  fi
fi

# --------------------------------------------------------------------- .env
if [ ! -f "$LAB_DIR/.env" ]; then
  cp "$LAB_DIR/.env.example" "$LAB_DIR/.env"
  pw="$(randstr 28)"
  sed -i "s|^POSTGRES_PASSWORD=.*|POSTGRES_PASSWORD=${pw}|" "$LAB_DIR/.env"
  chmod 600 "$LAB_DIR/.env"
  ok "created .env with a random Postgres password"
else
  ok ".env already present"
fi

# ----------------------------------------------------------- tool selection
ALL_TOOLS="artex cairn strix cyberstrike"
TOOLS=""
has_tool() { case " $TOOLS " in *" $1 "*) return 0 ;; *) return 1 ;; esac; }
add_tool() { has_tool "$1" || TOOLS="${TOOLS:+$TOOLS }$1"; }

current="$(env_value COMPOSE_PROFILES | tr ',' ' ')"
if [ -z "$current" ]; then
  # .env from before tool selection: ARTEX was always on, Cairn when configured
  current="artex"
  if [ -n "$(env_value CAIRN_LLM_BASE_URL)" ] && [ -n "$(env_value CAIRN_LLM_MODEL)" ]; then
    current="artex cairn"
  fi
fi

if [ "$MODE" = "no-up" ]; then
  # --no-up installs the cage alone: whatever .env already enables is reported as
  # "not installed", and COMPOSE_PROFILES is left untouched.
  section "Cage only (--no-up)"
  for t in $ALL_TOOLS; do
    case " $current " in
      *" $t "*) info "$t stays enabled in $LAB_DIR/.env, but was not installed." ;;
    esac
  done
  info "no tool prompts, model provider prompts, or repository prompts under --no-up"
elif [ -n "$TOOLS_ARG" ]; then
  for t in $TOOLS_ARG; do
    case " $ALL_TOOLS " in *" $t "*) add_tool "$t" ;; *) die "unknown tool: $t (available: $ALL_TOOLS)" ;; esac
  done
  for t in $current; do add_tool "$t"; done
elif [ -t 0 ]; then
  for t in $ALL_TOOLS; do
    default=n
    case " $current " in *" $t "*) default=y ;; esac
    if ask_yes_no "Set up $t? [$([ "$default" = y ] && echo Y/n || echo y/N)]" "$default"; then add_tool "$t"; fi
  done
else
  for t in $current; do add_tool "$t"; done
fi
SELECTED=""
if [ "$MODE" != "no-up" ]; then
  [ -n "$TOOLS" ] || die "no tool selected (use --artex, --cairn, --strix and/or --cyberstrike)"
  # canonical order, comma separated, as Compose expects
  for t in $ALL_TOOLS; do has_tool "$t" && SELECTED="${SELECTED:+$SELECTED,}$t"; done
  set_env_var COMPOSE_PROFILES "$SELECTED"
  ok "tools: ${SELECTED//,/, } (each on its own network)"
fi

# ------------------------------------------------------------------- ARTEX src
# ARTEX, like Cairn, is built straight from a git URL (optionally with #branch);
# the choice lives in .env as ARTEX_REPO and an empty value means the upstream
# default. Nothing is cloned here: Docker builds from the git context.
if has_tool artex && [ -t 0 ]; then
  section "ARTEX: source repository"
  cur_repo="$(env_value ARTEX_REPO)"
  read -r -p "ARTEX repository URL, optionally with #branch [${cur_repo:-$ARTEX_REPO}]: " repo \
    || die "could not read ARTEX repository"
  if [ -n "$repo" ]; then
    [[ "$repo" =~ ^(https?|git|ssh)://[^[:space:]]+$ || "$repo" =~ ^git@[^[:space:]]+$ ]] \
      || die "invalid ARTEX repository URL: $repo"
    set_env_var ARTEX_REPO "$repo"
  fi
fi
if has_tool artex; then
  artex_src="$(env_value ARTEX_REPO)"
  info "ARTEX source: ${artex_src:-$ARTEX_REPO}"
fi

# ------------------------------------------------------------------ Cairn src
# Cairn is built straight from a git URL (optionally with #branch); the choice
# lives in .env as CAIRN_REPO and an empty value means the upstream default.
CAIRN_REPO_DEFAULT="https://github.com/oritera/Cairn.git#main"
if has_tool cairn && [ -t 0 ]; then
  section "Cairn: source repository"
  cur_repo="$(env_value CAIRN_REPO)"
  read -r -p "Cairn repository URL, optionally with #branch [${cur_repo:-$CAIRN_REPO_DEFAULT}]: " repo \
    || die "could not read Cairn repository"
  if [ -n "$repo" ]; then
    [[ "$repo" =~ ^(https?|git|ssh)://[^[:space:]]+$ || "$repo" =~ ^git@[^[:space:]]+$ ]] \
      || die "invalid Cairn repository URL: $repo"
    set_env_var CAIRN_REPO "$repo"
  fi
fi
if has_tool cairn; then
  cairn_src="$(env_value CAIRN_REPO)"
  info "Cairn source: ${cairn_src:-$CAIRN_REPO_DEFAULT}"
fi

# -------------------------------------------------------------- CyberStrike src
# CyberStrike is built from either the published npm package (default; "latest"
# or a fixed version) or a git repository. The choice lives in .env as
# CYBERSTRIKE_SOURCE (npm|repo), CYBERSTRIKE_VERSION and CYBERSTRIKE_REPO.
CYBERSTRIKE_NPM_PACKAGE="@cyberstrike-io/cyberstrike"
CYBERSTRIKE_REPO_DEFAULT="https://github.com/CyberStrikeus/CyberStrike.git"
if has_tool cyberstrike && [ -t 0 ]; then
  section "CyberStrike: source and version"
  cur_source="$(env_value CYBERSTRIKE_SOURCE)"
  src_default="${cur_source:-npm}"
  if ask_yes_no "Build CyberStrike from a git repository instead of the npm package ($CYBERSTRIKE_NPM_PACKAGE)? [$([ "$src_default" = repo ] && echo Y/n || echo y/N)]" "$([ "$src_default" = repo ] && echo y || echo n)"; then
    cur_repo="$(env_value CYBERSTRIKE_REPO)"
    read -r -p "CyberStrike repository URL, optionally with #branch [${cur_repo:-$CYBERSTRIKE_REPO_DEFAULT}]: " repo \
      || die "could not read CyberStrike repository"
    repo="${repo:-${cur_repo:-$CYBERSTRIKE_REPO_DEFAULT}}"
    [[ "$repo" =~ ^(https?|git|ssh)://[^[:space:]]+$ || "$repo" =~ ^git@[^[:space:]]+$ ]] \
      || die "invalid CyberStrike repository URL: $repo"
    set_env_var CYBERSTRIKE_SOURCE repo
    set_env_var CYBERSTRIKE_REPO "$repo"
  else
    cur_ver="$(env_value CYBERSTRIKE_VERSION)"
    ver_default="${cur_ver:-latest}"
    if ask_yes_no "Install the latest version? Answer no to pin a fixed version [$([ "$ver_default" = latest ] && echo Y/n || echo y/N)]" "$([ "$ver_default" = latest ] && echo y || echo n)"; then
      version="latest"
    else
      read -r -p "CyberStrike version to pin (e.g. 2.0.0)${cur_ver:+ [$cur_ver]}: " version \
        || die "could not read CyberStrike version"
      version="${version:-$cur_ver}"
      [ -n "$version" ] && [ "$version" != "latest" ] \
        || die "enter a specific CyberStrike version (e.g. 2.0.0) or choose latest"
      [[ "$version" =~ ^[A-Za-z0-9][A-Za-z0-9.+_-]*$ ]] \
        || die "invalid CyberStrike version: $version"
    fi
    set_env_var CYBERSTRIKE_SOURCE npm
    set_env_var CYBERSTRIKE_VERSION "$version"
  fi
fi
if has_tool cyberstrike; then
  cs_source="$(env_value CYBERSTRIKE_SOURCE)"; cs_source="${cs_source:-npm}"
  if [ "$cs_source" = repo ]; then
    cs_repo="$(env_value CYBERSTRIKE_REPO)"
    info "CyberStrike source: repo ${cs_repo:-$CYBERSTRIKE_REPO_DEFAULT}"
  else
    cs_ver="$(env_value CYBERSTRIKE_VERSION)"
    info "CyberStrike source: npm $CYBERSTRIKE_NPM_PACKAGE@${cs_ver:-latest}"
  fi
fi

configure_artex_model() {
  if [ -t 0 ]; then
    local cur prompt
    section "ARTEX: model provider (LLM server)"
    cur="$(env_value ARTEX_LLM_BASE_URL)"
    prompt="Set an OpenAI-compatible model provider for ARTEX now? [y/N] "
    [ -z "$cur" ] || prompt="ARTEX uses the model provider $cur (model: $(env_value ARTEX_LLM_MODEL)). Change the provider? [y/N] "
    while true; do
      read -r -p "$prompt" answer || answer=""
      case "$answer" in
        y|Y|yes|YES)
          while true; do
            if ! read -r -p "ARTEX model provider hostname:port or URL (e.g. http://192.168.1.10:1234/v1): " endpoint; then
              warn "no endpoint entered; configure the model later in the ARTEX UI"
              break
            fi
            if normalized="$(normalize_model_endpoint "$endpoint")"; then
              model_url="${normalized%%$'\n'*}"
              model_hostport="${normalized#*$'\n'}"
              read -r -p "Model id as reported by the server (Enter to choose in the ARTEX UI): " artex_model || artex_model=""
              read -r -p "API key, if the server needs one (Enter to keep the current value): " artex_key || artex_key=""
              set_env_var ARTEX_LLM_PROVIDER openai
              set_env_var ARTEX_LLM_BASE_URL "$model_url"
              set_env_var ARTEX_LLM_PRIVATE_ENDPOINTS "$model_hostport"
              [ -z "$artex_model" ] || set_env_var ARTEX_LLM_MODEL "$artex_model"
              [ -z "$artex_key" ] || set_env_var OPENAI_API_KEY "$artex_key"
              ok "configured ARTEX for $model_url; approve its destination in the egress console"
              break
            fi
          done
          break ;;
        ""|n|N|no|NO) info "ARTEX model settings unchanged"; break ;;
        *) warn "please answer yes or no" ;;
      esac
    done
  elif [ -z "$(env_value ARTEX_LLM_BASE_URL)" ]; then
    warn "no interactive terminal; configure the model in .env or the ARTEX UI"
  fi
}

configure_cairn_model() {
  if [ -t 0 ]; then
    local cur prompt dflt=y
    section "Cairn: model provider (LLM server)"
    cur="$(env_value CAIRN_LLM_BASE_URL)"
    prompt="Set the model provider for Cairn now? [Y/n] "
    if [ -n "$cur" ] && [ -n "$(env_value CAIRN_LLM_MODEL)" ]; then
      dflt=n
      prompt="Cairn uses the model provider $cur (model: $(env_value CAIRN_LLM_MODEL)). Change the provider? [y/N] "
    fi
    while true; do
      read -r -p "$prompt" answer || answer=""
      [ -n "$answer" ] || answer="$dflt"
      case "$answer" in
        y|Y|yes|YES)
          while true; do
            if ! read -r -p "Cairn model provider hostname:port or URL (e.g. http://192.168.1.10:1234/v1): " endpoint; then
              warn "no endpoint entered; set CAIRN_LLM_* in .env later"
              break
            fi
            if normalized="$(normalize_model_endpoint "$endpoint")"; then
              cairn_url="${normalized%%$'\n'*}"
              read -r -p "Model id as reported by the server: " cairn_model || cairn_model=""
              if [ -z "$cairn_model" ]; then
                warn "no model id entered; set CAIRN_LLM_BASE_URL and CAIRN_LLM_MODEL in .env later"
                break
              fi
              read -r -p "API key, if the server needs one (Enter for none): " cairn_key || cairn_key=""
              set_env_var CAIRN_LLM_BASE_URL "$cairn_url"
              set_env_var CAIRN_LLM_MODEL "$cairn_model"
              [ -z "$cairn_key" ] || set_env_var CAIRN_LLM_API_KEY "$cairn_key"
              ok "configured Cairn for $cairn_url; approve its destination in the egress console"
              break
            fi
          done
          break ;;
        n|N|no|NO) info "set CAIRN_LLM_BASE_URL and CAIRN_LLM_MODEL in .env before starting Cairn"; break ;;
        *) warn "please answer yes or no" ;;
      esac
    done
  else
    warn "no interactive terminal; set CAIRN_LLM_BASE_URL and CAIRN_LLM_MODEL in .env"
  fi
}

configure_strix_model() {
  if [ -t 0 ]; then
    local cur prompt dflt=y
    section "Strix: model provider (LLM server)"
    cur="$(env_value STRIX_LLM_API_BASE)"
    prompt="Set the model provider for Strix now? [Y/n] "
    if [ -n "$cur" ] && [ -n "$(env_value STRIX_LLM)" ]; then
      dflt=n
      prompt="Strix uses the model provider $cur (model: $(env_value STRIX_LLM)). Change the provider? [y/N] "
    fi
    while true; do
      read -r -p "$prompt" answer || answer=""
      [ -n "$answer" ] || answer="$dflt"
      case "$answer" in
        y|Y|yes|YES)
          while true; do
            if ! read -r -p "Strix model provider hostname:port or URL (e.g. http://192.168.1.10:1234/v1): " endpoint; then
              warn "no endpoint entered; set STRIX_* in .env later"
              break
            fi
            if normalized="$(normalize_model_endpoint "$endpoint")"; then
              strix_url="${normalized%%$'\n'*}"
              read -r -p "Model id as reported by the server: " strix_model || strix_model=""
              if [ -z "$strix_model" ]; then
                warn "no model id entered; set STRIX_LLM in .env later"
                break
              fi
              read -r -p "API key, if the server needs one (Enter for none): " strix_key || strix_key=""
              set_env_var STRIX_LLM "openai/$strix_model"
              set_env_var STRIX_LLM_API_BASE "$strix_url"
              set_env_var STRIX_LLM_API_KEY "${strix_key:-lm-studio}"
              ok "configured Strix for $strix_url; approve its destination in the egress console"
              break
            fi
          done
          break ;;
        n|N|no|NO) info "Strix model settings unchanged"; break ;;
        *) warn "please answer yes or no" ;;
      esac
    done
  else
    warn "no interactive terminal; set STRIX_LLM, STRIX_LLM_API_BASE and STRIX_LLM_API_KEY in .env"
  fi
}

configure_cyberstrike_model() {
  if [ -t 0 ]; then
    local cur prompt dflt=y
    section "CyberStrike: model provider (LLM server)"
    cur="$(env_value CYBERSTRIKE_LLM_BASE_URL)"
    prompt="Set the model provider for CyberStrike now? [Y/n] "
    if [ -n "$cur" ] && [ -n "$(env_value CYBERSTRIKE_LLM_MODEL)" ]; then
      dflt=n
      prompt="CyberStrike uses the model provider $cur (model: $(env_value CYBERSTRIKE_LLM_MODEL)). Change the provider? [y/N] "
    fi
    while true; do
      read -r -p "$prompt" answer || answer=""
      [ -n "$answer" ] || answer="$dflt"
      case "$answer" in
        y|Y|yes|YES)
          while true; do
            if ! read -r -p "CyberStrike model provider hostname:port or URL (e.g. http://192.168.1.10:1234/v1): " endpoint; then
              warn "no endpoint entered; set CYBERSTRIKE_LLM_* in .env later"
              break
            fi
            if normalized="$(normalize_model_endpoint "$endpoint")"; then
              cs_url="${normalized%%$'\n'*}"
              read -r -p "Model id as reported by the server: " cs_model || cs_model=""
              if [ -z "$cs_model" ]; then
                warn "no model id entered; set CYBERSTRIKE_LLM_BASE_URL and CYBERSTRIKE_LLM_MODEL in .env later"
                break
              fi
              read -r -p "API key, if the server needs one (Enter for none): " cs_key || cs_key=""
              set_env_var CYBERSTRIKE_LLM_BASE_URL "$cs_url"
              set_env_var CYBERSTRIKE_LLM_MODEL "$cs_model"
              [ -z "$cs_key" ] || set_env_var CYBERSTRIKE_LLM_API_KEY "$cs_key"
              ok "configured CyberStrike for $cs_url; approve its destination in the egress console"
              break
            fi
          done
          break ;;
        n|N|no|NO) info "set CYBERSTRIKE_LLM_BASE_URL and CYBERSTRIKE_LLM_MODEL in .env before starting CyberStrike"; break ;;
        *) warn "please answer yes or no" ;;
      esac
    done
  else
    warn "no interactive terminal; set CYBERSTRIKE_LLM_BASE_URL and CYBERSTRIKE_LLM_MODEL in .env"
  fi
  # The web server (GUI) refuses to run without a password; the TUI attaches to
  # the same server. Generate one once if unset so a fresh install just works.
  if [ -z "$(env_value CYBERSTRIKE_SERVER_PASSWORD)" ]; then
    set_env_var CYBERSTRIKE_SERVER_PASSWORD "$(randstr 32)"
    ok "generated a CyberStrike web password (CYBERSTRIKE_SERVER_PASSWORD in .env; user: cyberstrike)"
  fi
}

if [ "$MODE" = "no-up" ]; then
  : # cage only: no source checkouts, no model provider prompts
else
if has_tool artex; then configure_artex_model; fi
if has_tool cairn; then configure_cairn_model; fi
if has_tool strix; then configure_strix_model; fi
if has_tool cyberstrike; then configure_cyberstrike_model; fi
if has_tool cairn && { [ -z "$(env_value CAIRN_LLM_BASE_URL)" ] || [ -z "$(env_value CAIRN_LLM_MODEL)" ]; }; then
  die "Cairn needs CAIRN_LLM_BASE_URL and CAIRN_LLM_MODEL in $LAB_DIR/.env (or rerun without --cairn)"
fi
if has_tool strix && { [ -z "$(env_value STRIX_LLM)" ] || [ -z "$(env_value STRIX_LLM_API_BASE)" ]; }; then
  die "Strix needs STRIX_LLM and STRIX_LLM_API_BASE in $LAB_DIR/.env (or rerun without --strix)"
fi
if has_tool cyberstrike && { [ -z "$(env_value CYBERSTRIKE_LLM_BASE_URL)" ] || [ -z "$(env_value CYBERSTRIKE_LLM_MODEL)" ]; }; then
  die "CyberStrike needs CYBERSTRIKE_LLM_BASE_URL and CYBERSTRIKE_LLM_MODEL in $LAB_DIR/.env (or rerun without --cyberstrike)"
fi
fi

mkdir -p "$LAB_DIR/data" "$LAB_DIR/keys"
chmod 700 "$LAB_DIR/keys"
if has_tool cairn; then
  mkdir -p "$LAB_DIR/data-cairn"
  chown 1000:1000 "$LAB_DIR/data-cairn"   # uid of the "node" user in the Cairn image
fi
if has_tool strix; then
  mkdir -p "$LAB_DIR/data-strix"
fi
if has_tool cyberstrike; then
  mkdir -p "$LAB_DIR/data-cyberstrike"
  chown 1000:1000 "$LAB_DIR/data-cyberstrike"   # uid of the "node" user in the CyberStrike image
fi

migrate_legacy_install() {
  # Older releases used the "artex-lab" / "artex-egress" names. Move state across
  # and remove the old daemon, firewall table and compose project.
  local old_unit=0 v name
  [ -f /etc/systemd/system/artex-egressd.service ] && old_unit=1
  if [ "$old_unit" = 0 ] && [ ! -d /etc/artex-lab ] && [ ! -d /var/lib/artex-egress ] \
     && [ -z "$(docker volume ls -q --filter label=com.docker.compose.project=artex-lab 2>/dev/null)" ]; then
    return 0
  fi
  info "migrating a previous install to the new names (pentest-cage / cage-egressd)"

  systemctl disable --now artex-egressd.service 2>/dev/null || true
  /usr/bin/python3 /opt/artex-egress/egressd.py --teardown 2>/dev/null || true
  nft delete table inet artex_egress 2>/dev/null || true
  nft delete table bridge artex_egress 2>/dev/null || true
  rm -f /etc/systemd/system/artex-egressd.service
  rm -rf /opt/artex-egress
  systemctl daemon-reload

  if [ -d /etc/artex-lab ] && [ ! -d /etc/pentest-cage ]; then
    mv /etc/artex-lab /etc/pentest-cage
    sed -i -e 's|/etc/artex-lab/|/etc/pentest-cage/|g' \
           -e 's|/var/lib/artex-egress/|/var/lib/cage-egress/|g' \
           -e 's|"artex_egress"|"cage_egress"|g' /etc/pentest-cage/egress.json
  fi
  if [ -d /var/lib/artex-egress ] && [ ! -d /var/lib/cage-egress ]; then
    mv /var/lib/artex-egress /var/lib/cage-egress
  fi

  if [ -n "$(docker ps -aq --filter label=com.docker.compose.project=artex-lab 2>/dev/null)" ] \
     || [ -n "$(docker network ls -q --filter label=com.docker.compose.project=artex-lab 2>/dev/null)" ]; then
    info "stopping the old compose project (artex-lab)"
    ( cd "$LAB_DIR" && COMPOSE_PROFILES="artex,cairn,strix,cyberstrike" docker compose -p artex-lab down --remove-orphans ) \
      || warn "could not fully stop the old compose project"
  fi

  for v in $(docker volume ls -q --filter label=com.docker.compose.project=artex-lab 2>/dev/null); do
    name="${v#artex-lab_}"
    if docker volume inspect "pentest-cage_$name" >/dev/null 2>&1; then
      warn "volume pentest-cage_$name already exists; leaving $v in place"
      continue
    fi
    info "copying volume $v -> pentest-cage_$name"
    docker volume create \
        --label com.docker.compose.project=pentest-cage \
        --label "com.docker.compose.volume=$name" "pentest-cage_$name" >/dev/null
    if docker run --rm -v "$v:/from:ro" -v "pentest-cage_$name:/to" alpine sh -c 'cp -a /from/. /to/'; then
      docker volume rm "$v" >/dev/null || true
    else
      warn "copy of $v failed; the old volume was kept"
    fi
  done
  ok "migration done"
}
migrate_legacy_install

# ------------------------------------------------------------------- daemon
info "installing the egress daemon"
install -d -m 0755 /etc/pentest-cage /var/lib/cage-egress /opt/cage-egress /opt/cage-egress/static
install -m 0755 "$LAB_DIR/egress/egressd.py" /opt/cage-egress/egressd.py
rm -f /opt/cage-egress/static/*
install -m 0644 "$LAB_DIR"/egress/static/* /opt/cage-egress/static/

if [ ! -f /etc/pentest-cage/egress.json ]; then
  install -m 0640 "$LAB_DIR/egress/config.example.json" /etc/pentest-cage/egress.json
  ok "wrote /etc/pentest-cage/egress.json"
else
  # Existing config is preserved, but make sure tools added in newer releases
  # (each has a fixed subnet/bridge) are present so they get a console badge and
  # their own firewall rules. Only adds missing keys; never edits existing ones.
  added_tools="$(python3 - /etc/pentest-cage/egress.json "$LAB_DIR/egress/config.example.json" <<'PY'
import json, sys
live_path, example_path = sys.argv[1:3]
with open(live_path, encoding="utf-8") as fh:
    live = json.load(fh)
with open(example_path, encoding="utf-8") as fh:
    example = json.load(fh)
tools = live.setdefault("tools", {})
added = [name for name in example.get("tools", {}) if name not in tools]
for name in added:
    tools[name] = example["tools"][name]
if added:
    with open(live_path, "w", encoding="utf-8") as fh:
        json.dump(live, fh, indent=2)
        fh.write("\n")
    print(" ".join(added))
PY
)"
  [ -z "$added_tools" ] || ok "added tool networks to /etc/pentest-cage/egress.json: $added_tools"
fi

if [ ! -s /etc/pentest-cage/ui-token ]; then
  randstr 32 >/etc/pentest-cage/ui-token
fi
chmod 600 /etc/pentest-cage/ui-token

# Fail early on a ruleset the kernel will not accept.
if ! /usr/bin/python3 /opt/cage-egress/egressd.py \
      --config /etc/pentest-cage/egress.json --print-ruleset >/dev/null; then
  die "could not render the nftables ruleset"
fi

install -m 0644 "$LAB_DIR/egress/cage-egressd.service" /etc/systemd/system/cage-egressd.service
systemctl daemon-reload
systemctl enable cage-egressd.service >/dev/null 2>&1 || warn "could not enable cage-egressd.service at boot"
systemctl restart cage-egressd.service || true

sleep 1
DAEMON_OK=0
if systemctl is-active --quiet cage-egressd.service; then
  DAEMON_OK=1
  ok "egress daemon is running"
else
  warn "egress daemon failed to start:"
  journalctl -u cage-egressd -n 25 --no-pager || true
fi

# ------------------------------------------------------------------- ARTEX up
# ARTEX prints a one-time setup token to stderr on start while no admin
# password exists. A second log line also mentions "setup token" but does not
# contain it, so match the exact line, and wait: it appears only after the
# container has started and reached the database.
SETUP_TOKEN=""
ARTEX_STATE="not started (--no-up)"
INSTALL_FAILED=0

find_setup_token() {
  ( cd "$LAB_DIR" && docker compose logs --no-log-prefix artex 2>/dev/null ) \
    | grep -oE 'Setup token for the /setup page: [0-9a-f]+' | tail -n 1 | awk '{print $NF}' || true
}

if [ "$DAEMON_OK" != 1 ]; then
  INSTALL_FAILED=1
  if [ "$MODE" = "up" ]; then
    ARTEX_STATE="not started: egress daemon is not running"
  fi
elif [ "$MODE" = "up" ]; then
  info "building and starting: ${SELECTED//,/, } (the first build takes several minutes)"
  if ( cd "$LAB_DIR" && COMPOSE_PROFILES="$SELECTED" docker compose up -d --build ); then
    if has_tool artex; then
    info "waiting up to ${TOKEN_WAIT}s for ARTEX to print its setup token"
    ARTEX_STATE="started, but no setup token seen within ${TOKEN_WAIT}s"
    deadline=$(( $(date +%s) + TOKEN_WAIT ))
    while [ "$(date +%s)" -lt "$deadline" ]; do
      status="$(curl -fsS -m 3 "$ARTEX_URL/api/auth/status" 2>/dev/null || true)"
      case "$status" in
        *'"initialized":true'*)
          ARTEX_STATE="already set up (admin password exists) — log in at $ARTEX_URL"
          break ;;
      esac
      SETUP_TOKEN="$(find_setup_token)"
      if [ -n "$SETUP_TOKEN" ]; then
        ARTEX_STATE="running, waiting for first-run setup"
        break
      fi
      sleep 3
    done
    fi
  else
    ARTEX_STATE="docker compose up failed — see the output above"
    INSTALL_FAILED=1
    warn "$ARTEX_STATE"
  fi
fi

# ------------------------------------------------------------------- summary
tool_nets="$(python3 -c "import json;c=json.load(open('/etc/pentest-cage/egress.json'));print(', '.join(k+' '+v['subnet'] for k,v in c['tools'].items()))" 2>/dev/null || echo "artex 172.30.10.0/24, cairn 172.30.30.0/24")"
tools_display="${SELECTED//,/, }"
[ -n "$tools_display" ] || tools_display="none — cage only (--no-up)"

cat <<EOF

  ──────────────────────────────────────────────────────────────────────
  PentestAI-Cage installation summary.

    egress daemon  $([ "$DAEMON_OK" = 1 ] && echo running || echo "NOT running — journalctl -u cage-egressd")
    console        http://127.0.0.1:9099      (from the VM's desktop browser)
    console token  /etc/pentest-cage/ui-token    (only needed for non-loopback access)
    tools          $tools_display
    networks       $tool_nets
EOF
has_tool artex && cat <<EOF
    ARTEX UI       $ARTEX_URL
    ARTEX state    $ARTEX_STATE
EOF
has_tool cairn && cat <<EOF
    Cairn UI       http://127.0.0.1:8000
EOF
has_tool strix && cat <<EOF
    Strix          docker compose exec strix strix --target <url> -n
EOF
cs_user="$(env_value CYBERSTRIKE_SERVER_USERNAME)"; cs_user="${cs_user:-cyberstrike}"
has_tool cyberstrike && cat <<EOF
    CyberStrike    GUI http://127.0.0.1:4096  (user: $cs_user; password in .env)
                   TUI docker compose exec -it cyberstrike cyberstrike attach http://127.0.0.1:4096
EOF
cat <<EOF
    state          /var/lib/cage-egress/state.json
    audit log      /var/lib/cage-egress/events.jsonl
EOF

if has_tool artex && [ -n "$SETUP_TOKEN" ]; then
  cat <<EOF

    ARTEX setup token (one-time, for $ARTEX_URL/setup):

        $SETUP_TOKEN

    It changes every time the container restarts until a password is set.
EOF
elif has_tool artex && [ "$MODE" = "up" ] && [ "$INSTALL_FAILED" = 0 ]; then
  cat <<EOF

    Setup token not captured yet. Once ARTEX is up, get it with:
        cd "$LAB_DIR" && docker compose logs artex | grep -o 'Setup token for the /setup page: .*'
EOF
fi

echo
echo "  Next:"
n=1
if [ "$MODE" = "no-up" ]; then
  cat <<EOF
    $n. Re-run without --no-up to select, configure and start the tools:
         cd "$LAB_DIR" && sudo ./install.sh
EOF
  n=$((n+1))
fi
if has_tool artex; then
  echo "    $n. Open $ARTEX_URL/setup, enter the setup token, choose a password,"
  echo "       then configure the model and credentials in the ARTEX UI."
  n=$((n+1))
fi
if has_tool cairn; then
  echo "    $n. Open http://127.0.0.1:8000 and create a Cairn project."
  n=$((n+1))
fi
if has_tool strix; then
  echo "    $n. Approve ghcr.io:443 in the console (Strix pulls its sandbox image there), then run:"
  echo "         cd \"$LAB_DIR\" && docker compose exec strix strix --target <url> -n"
  n=$((n+1))
fi
if has_tool cyberstrike; then
  echo "    $n. Open the CyberStrike GUI at http://127.0.0.1:4096 (user: $cs_user; password in .env),"
  echo "       or attach a TUI to the same server with:"
  echo "         cd \"$LAB_DIR\" && docker compose exec -it cyberstrike cyberstrike attach http://127.0.0.1:4096"
  n=$((n+1))
fi
if [ "$MODE" != "no-up" ]; then
  echo "    $n. Open http://127.0.0.1:9099 and approve each tool's model endpoint when it"
  echo "       shows up as pending (the cage starts fully closed). Requests are labelled"
  echo "       with the tool that made them."
  n=$((n+1))
  echo "    $n. cd \"$LAB_DIR\" && ./verify-isolation.sh"
fi
if [ "$MODE" = "no-up" ]; then
  cat <<EOF

    The cage is installed; no AI tool was set up or started.
    Compliance profile and firewall are live, the console is in the summary above.
    Re-run without --no-up to select and configure the tools:
        cd "$LAB_DIR" && sudo ./install.sh
EOF
fi
echo "  ──────────────────────────────────────────────────────────────────────"
echo
exit "$INSTALL_FAILED"
