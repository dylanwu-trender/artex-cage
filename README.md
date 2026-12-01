# AI-Pentest Cage

AI-Pentest Cage is a Linux tool that runs AI pentest agents (ARTEX, Cairn) behind
a configurable network boundary. Every tool runs on its own subnet and is isolated
from the others. It uses Docker, nftables and conntrack to control outbound
traffic and provides a browser console for observing and approving destinations,
labelled by the tool that made each request.
A dedicated machine or VM is recommended.

Use these tools only against systems you own or are explicitly authorized to test.

> **Reboot warning:** Docker can restart containers before the cage restores its
> firewall rules. Reboot startup is not currently a fail-closed boundary.

## Contents

- [How it works](#how-it-works)
- [Requirements](#requirements)
- [Installation](#installation)
  - [Installer options](#installer-options)
  - [First-time setup](#first-time-setup)
  - [Project files](#project-files)
- [Egress console](#egress-console)
- [Model servers and DNS](#model-servers-and-dns)
- [Lab targets](#lab-targets)
- [Cairn](#cairn)
- [Strix](#strix)
- [Adding another tool](#adding-another-tool)
- [Operations](#operations)
- [Security limitations](#security-limitations)

## How it works

The supplied Compose configuration creates two Docker networks:

- **Egress (`artex0`, `172.30.10.0/24`):** ARTEX and PostgreSQL. Forwarded
  traffic from this subnet is denied by default, except for the lab network and
  approved destinations.
- **Lab (`lab0`, `172.30.20.0/24`):** an internal network for ARTEX and optional
  targets. ARTEX can reach lab targets without an egress approval.

The egress daemon applies the firewall rules and serves the console on
`127.0.0.1:9099`. ARTEX's UI is on `127.0.0.1:8787`. Both bind to the Linux
host's loopback interface.

## Requirements

- A Linux host running **Debian 12+ or Ubuntu 22.04+**, systemd, and a kernel
  with nftables, bridge-family nftables and conntrack support. The installer
  uses `apt`; other distributions are not supported by it.
- Root or `sudo`; Docker Engine **28.0+**, Compose **2.33+** and buildx. The
  installer installs missing components and starts Docker, but does not remove
  conflicting packages or automatically upgrade an older installation.
- Internet access for apt, the ARTEX checkout and image builds; available subnets
  `172.30.10.0/24` and `172.30.20.0/24`; free loopback ports 8787, 8788 and
  9099. The installer also installs nftables, conntrack, git, curl, Python 3,
  ca-certificates, kmod and procps if missing.
- Approximately 4 CPUs, 8 GB RAM and 20 GB disk space; a reachable model
  provider; and a browser on the Linux host or a secure tunnel to it.

Docker must run on the same Linux kernel as the cage; Docker Desktop is not the
intended deployment. Installing Docker may add its
[official apt repository](https://docs.docker.com/engine/install/).

## Installation

From the checked-out project directory:

```bash
sudo ./install.sh
```

The installer prepares the cage, clones ARTEX, builds and starts the containers,
and prints a summary and the first-run setup token when available. When cloning
ARTEX, it asks for the repository URL; press Enter to use the default
`https://github.com/BaaRai/ARTEX.git`. Non-interactive installs use the default,
and existing ARTEX checkouts are left unchanged. This also applies to `--no-up`.

The installer can also prompt for an OpenAI-compatible model server; answering no
leaves model setup for later. Non-interactive installs skip the model prompt.
Existing `.env` files are preserved.

### Installer options

| Command | Effect |
| --- | --- |
| `sudo ./install.sh` or `sudo ./install.sh --up` | Install prerequisites and the cage, then build and start the selected tools. Interactive runs ask which tools; non-interactive runs use `COMPOSE_PROFILES` in `.env` (ARTEX by default). |
| `sudo ./install.sh --artex --cairn` (or `--tools artex,cairn`) | Select tools. Added to those already enabled; the choice is saved as `COMPOSE_PROFILES` in `.env`. |
| `sudo ./install.sh --no-up` | Install prerequisites and the cage without building or starting anything. |
| `sudo ./install.sh --allow-model [HOST:PORT]` | Authorize a private model-list endpoint and recreate ARTEX; prompts if omitted. The egress daemon must be running. |
| `sudo ./install.sh --uninstall` | Remove the daemon, state and event log, and attempt to remove firewall tables. Configuration, containers and volumes remain. |
| `./install.sh --help` | Show the options. |

**Before uninstalling, run `docker compose down`.** Uninstalling removes the
cage but does not stop the containers. It keeps `/etc/pentest-cage` and the project
directory, but removes `/var/lib/cage-egress`.

### First-time setup

1. Open **http://127.0.0.1:8787/setup** and enter the setup token from the
   installer summary. Choose an ARTEX password.
2. Configure a model and credentials in ARTEX. Approve its destination in the
   egress console when it appears; see [Model servers and DNS](#model-servers-and-dns).
3. Run `./verify-isolation.sh` from the project directory. It checks selected
   connectivity assumptions; it does not verify every possible traffic path,
   DNS isolation or the kill switch.

Until a password is set, ARTEX generates a new token on each container start.
If the installer did not capture it, check the latest startup log:

```bash
docker compose logs artex | grep -o 'Setup token for the /setup page: .*' | tail -n 1
```

If accessing the host remotely, use a secure tunnel to its loopback ports rather
than exposing the console publicly. Local access to the console can control
egress.

### Project files

- [.env.example](.env.example) shows configuration examples. The installer
  copies it to `.env` on first install; edit `.env` to set your own values.
- [docker-compose.yml](docker-compose.yml) defines the containers, networks,
  DNS settings and mounts. The installer uses it automatically; edit it to add
  lab targets or adjust container settings.
- [egress/config.example.json](egress/config.example.json) supplies the initial
  egress daemon settings. The installer copies it to   `/etc/pentest-cage/egress.json`
  only if that file does not exist. To change an existing installation, edit
    that file and restart the daemon with `sudo systemctl restart cage-egressd`.
  Network subnets and bridge names must match the Compose configuration.
- [tests/test_install.py](tests/test_install.py) contains installer regression
  tests. It is not needed to run the cage, but is useful when changing the
  installer. Run it with `python3 -m unittest discover -s tests -p test_install.py`;
  these tests do not replace Linux firewall or Docker integration testing.

## Egress console

![ARTEX egress console showing pending DNS approval, live connections, a model rule and the event log](Images/webinterface.png)

The example shows a DNS request awaiting approval and an allowed model
destination. The addresses shown are examples, not required configuration.

- **Pending approvals:** observed denied destinations. Allow permanently, for
  one hour or ten minutes; block explicitly; or dismiss an entry.
- **Live connections:** tracked connections and counters; `×` deletes a
  conntrack entry.
- **Rules:** add or remove IP/protocol rules. TCP and UDP rules include a
  destination port; ICMP rules use an IP address.
- **Event log:** observed decisions, including blocked container-to-host
  attempts. Kernel logging is rate-limited, so this is not a complete packet
  capture.

Removing or expiring an allow rule, or adding a block, rechecks outbound packets
against the rules and attempts to flush matching conntrack entries.

The **kill switch** places drops ahead of established-connection rules, covering
the cage and lab networks, and attempts to flush their conntrack entries and
pause their containers. Releasing it resumes containers it paused. Pausing can
be disabled with `killswitch_pause` in `/etc/pentest-cage/egress.json`; see the DNS
and reboot limitations below.

## Model servers and DNS

ARTEX's model-list API requires an explicit allowlist entry for private
endpoints. If the UI says `endpoint URL host is not allowed`, run:

```bash
sudo ./install.sh --allow-model 192.168.1.10:1234  # replace with your host and port
```

An HTTP(S) URL also works. This adds the exact host and port to
`ARTEX_LLM_PRIVATE_ENDPOINTS` in `.env`, preserving existing entries, and
recreates ARTEX. It does not create an egress rule: enter the matching URL in
ARTEX (for example, `http://192.168.1.10:1234/v1` for an OpenAI-compatible
server) and separately approve the destination in the console.

The Compose services use `1.1.1.1` as their explicit DNS upstream. External
queries remain blocked until that destination is approved (UDP port 53, and TCP
port 53 if needed). Approval sends DNS queries to Cloudflare; change the `dns`
entries in [docker-compose.yml](docker-compose.yml) to use another resolver.
Docker's embedded resolver continues to resolve container names.

Any additional container attached to the cage networks must also have an
explicit DNS setting. The kill switch reports an error if its point-in-time
inspection finds a running container without one or cannot inspect Docker.
Containers added later with unsafe DNS settings can bypass that check.

## Lab targets

Add authorized targets to the internal `lab` network in
[docker-compose.yml](docker-compose.yml), for example:

```yaml
  juice-shop:
    image: bkimminich/juice-shop
    dns: [1.1.1.1]
    networks: [lab]
    cap_drop: [ALL]
    pids_limit: 512
```

Start it with `docker compose up -d juice-shop`. The lab network has no external
gateway; ARTEX can reach its targets without an approval.

## Cairn

[Cairn](https://github.com/oritera/Cairn) runs as a separate tool on its own
`cairn` network (`cairn0`, `172.30.30.0/24`). The installer asks which Cairn
repository to build from (Enter keeps the upstream default; append `#branch` to
pick a ref) and stores a custom choice as `CAIRN_REPO` in `.env`. The firewall treats it like the
ARTEX network (deny by default, approve destinations in the console) and
additionally drops all traffic between it and ARTEX, PostgreSQL and the lab. It
uses no Docker socket: Cairn's local mode runs the Pi worker CLI inside the
container, so the container is the sandbox.

Docker builds it directly from the upstream repository; there is nothing to
clone. Select it with `sudo ./install.sh --cairn` (or answer yes to the prompt).
The installer asks for the model endpoint and model id, writes them to `.env`
(`CAIRN_LLM_BASE_URL`, `CAIRN_LLM_MODEL`, optional `CAIRN_LLM_API_KEY`), and
starts it.

Open the Cairn UI on `http://127.0.0.1:8000`, then approve the model server and
any target in the egress console. Approvals are per destination, not per source:
a destination approved for Cairn is also open to ARTEX, although the console
shows which tool asked. Cairn has no lab network. The kill switch freezes it too.

### Context window

Cairn's Pi worker declares the model's context window on every request, and LM
Studio (re)loads or JIT-loads the model at that size — so it overrides the size
you set by hand in LM Studio. It is the cage's `CAIRN_LLM_CONTEXT_WINDOW`, not a
Cairn setting: `cairn/entrypoint.sh` writes it into Pi's `models.json`
(`contextWindow`) and Pi caps its output at `CAIRN_LLM_MAX_TOKENS`. Pi also
withholds `maxTokens` from the prompt, so a window barely above the output cap
leaves almost nothing for input. Set the three values in `.env`:

| Variable | Default | What it does |
| --- | --- | --- |
| `CAIRN_LLM_CONTEXT_WINDOW` | `262144` | Context window declared to the server. Matches what LM Studio reports for most models here (262144; `qwen2.5-coder-32b` only has 32768). Set it to what the model and the host's memory/KV-cache budget can hold. |
| `CAIRN_LLM_MAX_TOKENS` | `65536` | Output cap per request (a quarter of the window). Reasoning models need it: a small cap truncates reasoning and burns a retry. |
| `CAIRN_COMPACTION_RESERVE_TOKENS` | `16384` | Pi compacts once used > window − reserve, and the reserve is the headroom the compaction request itself uses. Keep window − max tokens above it. |

On a small window (e.g. 32768 from `qwen2.5-coder-32b`), scale both down —
`CAIRN_LLM_MAX_TOKENS` to ~8192, or leave the window unset and accept Pi's load
size. Cairn's `dispatch.yaml` (generated into `data-cairn/`) has no context
setting; its optional `PI_MODEL_CONTEXT_WINDOW` worker env is only read when Cairn
injects a per-run `models.json`, and local mode reuses `~/.pi/agent` instead.


## Strix

[Strix](https://github.com/usestrix/strix) creates its pentest sandbox through a
Docker API, so it cannot run without one. Instead of exposing the host's Docker
socket, the cage gives it a private Docker-in-Docker daemon (`strix-dind`) on its
own `strix` network (`strix0`, `172.30.40.0/24`). The Strix CLI container shares
that daemon's network namespace, so Strix, the daemon and every sandbox it starts
leave the cage from one address and are covered by the same deny-by-default
rules, isolated from the other tools and the lab. Console entries are labelled
`strix`.

Select it with `sudo ./install.sh --strix`. The installer asks for the model
endpoint, model id and API key (written as `STRIX_LLM`, `STRIX_LLM_API_BASE`,
`STRIX_LLM_API_KEY`). Then approve the model server and `ghcr.io:443` (the
sandbox image is pulled inside the private daemon on first use) in the console, and
run a scan:

```bash
docker compose exec strix strix --target https://target.example -n
```

Results are written to `data-strix/`.

**Trade-off:** Docker-in-Docker needs a privileged container. Network egress is
still controlled, but the `strix-dind` container itself is a weaker boundary than
the other tools (which drop all capabilities). Run Strix only on a dedicated VM
and treat a compromise of that container as a compromise of the host.

## Adding another tool

Each tool gets its own network, bridge and compose profile. Add a network and a
profile-tagged service to `docker-compose.yml`, add an entry under `tools` in
`/etc/pentest-cage/egress.json` (`subnet`, `bridge`, `lab`), and restart
`cage-egressd`. Tool names then appear as badges in the console.

## Operations

```bash
docker compose ps                        # container status
docker compose logs -f artex             # ARTEX logs
sudo systemctl status cage-egressd       # daemon status
sudo journalctl -u cage-egressd -f       # daemon logs
sudo nft list table inet cage_egress     # active firewall rules
sudo nft list table bridge cage_egress   # kill-switch bridge rules
```

Rules and kill-switch state are stored in `/var/lib/cage-egress/state.json`;
the audit log is `/var/lib/cage-egress/events.jsonl`. Stopping the daemon leaves
its firewall tables in place. After updating this project, run
`sudo ./install.sh --no-up` to install the new daemon and service unit.

Installs from before the rename (`artex-lab`, `artex-egressd`) are migrated
automatically the next time you run `sudo ./install.sh`: config, rules and
audit log move across, the old daemon and firewall table are removed, and the
compose volumes are copied to the new `pentest-cage` project.

## Security limitations

- The cage controls configured container networks, not all traffic on the Linux
  host. Containers share the host kernel; a dedicated, snapshotted VM adds a
  separate boundary.
- The firewall works with IP addresses, protocols and ports, not application
  content. An approved service can carry other traffic, including DNS-encoded
  data. Only TCP, UDP and ICMP have GUI rules; other forwarded IPv4 protocols
  from the egress subnet are denied by default.
- Docker DNS can bypass the cage for containers without explicit upstream DNS
  configuration. The kill-switch DNS check is not continuous.
- Firewall rules are not retained across host reboot, and Docker may start
  containers before the daemon reapplies them. A daemon restart on a running
  host is different: the existing nftables tables remain loaded.
- The tool could still try to abuse your LLM.
- Protect and back up `keys/`, which contains ARTEX's key material. ARTEX's own
  scope, interception and budget controls are additional safeguards, not
  substitutes for network isolation.
