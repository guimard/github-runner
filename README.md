# Self-hosted GitHub runner

Extra GitHub Actions runners on your own machine, started when
GitHub-hosted runners are busy and stopped when you are done.

`ghr` starts ephemeral self-hosted runners for a repository and, while
they are up, sends the repository's jobs to them; once they are stopped,
the jobs go back to GitHub-hosted runners. Workflows written for
`ubuntu-latest` keep working: `sudo`, Docker, `services:` on `localhost`
and `container:` jobs behave as on GitHub.

## Contents

- [Quick start](#quick-start)
- [How it works](#how-it-works)
- [Requirements](#requirements)
- [Choosing the repository](#choosing-the-repository)
- [Commands](#commands)
- [Configuration](#configuration)
- [Routing jobs: CI_RUNNER](#routing-jobs-ci_runner)
- [What a job gets](#what-a-job-gets)
- [Image cache](#image-cache)
- [Logs](#logs)
- [Security](#security)
- [Limitations](#limitations)
- [Troubleshooting](#troubleshooting)

## Quick start

**1. Let the project's CI use the runners.** In each workflow job that
may run here, replace `runs-on: ubuntu-latest` with:

```yaml
runs-on: ${{ (github.event_name != 'pull_request' || github.event.pull_request.head.repo.full_name == github.repository) && vars.CI_RUNNER || 'ubuntu-latest' }}
```

The job runs on the runners labelled with the `CI_RUNNER` repository
variable when it is set, and on `ubuntu-latest` otherwise. Pull requests
from forks always stay on GitHub-hosted runners. Leave alone the jobs
that publish (releases, packages, pages): they gain nothing here.

Commit and merge this change: it does nothing until `CI_RUNNER` is set.

**2. Start runners** (you must be admin of the repository):

```
git clone git@github.com:guimard/github-runner.git
cd github-runner
./ghr -r owner/repo up 2
```

`up` starts 2 runners and sets `CI_RUNNER=ghr` on the repository: every
job queued from now on runs here.

**3. Stop them** when GitHub-hosted runners are fast again:

```
./ghr -r owner/repo down
```

`down` deletes `CI_RUNNER`: new jobs go back to `ubuntu-latest`.

## How it works

Each **slot** runs one job at a time and consists of two containers:

```
 host Docker
 ├── ghr-mirror               registry:3, cache of Docker Hub (shared)
 ├── ghr-<repo>-1-dind        docker:dind, privileged
 │     ├── service containers (postgres, redis...)
 │     └── job containers (container: debian:trixie...)
 └── ghr-<repo>-1             runner, recreated after every job
       shares the network namespace of ghr-<repo>-1-dind
```

- The runner image is [myoung34/github-runner] (Ubuntu Noble) with
  `sudo` and the `PACKAGES` you configure (see `Dockerfile`), built
  locally as `ghr-runner`.
- Every slot has its own Docker daemon. As the runner shares its network
  namespace, a service published on a port is reached on `127.0.0.1`,
  and slots never conflict on ports: several jobs expecting PostgreSQL
  on `localhost:5432` run at the same time.
- Runners are **ephemeral**: a runner takes one job, its container is
  removed and a fresh one registers for the next job. Nothing a job
  installs (packages, files, daemons) reaches the next one.
- A background loop per slot fetches a registration token with `gh` on
  the host, starts the runner, and starts again when it exits. Your `gh`
  credentials never enter the containers.

[myoung34/github-runner]: https://github.com/myoung34/docker-github-actions-runner

## Requirements

- Linux with Docker; your user can run `docker` (the dind containers are
  started with `--privileged`).
- [`gh`](https://cli.github.com/) logged in (`gh auth login`) as an
  **admin of the repository**, with the `repo` scope. It creates the
  registration tokens, deletes stopped runners and sets `CI_RUNNER`.
- Disk space: about 2.5 GB for the runner image, plus the image caches.

## Choosing the repository

Every command works on one repository, taken from, in this order:

1. `-r owner/repo`;
2. the `GHR_REPO` environment variable;
3. `REPO` in `config`;
4. the `origin` remote of the current directory, when it is a clone of a
   GitHub repository (`ghr` prints the repository it found).

```
./ghr -r linagora/ldap-rest up
GHR_REPO=linagora/ldap-rest ./ghr status
cd ~/src/ldap-rest && ~/github-runner/ghr up     # detected from git
```

Slots of different repositories are independent and can run side by
side; GitHub only supports self-hosted runners per repository or per
organisation, not per user account.

## Commands

```
ghr [-r owner/repo] <command>
```

| Command             | Effect                                                                                                                                                                           |
| ------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `up [N]`            | Rebuild the runner image (pulling the latest base image), start slots 1 to N (default 1), set `CI_RUNNER`. Running slots are left alone: `up 4` after `up 2` adds slots 3 and 4. |
| `down [I...]`       | Stop the given slots (default: all) and delete their runners on GitHub. A job running on a stopped slot is cancelled. The last `down` deletes `CI_RUNNER`.                       |
| `status`            | Local slots, runners registered on GitHub (online/offline, busy), `CI_RUNNER` and the size of the image cache.                                                                   |
| `logs [I...]`       | Follow the runner logs of the given slots (default: all running slots): registrations, jobs taken, results.                                                                      |
| `logs --job [I...]` | Follow the output of the jobs run by the given slots (default: all running slots), job after job.                                                                                |
| `purge`             | `down`, then delete the volumes of the slots (their Docker data and work directories).                                                                                           |
| `purge --cache`     | `purge`, then empty the shared image cache. Refused while slots of another repository are running.                                                                               |

`ghr` can be called through a symlink (`ln -s "$PWD/ghr" ~/bin/ghr`);
its files (`config`, `run/`, `cache/`) stay in the clone.

## Configuration

`config` is a shell file sourced by `ghr`: `cp config.example config`.
Every value can also be set in the environment.

| Variable       | Default                               | Meaning                                                                                                                 |
| -------------- | ------------------------------------- | ----------------------------------------------------------------------------------------------------------------------- |
| `REPO`         | (none)                                | Repository used without `-r` nor `GHR_REPO`.                                                                            |
| `LABELS`       | `ghr`                                 | Extra runner labels, comma separated. GitHub always adds `self-hosted`, `Linux` and `X64`.                              |
| `RUNNER_VAR`   | `CI_RUNNER`                           | Repository variable set to `$LABELS` while slots are up. Empty: leave the repository variables alone.                   |
| `PACKAGES`     | (none)                                | Ubuntu packages added to the runner image, space separated, e.g. `maven`.                                               |
| `APT_PROXY`    | (none)                                | Apt cache for the image build and the jobs' `apt-get`, e.g. `http://host.docker.internal:3142`: see [Image cache](#image-cache). |
| `MIRROR`       | `1`                                   | Shared Docker Hub cache; empty to disable.                                                                              |
| `MIRROR_TTL`   | `720h`                                | How long the cache keeps an image after pulling it.                                                                     |
| `CACHE_DIR`    | `cache/` in the clone                 | Where the shared cache is stored.                                                                                       |
| `NAME_PREFIX`  | `hostname -s`                         | Start of the runner names: `<prefix>-<repo>-<slot>-<random>`. Must differ between machines serving the same repository. |
| `BASE_IMAGE`   | `myoung34/github-runner:ubuntu-noble` | Image the runner is built from.                                                                                         |
| `IMAGE`        | `ghr-runner`                          | Name of the locally built runner image.                                                                                 |
| `DIND_IMAGE`   | `docker:dind`                         | Image of the per-slot Docker daemon.                                                                                    |
| `DIND_BIP`     | `10.233.0.1/24`                       | Address of the default bridge inside each slot.                                                                         |
| `DIND_POOL`    | `10.233.0.0/16`                       | Subnets of the networks created inside each slot (services, job containers). Change it if the jobs must reach it.       |
| `MIRROR_IMAGE` | `registry:3`                          | Image of the shared cache.                                                                                              |

## Routing jobs: CI_RUNNER

GitHub cannot fall back from self-hosted to GitHub-hosted runners: a job
waits, up to 24 hours, for a runner matching its `runs-on`. `ghr`
switches the target with the `CI_RUNNER` repository variable instead
(Settings → Secrets and variables → Actions → Variables):

| Situation                                                                                     | `runs-on` resolves to   |
| --------------------------------------------------------------------------------------------- | ----------------------- |
| `CI_RUNNER=ghr` (slots up), push, manual run, or pull request from a branch of the repository | `ghr`: these runners    |
| `CI_RUNNER` unset (no slot)                                                                   | `ubuntu-latest`         |
| Pull request from a fork                                                                      | `ubuntu-latest`, always |

The expression in detail:

- `github.event_name != 'pull_request'`: pushes, tags and manual runs
  come from people with write access;
- `github.event.pull_request.head.repo.full_name == github.repository`:
  a pull request from a branch of the repository itself, not from a
  fork (it is false when the fork has been deleted, too);
- `&& vars.CI_RUNNER || 'ubuntu-latest'`: the label when the variable is
  set, `ubuntu-latest` otherwise.

On a private repository without forks, the short form is enough:
`runs-on: ${{ vars.CI_RUNNER || 'ubuntu-latest' }}`.

The variable is read when a job is queued, so:

- jobs queued while slots are up wait for them, even when all slots are
  busy, and even after `down`: re-run them;
- jobs queued before `up` stay on GitHub-hosted runners.

`.github/workflows/smoke.yml` is a manual workflow testing `services:`
and `container:` jobs: `gh workflow run smoke.yml -R owner/repo` on a
repository that contains it.

## What a job gets

- Ubuntu 24.04 as root, with `sudo`, `git`, `curl`, `jq`, `gcc`, `make`,
  the Docker CLI and your `PACKAGES`. It is much smaller than the
  GitHub-hosted image: install what is missing with `sudo apt-get`, or
  add it to `PACKAGES` (for instance `maven`, which `actions/setup-java`
  does not install).
- The directory layout of GitHub-hosted runners: `HOME=/home/runner`
  (also root's home in `/etc/passwd`, which Java reads instead of
  `$HOME`), workspace in `/home/runner/work/<repo>/<repo>`. `actions/cache` stores
  the paths outside the workspace relative to it, so caches are shared
  with GitHub-hosted runs in both directions.
- A private Docker daemon: `docker run`, `docker build`, buildx, Docker
  actions, `services:` and `container:` work.
- Ports published by services or by `docker run -p` on
  `127.0.0.1`/`localhost`; daemons started by the job itself
  (`sudo service slapd start`...) listen in the same private namespace.
- The labels `self-hosted`, `Linux`, `X64` and `$LABELS`.

## Image cache

Images are cached at two levels:

- each slot keeps its Docker data in a volume (`ghr-<repo>-<slot>-docker`):
  a slot reuses its images from one job, and one `up`, to the next.
  `purge` deletes these volumes;
- `ghr-mirror` is a pull-through cache of Docker Hub, stored in
  `CACHE_DIR` and shared by the slots of every repository: an image is
  downloaded from Docker Hub once, even by a new slot or after `purge`.
  It runs while at least one slot runs. `purge --cache` empties it.

Only Docker Hub images go through the mirror; images from other
registries (`ghcr.io`, `mirror.gcr.io`...) are only cached by the slots.

Packages can go through an apt cache of your own, such as an
[apt-cacher-ng] on this machine: set `APT_PROXY` in `config`, then run
`up` again (the image is rebuilt with it).

```sh
APT_PROXY=http://host.docker.internal:3142
```

`host.docker.internal` is the host, seen from the image build and from
the slots. The proxy is used to build the runner image and by the
`apt-get` of the jobs, for the `http://` sources only (Ubuntu's are):
`https://` sources are fetched directly. It is not used by `container:`
jobs, services nor `docker build` in the jobs. When `APT_PROXY` is set
and the cache is down, `apt-get` fails.

[apt-cacher-ng]: https://www.unix-ag.uni-kl.de/~bloch/acng/

## Logs

```
./ghr -r owner/repo logs             # the runners of every slot
./ghr -r owner/repo logs --job       # the output of their jobs, live
./ghr -r owner/repo logs --job 2 3   # only slots 2 and 3
```

Each line is prefixed with its slot (`[slot 2] ...`); `logs` hides the
runner's banner and blank lines. `logs --job` announces each job
(`=== job started ===`, `=== runner exited ===`) and says when a slot is
waiting for one. Ctrl-C stops everything it started, in the containers
too.

`logs --job` reads the job log that the runner writes before uploading it
to GitHub, in 4 KiB blocks: a quiet step appears with some delay, and the
last lines of a job may be missing when its container goes away first.
The complete logs are on GitHub, as usual:
`gh run view --log -R owner/repo`.

## Security

- A job controls a privileged Docker daemon: consider that **a job runs
  as root on this machine**. Only run code you trust here.
- On a public repository, keep pull requests from forks on GitHub-hosted
  runners (the `runs-on` expression does it) and keep "Require approval
  for all external contributors" in Settings → Actions → General.
- Containers only receive a registration token, valid for one hour and
  only able to register a runner; your `gh` token stays on the host.
- The per-slot Docker daemons only listen on Unix sockets.

## Limitations

- Linux x64 only, one job per slot.
- Slots are not restarted after a reboot: run `up` again.
- `up` pulls the base image every time: GitHub refuses runners that are
  too old, and auto-update is disabled since runners are recreated after
  each job anyway.
- Several machines can serve the same repository if their `NAME_PREFIX`
  differ, but the first `down` deletes `CI_RUNNER` for all of them.

## Troubleshooting

- **Jobs stay queued**: `./ghr -r owner/repo status`. If no runner is
  online, run `up`, or `down` to delete `CI_RUNNER`, then re-run the
  jobs.
- **A slot shows `dead`**: its loop died (reboot, killed); run
  `down I` then `up`.
- **A runner does not register**: `logs I`; check `gh auth status` and
  that you are admin of the repository.
- **A step fails with "command not found"**: the tool is preinstalled on
  GitHub-hosted runners only; add its package to `PACKAGES` and run
  `up` again: it rebuilds the image, which the next jobs use.
- **Disk full**: `purge --cache`; `docker image prune` removes old
  `ghr-runner` builds.
