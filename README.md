# github-runner

Extra GitHub Actions runners on your own machine, started when you need
them and stopped when you are done.

GitHub-hosted runners are sometimes slow to pick jobs up. `ghr` starts
one or more self-hosted runners for a repository, sends the jobs to them
while they are up, and lets the jobs go back to GitHub-hosted runners
when you stop them. Workflows written for `ubuntu-latest` keep working:
`sudo`, Docker, `services:` on `localhost` and `container:` jobs behave
as on GitHub.

```
./ghr up 2      # two runners; the repository's jobs now run here
./ghr down      # back to GitHub-hosted runners
```

## Contents

- [How it works](#how-it-works)
- [Requirements](#requirements)
- [Installation](#installation)
- [Configuration](#configuration)
- [Commands](#commands)
- [Sending jobs to these runners](#sending-jobs-to-these-runners)
- [What a job gets](#what-a-job-gets)
- [Security](#security)
- [Limitations](#limitations)
- [Troubleshooting](#troubleshooting)

## How it works

Each **slot** runs one job at a time and consists of two containers:

```
 host Docker
 ├── ghr-<repo>-1-dind     docker:dind, privileged
 │     ├── service containers (postgres, redis...)
 │     └── job containers (container: debian:trixie...)
 └── ghr-<repo>-1          runner, recreated after every job
       shares the network namespace of ghr-<repo>-1-dind
```

- The runner image is [myoung34/github-runner] (Ubuntu Noble) with
  `sudo` added (see `Dockerfile`), built locally as `ghr-runner`.
- Every slot has its own Docker daemon (`docker:dind`). Since the runner
  shares its network namespace, a service published on a port is reached
  on `127.0.0.1`, and two slots never conflict on ports: several jobs
  that all expect PostgreSQL on `localhost:5432` can run at the same
  time.
- Runners are **ephemeral**: a runner takes one job, its container is
  removed, and a fresh one registers for the next job. Nothing a job
  installs (packages, files, daemons) is seen by the next one. The
  Docker image cache of the slot is kept, so `services:` images are
  pulled only once.
- A background loop per slot fetches a registration token with `gh` on
  the host, starts the runner and starts again when it exits. Your `gh`
  credentials never enter the containers.

[myoung34/github-runner]: https://github.com/myoung34/docker-github-actions-runner

## Requirements

- Linux with Docker; your user can run `docker` (the dind containers are
  started with `--privileged`).
- [`gh`](https://cli.github.com/) logged in (`gh auth login`) as an
  **admin of the repository**, with the `repo` scope. It is used to
  create registration tokens, delete stopped runners and set the
  `CI_RUNNER` repository variable.
- Disk space: the runner image is about 2.4 GB, plus the image cache of
  each slot.

## Installation

```
git clone git@github.com:guimard/github-runner.git
cd github-runner
cp config.example config
$EDITOR config            # set REPO
./ghr up
```

`ghr` can be called through a symlink (for example
`ln -s "$PWD/ghr" ~/bin/ghr`); its files stay in the clone.

## Configuration

`config` is a shell file sourced by `ghr`; every value can also be set
in the environment.

| Variable       | Default                                | Meaning |
|----------------|----------------------------------------|---------|
| `REPO`         | (required)                             | `owner/repo` the runners register on. `-r owner/repo` or `GHR_REPO` override it. |
| `LABELS`       | `ghr`                                  | Extra runner labels, comma separated. GitHub always adds `self-hosted`, `Linux` and `X64`. |
| `RUNNER_VAR`   | `CI_RUNNER`                            | Repository variable set to `$LABELS` while slots are up. Empty: leave the repository variables alone. |
| `BASE_IMAGE`   | `myoung34/github-runner:ubuntu-noble`  | Image the runner is built from. |
| `IMAGE`        | `ghr-runner`                           | Name of the locally built runner image. |
| `DIND_IMAGE`   | `docker:dind`                          | Image of the per-slot Docker daemon. |
| `NAME_PREFIX`  | `hostname -s`                          | Start of the runner names on GitHub: `<prefix>-<repo>-<slot>-<random>`. Must differ between machines serving the same repository. |

## Commands

```
ghr [-r owner/repo] <command>
```

| Command        | Effect |
|----------------|--------|
| `up [N]`       | Rebuild the runner image (pulling the latest base image), start slots 1 to N (default 1), set `CI_RUNNER`. Slots already running are left alone, so `up 4` after `up 2` adds slots 3 and 4. |
| `down [I...]`  | Stop the given slots (default: all) and delete their runners on GitHub. A job running on a stopped slot is cancelled. The last `down` deletes `CI_RUNNER`. |
| `status`       | Local slots, runners registered on GitHub (online/offline, busy) and the value of `CI_RUNNER`. |
| `logs [I]`     | Follow the log of slot I (default 1). |
| `purge`        | `down`, then delete the slots' volumes (image cache, work directories). |

Logs and pid files live in `run/`. Slots of different repositories are
independent: `ghr -r owner/a up` and `ghr -r owner/b up` can run side by
side.

## Sending jobs to these runners

GitHub cannot fall back from self-hosted to GitHub-hosted runners: a job
waits, up to 24 hours, for a runner matching its `runs-on`. `ghr` uses a
repository variable instead. Write `runs-on` as:

```yaml
jobs:
  build:
    runs-on: ${{ (github.event_name != 'pull_request' || github.event.pull_request.head.repo.full_name == github.repository) && vars.CI_RUNNER || 'ubuntu-latest' }}
```

| Situation                                   | Runs on |
|---------------------------------------------|---------|
| Slots up (`CI_RUNNER=ghr`), push or pull request from a branch of the repository | these runners |
| No slot (`CI_RUNNER` unset)                 | `ubuntu-latest` |
| Pull request from a fork                    | `ubuntu-latest`, always |

If forks are not a concern (private repository), the short form is
enough: `runs-on: ${{ vars.CI_RUNNER || 'ubuntu-latest' }}`.

The variable is read when a job is queued, which has consequences:

- jobs queued while the slots are up wait for them, even if all slots
  are busy, and even after `down` (re-run them, or run `up` again);
- jobs queued before `up` stay on GitHub-hosted runners.

`.github/workflows/smoke.yml` is a manual workflow testing `services:`
and `container:` jobs; run it from the Actions tab or with
`gh workflow run smoke.yml` after `ghr up`.

## What a job gets

- Ubuntu 24.04 as root, with `sudo`, `git`, `curl`, `jq`, `gcc`,
  `make` and the Docker CLI. It is much smaller than the
  GitHub-hosted image: install what you need with `sudo apt-get`.
- A private Docker daemon (`DOCKER_HOST` points to it): `docker run`,
  `docker build`, Docker actions, `services:` and `container:` work.
- Services published with `ports:` on `127.0.0.1`/`localhost`; daemons
  started by the job itself (`sudo service slapd start`...) listen in
  the same private network namespace.
- The labels `self-hosted`, `Linux`, `X64` and `$LABELS`.

## Security

- A job controls a privileged Docker daemon: consider that **a job runs
  as root on this machine**. Only run code you trust here.
- On a public repository, keep pull requests from forks on GitHub-hosted
  runners (the `runs-on` expression above does it) and keep "Require
  approval for all external contributors" in Settings → Actions →
  General.
- Containers only receive a registration token, valid for one hour and
  only able to register a runner. Your `gh` token stays on the host.
- The per-slot Docker daemons only listen on Unix sockets, not on TCP.

## Limitations

- Linux x64 only, one job per slot.
- Slots are not restarted after a reboot: run `ghr up` again (the dind
  containers restart on their own, the runner loops do not).
- `up` pulls the base image every time: GitHub refuses runners that are
  too old, and auto-update is disabled since the containers are
  recreated after each job anyway.
- Several machines can serve the same repository if their `NAME_PREFIX`
  differ, but the first `down` deletes `CI_RUNNER` for all of them.

## Troubleshooting

- **Jobs stay queued**: `ghr status`. If no runner is online, either run
  `ghr up`, or `ghr down` to delete `CI_RUNNER` and re-run the jobs.
- **A slot shows `dead`**: its loop died (reboot, killed); run
  `ghr down I` then `ghr up`.
- **Runner fails to register**: `ghr logs I`. Check that `gh auth status`
  works and that you are admin of the repository.
- **Disk full**: `ghr purge` deletes the image cache of the slots;
  `docker image prune` removes old `ghr-runner` builds.
