# CA-Control-Plane

Control plane for provisioning and managing **CA-Node** instances.

This repository contains shell-based automation for orchestrating node setup, configuration, and lifecycle operations.  
It is designed to work together with `Starwalk-Datacentre/CA-Node`, where the node-side bootstrapping and runtime scripts live.

---

## Relationship to CA-Node

- **CA-Control-Plane** = central orchestration logic (what to run, when to run it, where to run it)
- **CA-Node** = node bootstrap/config logic (how a node is prepared to be managed)

Typical flow:

1. Control plane initiates provisioning/config steps.
2. Node repository scripts bootstrap the target host.
3. Node becomes manageable/registered under control plane workflows.
4. Ongoing updates and operations are driven from control plane.

---

## Repository Purpose

Use this repo to:

- define/control node deployment operations,
- coordinate remote execution against CA nodes,
- keep orchestration logic separate from node-local implementation.

---

## Expected Script Areas

Depending on current repo structure, common categories usually include:

- initialization/orchestration entrypoints,
- environment/host targeting,
- execution wrappers,
- operational tasks (update/reconfigure/restart/checks).

---

## Quick Start

> Replace script names below with the actual entrypoint scripts in this repository.

```bash
git clone https://github.com/Starwalk-Datacentre/CA-Control-Plane.git
cd CA-Control-Plane

# make scripts executable if needed
chmod +x *.sh

# run primary control-plane workflow (example)
./control-plane.sh
```

If there are multiple operational scripts, prefer documenting them in a small command table (see below).

---

## Recommended Command Table (fill in as needed)

| Script | Purpose | Example |
|---|---|---|
| `./control-plane.sh` | Main orchestration flow | `./control-plane.sh` |
| `./provision-node.sh` | Provision a new CA node | `./provision-node.sh <host>` |
| `./sync-config.sh` | Push/update config to managed nodes | `./sync-config.sh` |

---

## Configuration

If your scripts use environment variables, document them in this section. Example:

- `NODE_HOST` – target node hostname/IP
- `NODE_USER` – remote SSH user
- `SSH_KEY_PATH` – path to private key
- `CA_ENV` – environment (`dev`, `staging`, `prod`)

Example usage:

```bash
export NODE_HOST=10.0.0.10
export NODE_USER=ubuntu
export SSH_KEY_PATH=~/.ssh/id_rsa
export CA_ENV=prod
./control-plane.sh
```

---

## Dependencies

Likely requirements (adjust to actual scripts):

- POSIX shell / bash
- SSH client
- core GNU utilities (`sed`, `awk`, `grep`, etc.)
- optional: `curl`, `jq`, `rsync` (if used)

---

## Safety Notes

- Run with least privilege required.
- Validate target host/environment before destructive operations.
- Keep secrets outside the repo (env vars / secret manager).
- Add dry-run mode for risky scripts where possible.

---

## Development Notes

- Keep orchestration logic in this repo.
- Keep node bootstrap/runtime specifics in `CA-Node`.
- Prefer idempotent scripts so re-running is safe.

---

## License

Add project license information here.