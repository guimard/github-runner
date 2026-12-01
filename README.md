# Self-hosted CI runners for GitHub and GitLab

Extra CI runners on your own machine, for **GitHub Actions** and for
**GitLab CI**, started when the hosted runners are busy and stopped when
you are done.

- **`ghr`** starts ephemeral self-hosted runners for a GitHub repository
  and, while they are up, sends the repository's jobs to them; once they
  are stopped, the jobs go back to GitHub-hosted runners. Workflows
  written for `ubuntu-latest` keep working: `sudo`, Docker, `services:`
  on `localhost` and `container:` jobs behave as on GitHub.
- **`glr`** starts a runner for a GitLab project, on gitlab.com or on a
  self-managed instance, next to the shared runners: when it is free, it
  takes the jobs they have not taken yet. Nothing changes in
  `.gitlab-ci.yml`.

Both run the jobs behind Docker daemons of their own, and share a cache
of Docker Hub images, the `config` file and the CPU priority settings.

|                        | `ghr`: GitHub Actions                                 | `glr`: GitLab CI                                                   |
| ---------------------- | ----------------------------------------------------- | ------------------------------------------------------------------ |
| Serves                 | one repository                                        | one project, on gitlab.com or a self-managed instance              |
| Runners                | N ephemeral runners (slots), recreated after each job | one `gitlab-runner` taking up to N jobs at a time                  |
| Change to the CI files | a `runs-on` expression, once                          | none                                                               |
| Jobs that run here     | all of them while it is up (`CI_RUNNER` variable)     | untagged jobs it gets before the shared runners, jobs tagged `glr` |
| After `down`           | jobs queued while it was up wait: re-run them         | pending jobs go to the shared runners                              |
| After a reboot         | run `up` again                                        | restarted by Docker                                                |
| Needs                  | `gh`, admin of the repository                         | `glab` and `jq`, Maintainer of the project                         |

## Contents

- [Quick start: GitHub](#quick-start-github)
- [Quick start: GitLab](#quick-start-gitlab)
- [Requirements](#requirements)
- [GitHub: ghr](#github-ghr)
  - [How it works](#how-it-works)
  - [Choosing the repository](#choosing-the-repository)
  - [Commands](#commands)
  - [Configuration](#configuration)
  - [Routing jobs: CI_RUNNER](#routing-jobs-ci_runner)
  - [What a job gets](#what-a-job-gets)
  - [Logs](#logs)
  - [Security](#security)
  - [Limitations](#limitations)
  - [Troubleshooting](#troubleshooting)
- [GitLab: glr](#gitlab-glr)
  - [Which jobs run here](#which-jobs-run-here)
  - [How it works](#how-it-works-1)
  - [Choosing the project](#choosing-the-project)
  - [Commands](#commands-1)
  - [Configuration](#configuration-1)
  - [Several machines](#several-machines)
  - [Security](#security-1)
  - [Limitations](#limitations-1)
  - [Troubleshooting](#troubleshooting-1)
- [Shared by ghr and glr](#shared-by-ghr-and-glr)
  - [Image cache](#image-cache)
  - [CPU priority](#cpu-priority)

## Quick start: GitHub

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

## Quick start: GitLab

**1. Log in** on the instance, with a token having the `create_runner`
and `manage_runner` scopes (or `api`):

```
glab auth login --hostname gitlab.example.org
```

**2. Start a runner** (you must be Maintainer of the project), from a
clone of this repository:

```
./glr -p group/project -H gitlab.example.org up 2
./glr -p group/project -H gitlab.example.org status
```

`up 2` starts a runner taking up to 2 jobs at a time. The first `up`
pulls the images and takes minutes. Without `-H`, the host is taken from
the `origin` remote, or is `gitlab.com`.

Nothing changes in the project: when it is free, the runner competes
with the shared runners for the untagged jobs. To run a job here only,
tag it (it then waits while `glr` is down):

```yaml
test:
  tags: [glr]
```

**3. Stop it**:

```
./glr -p group/project -H gitlab.example.org down
```

`down` waits for the running jobs and deletes the runner: the next jobs
go to the shared runners.

## Requirements

- Linux x64 with Docker; your user can run `docker` (the Docker daemons
  of the runners are started with `--privileged`).
- Disk space: about 2.5 GB for the `ghr` runner image, plus the images
  of the jobs and the caches.
- For `ghr`: [`gh`](https://cli.github.com/) logged in (`gh auth login`)
  as an **admin of the repository**, with the `repo` scope. It creates
  the registration tokens, deletes stopped runners and sets `CI_RUNNER`.
- For `glr`: [`glab`](https://gitlab.com/gitlab-org/cli) logged in on
  the instance (`glab auth login --hostname host`), with a token having
  the `create_runner` and `manage_runner` scopes (or `api`); the
  **Maintainer** role in the project; `jq`. GitLab 16 or later: `glr`
  uses `POST /user/runners`.

## GitHub: ghr

### How it works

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

### Choosing the repository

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

### Commands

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

### Configuration

`config` is a shell file sourced by `ghr` and `glr`:
`cp config.example config`. Every value can also be set in the
environment.

| Variable                   | Default                               | Meaning                                                                                                                          |
| -------------------------- | ------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------- |
| `REPO`                     | (none)                                | Repository used without `-r` nor `GHR_REPO`.                                                                                     |
| `LABELS`                   | `ghr`                                 | Extra runner labels, comma separated. GitHub always adds `self-hosted`, `Linux` and `X64`.                                       |
| `RUNNER_VAR`               | `CI_RUNNER`                           | Repository variable set to `$LABELS` while slots are up. Empty: leave the repository variables alone.                            |
| `PACKAGES`                 | (none)                                | Ubuntu packages added to the runner image, space separated, e.g. `maven`.                                                        |
| `APT_PROXY`                | (none)                                | Apt cache for the image build and the jobs' `apt-get`, e.g. `http://host.docker.internal:3142`: see [Apt cache](#apt-cache-ghr). |
| `MIRROR`                   | `1`                                   | Shared Docker Hub cache; empty to disable.                                                                                       |
| `MIRROR_TTL`               | `720h`                                | How long the cache keeps an image after pulling it.                                                                              |
| `CACHE_DIR`                | `cache/` in the clone                 | Where the shared cache is stored.                                                                                                |
| `SLICE`                    | `ghr.slice`                           | systemd slice of the containers and the jobs, shared with `glr`; empty: `system.slice`. See [CPU priority](#cpu-priority).       |
| `NAME_PREFIX`              | `hostname -s`                         | Start of the runner names: `<prefix>-<repo>-<slot>-<random>`. Must differ between machines serving the same repository.          |
| `BASE_IMAGE`               | `myoung34/github-runner:ubuntu-noble` | Image the runner is built from.                                                                                                  |
| `IMAGE`                    | `ghr-runner`                          | Name of the locally built runner image.                                                                                          |
| `DIND_IMAGE`               | `docker:dind`                         | Image of the per-slot Docker daemon.                                                                                             |
| `DIND_BIP`                 | `10.233.0.1/24`                       | Address of the default bridge inside each slot.                                                                                  |
| `DIND_POOL`                | `10.233.0.0/16`                       | Subnets of the networks created inside each slot (services, job containers). Change it if the jobs must reach it.                |
| `GHR_CPUS_PER_CONTAINER`   | (none)                                | CPU cap of each container of a slot, as `docker --cpus` (`4`, `1.5`).                                                            |
| `GHR_MEMORY_PER_CONTAINER` | (none)                                | Memory cap of each container of a slot, as `docker --memory` (`8g`).                                                             |
| `MIRROR_IMAGE`             | `registry:3`                          | Image of the shared cache.                                                                                                       |

The caps apply to each of the two containers of every slot: the runner
(where `run:` steps and JavaScript actions run) and its dind (where
`container:` jobs, services and Docker actions run), so a slot can use up
to twice them. Swap is off, so a job over the memory budget is
OOM-killed instead of slowing the machine down. `up` on running slots
raises or lowers the caps live; an empty variable leaves them as they
are, so removing a cap needs `down` then `up`.

### Routing jobs: CI_RUNNER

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

### What a job gets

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

### Logs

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

### Security

- A job controls a privileged Docker daemon: consider that **a job runs
  as root on this machine**. Only run code you trust here.
- On a public repository, keep pull requests from forks on GitHub-hosted
  runners (the `runs-on` expression does it) and keep "Require approval
  for all external contributors" in Settings → Actions → General.
- Containers only receive a registration token, valid for one hour and
  only able to register a runner; your `gh` token stays on the host.
- The per-slot Docker daemons only listen on Unix sockets.

### Limitations

- Linux x64 only, one job per slot.
- Slots are not restarted after a reboot: run `up` again.
- `up` pulls the base image every time: GitHub refuses runners that are
  too old, and auto-update is disabled since runners are recreated after
  each job anyway.
- Several machines can serve the same repository if their `NAME_PREFIX`
  differ, but the first `down` deletes `CI_RUNNER` for all of them.

### Troubleshooting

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

## GitLab: glr

### Which jobs run here

`glr` adds overflow capacity to a GitLab project. It creates, through the
API, a **project runner** that is locked to the project, takes untagged
jobs (`run_untagged`) and has the tags `GLR_TAGS` (default `glr`). When
it is free, it competes with the shared (instance) runners for the
untagged jobs: the first runner asking gets the job, and the shared
runners stay enabled.

- Nothing changes in `.gitlab-ci.yml`, in the CI/CD variables or in the
  project settings. A job tagged `glr` only runs here.
- Unlike `ghr`, nothing stays queued after `down`: GitLab runners pull
  their jobs, so the jobs go to the other runners.
- Pipelines of merge requests from forks run in the fork's project, not
  with this runner, unless a maintainer runs them in the parent project.

### How it works

For each project, two containers, both restarted by Docker after a
reboot (`--restart unless-stopped`, unlike the slots of `ghr`):

```
 host Docker
 ├── ghr-mirror               registry:3, cache of Docker Hub (shared with ghr)
 ├── glr-<slug>-dind          docker:dind, privileged, unix sockets only
 │     └── job containers and services
 └── glr-<slug>               gitlab-runner, docker executor
       on the ghr network, uses the daemon through a socket
```

- `<slug>` is the project path in lower case, with `/` replaced by `-`.
- The daemon keeps its data in the volume `glr-<slug>-docker`. The runner
  reaches it through the socket volume `glr-<slug>-sock`, not through the
  network, so a restarted daemon does not cut the runner off.
- `run/glr-<slug>/config.toml` (mode 0600) holds the runner id and token.
  It is the only state of `glr`: `down` deletes it with the runner.
- `N` in `up N` is both `concurrent` and `limit` of the runner.
  `gitlab-runner` reloads the file by itself: changing `N` does not
  interrupt running jobs.
- Docker Hub images go through the shared `ghr-mirror` (see
  [Image cache](#image-cache)).

### Choosing the project

The project is taken from, in this order: `-p group/project`, the
`GLR_PROJECT` environment variable, `GL_PROJECT` in `config`, the
`origin` remote of the current directory. The host: `-H`, `GLR_HOST`,
`GL_HOST` in `config`, the host of that remote, `gitlab.com`. When `glr`
uses the remote, it prints what it found. A `github.com` remote is
refused (use `ghr`, or `-p`).

### Commands

```
glr [-p group/project] [-H host] <command>
```

| Command         | Effect                                                                                                                                                                                                    |
| --------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `up [N]`        | Pull the images, start the daemon, create the runner on GitLab and start it, for up to N jobs at a time (default 1). On a running runner, change N and the caps live. A runner left by a crash is reused. |
| `down`          | Stop taking jobs, wait for the running ones to end, delete the runner on GitLab, remove the containers and `config.toml`. The volumes are kept.                                                           |
| `down -f`       | The same without waiting: running jobs are cancelled and fail.                                                                                                                                            |
| `status`        | Local containers and caps, the runner on GitLab (status, last contact, tags), its running jobs, and the size of the image cache.                                                                          |
| `logs`          | Follow the runner log.                                                                                                                                                                                    |
| `logs --job`    | Follow the output of the jobs the runner takes, job after job (`[job 123] ...`).                                                                                                                          |
| `purge`         | `down -f`, then delete the volumes of the project.                                                                                                                                                        |
| `purge --cache` | `purge`, then empty the shared image cache. Refused while a runner of `ghr` or `glr` is running.                                                                                                          |

If GitLab cannot delete the runner, `down` says so and keeps
`config.toml`: run it again. `glr` can be called through a symlink; its
files (`config`, `run/`, `cache/`) stay in the clone.

### Configuration

`glr` reads the same `config` file as `ghr`; every value can also be set
in the environment.

| Variable           | Default                       | Meaning                                                                    |
| ------------------ | ----------------------------- | -------------------------------------------------------------------------- |
| `GL_PROJECT`       | (none)                        | Project used without `-p` nor `GLR_PROJECT`.                               |
| `GL_HOST`          | (none)                        | Host used without `-H` nor `GLR_HOST`. Set it along with `GL_PROJECT`.     |
| `GLR_TAGS`         | `glr`                         | Tags of the runner, comma separated. Empty: untagged jobs only.            |
| `GLR_CPUS`         | (none)                        | CPU cap of the whole runner, as `docker --cpus` (`8`, `1.5`).              |
| `GLR_MEMORY`       | (none)                        | Memory cap of the whole runner, as `docker --memory` (`12g`).              |
| `GL_RUNNER_IMAGE`  | `gitlab/gitlab-runner:latest` | Image of the runner.                                                       |
| `GL_DEFAULT_IMAGE` | `ubuntu:24.04`                | Image of the jobs that do not set `image:`.                                |
| `GL_PRIVILEGED`    | `false`                       | Privileged job containers: `true` or `false`. See [Security](#security-1). |

These `ghr` variables apply too: `MIRROR`, `MIRROR_TTL`, `MIRROR_IMAGE`,
`CACHE_DIR`, `DIND_IMAGE`, `DIND_BIP`, `DIND_POOL`, `NAME_PREFIX` and
`SLICE` (see [Configuration](#configuration) of `ghr`).

The caps are set on the dind container: they bound everything `glr`
runs (jobs, services, nested daemons) together, whatever the number of
jobs. Swap is off, so a job over the memory budget is OOM-killed instead
of slowing the machine down. `up` on a running runner raises or lowers
the caps live; an empty variable leaves them as they are, so removing a
cap needs `down` then `up`.

### Several machines

Each machine creates its own runner, with its own id and token: they are
independent. Set `NAME_PREFIX` when the short hostnames are equal, so
that the runners can be told apart on GitLab. One `glab` token per
machine is advisable.

### Security

- Jobs are unprivileged by default. `GL_PRIVILEGED=true` is only needed
  for `services: docker:dind`. It makes **anyone who can push a branch
  root on this machine**: a privileged job in the privileged daemon sees
  the devices of the host, so it can read the `glab` token.
- The runner is `not_protected`: jobs of protected refs, with protected
  variables, can run here too.
- The runner token stays in `config.toml`; with unprivileged jobs, it
  never enters the daemon that runs them.

### Limitations

- Linux x64 only.
- A change of `GLR_TAGS` applies after `down` then `up`.
- The volume of the daemon (images, `/cache` volumes of the jobs) is
  never pruned: `purge` empties it.
- `logs --job` reads the whole trace of every job each 3 seconds.
- Untagged jobs only reach this runner when it wins the race against the
  shared runners.
- `APT_PROXY` does not apply to `glr` jobs: their images are arbitrary.

### Troubleshooting

- **`up` seems stuck**: it prints its steps. The first pulls take
  minutes. After "dind daemon did not start", read
  `docker logs glr-<slug>-dind`; rootless Docker cannot run
  `--privileged` containers.
- **The runner is offline in `status`**: `glr logs`.
- **"cannot create a runner"**: check the token scopes
  (`create_runner`, `manage_runner` or `api`) and that you are Maintainer
  of the project.
- **`up` says the runner is in the network of the dind container**: it
  was started by an older `glr`; run `down` then `up`.

## Shared by ghr and glr

### Image cache

Images are cached at two levels:

- each Docker daemon keeps its data in a volume, `ghr-<repo>-<slot>-docker`
  for a slot of `ghr`, `glr-<slug>-docker` for a project of `glr`: images
  are reused from one job, and one `up`, to the next. `purge` deletes
  these volumes;
- `ghr-mirror` is a pull-through cache of Docker Hub, stored in
  `CACHE_DIR` and shared by every slot of `ghr` and every runner of
  `glr`: an image is downloaded from Docker Hub once, even by a new slot
  or after `purge`. It runs while at least one of them runs.
  `purge --cache` empties it.

Only Docker Hub images go through the mirror; images from other
registries (`ghcr.io`, `registry.gitlab.com`, `mirror.gcr.io`...) are
only cached by the daemons.

#### Apt cache (ghr)

The packages of `ghr` can go through an apt cache of your own, such as
an [apt-cacher-ng] on this machine: set `APT_PROXY` in `config`, then
run `up` again (the image is rebuilt with it).

```sh
APT_PROXY=http://host.docker.internal:3142
```

`host.docker.internal` is the host, seen from the image build and from
the slots. The proxy is used to build the runner image and by the
`apt-get` of the jobs, for the `http://` sources only (Ubuntu's are):
`https://` sources are fetched directly. It is not used by `container:`
jobs, services nor `docker build` in the jobs, nor by `glr`. When
`APT_PROXY` is set and the cache is down, `apt-get` fails.

[apt-cacher-ng]: https://www.unix-ag.uni-kl.de/~bloch/acng/

### CPU priority

`nice` has no effect on the jobs: with cgroup v2, it only orders the
processes of one cgroup, and containers run in `system.slice`, which gets
as much CPU as your session (`user.slice`). The containers of `ghr` and
`glr` (cache, daemons, runners) run in the systemd slice `SLICE`
(`ghr.slice`) instead, and the containers started by the jobs, created by
the daemon of their slot or project, run inside it too. Give this slice
a CPU weight once, as root:

```sh
printf '[Slice]\nCPUWeight=idle\n' | sudo tee /etc/systemd/system/ghr.slice
sudo systemctl daemon-reload
```

`CPUWeight=idle` (systemd 251 or later) gives the jobs only the CPU that
the rest of the machine leaves idle: stronger than `nice -n 19`, which
still gets a share. `CPUWeight=1` gives them a small share instead (the
default weight is 100). The weight applies at once, to running runners
too; check it with `cat /sys/fs/cgroup/ghr.slice/cpu.idle` (`1`) or
`cpu.weight`. `up` prints these commands while the slice has no weight.

Containers started before this setting, or with another `SLICE`, stay
where they are: `up` names them; `down` then `up` moves them. The
runners of `ghr` move by themselves, at their next job. Disk I/O is not
lowered: `IOWeight` needs the BFQ I/O scheduler.
