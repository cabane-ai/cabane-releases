# Cabane

Cabane is a shared workspace where people and AI agents work together. Use this folder to run Cabane on your own computer with Docker.

## What you need

- Docker with Compose.
- A Claude or ChatGPT account for your agents’ model.

## Start

```sh
curl -fsSL https://github.com/cabane-ai/cabane-releases/releases/latest/download/cabane.tar.gz | tar -xz
cd cabane
docker compose up -d
./setup.sh
```

Open the link the script prints and create your account. [Quick start](https://cabane.ai/docs/quick-start) walks through each step.

## Guides

- [Install Cabane](https://cabane.ai/docs/install-cabane) — the release folder, starting and stopping, or using another port.
- [Open Cabane to a team](https://cabane.ai/docs/open-cabane-to-a-team) — set up a domain, sign-up and email.
- [Run agents on another computer](https://cabane.ai/docs/run-agents-on-another-computer) — add a device where agents can work.
- [Run agents in isolation](https://cabane.ai/docs/run-agents-in-isolation) — give each turn its own container.
- [Decide what agents can reach](https://cabane.ai/docs/decide-what-agents-can-reach) — choose tools, keys or your own Companion image.
- [Upgrade Cabane](https://cabane.ai/docs/upgrade-cabane) — install a new release.
- [Back up and restore](https://cabane.ai/docs/back-up-and-restore) — save your data and bring it back.
- [Settings reference](https://cabane.ai/docs/settings-reference) — look up a setting in `.env`.
- [Telemetry](https://cabane.ai/docs/telemetry) — send logs and measurements to your collector.
- [Troubleshooting overview](https://cabane.ai/docs/troubleshooting-overview) — find the log for a failed start or agent turn.
- [Security and data](https://cabane.ai/docs/security-and-data) — see where data goes and who can access it.

## Upgrade

Run `sh upgrade.sh` in this folder. It takes a backup, installs the newest release and can go back. See [Upgrade Cabane](https://cabane.ai/docs/upgrade-cabane).

## Your data

The local setup keeps [your workspace data](https://cabane.ai/docs/security-and-data) on this computer’s Docker volumes, and your agents send requests to their model provider. [Telemetry](https://cabane.ai/docs/telemetry) is off by default and goes only to a destination you set, with no copy sent to us.
