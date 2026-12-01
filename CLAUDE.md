# slurm_gcp_docker

Builds and publishes a Docker image that runs an autoscaling SLURM cluster on GCP. The image is the primary artifact — the Python package (`slurm_gcp_docker`) is a thin installer/helper that is conditionally installed by canine on non-Docker hosts.

GitHub: https://github.com/getzlab/slurm_gcp_docker  
Published image: `gcr.io/broad-getzlab-workflows/slurm_gcp_docker`

## What This Repo Actually Is

This is primarily an infrastructure/Docker repo. The Python package it installs is minimal scaffolding. The real output is the Docker image defined in `slurm_gcp_docker/Dockerfile`, which canine's `GCPTransient` backend launches on GCP VMs.

## Image Contents (slurm_gcp_docker/Dockerfile)

Base: `ubuntu:22.04`

Key components installed in the image:
- **Python 3.14** (from the deadsnakes PPA; `/usr/bin/python3` points at it)
- **Slurm 24.05.4** (built from source)
- MariaDB, Munge, NFS server
- Google Cloud CLI 588.0.0, from Google's tarball. It runs on its own bundled Python
  (`platform/bundledpythonunix`, which already has `crcmod` and `google_crc32c`), not the
  image's 3.14; keep it that way, so a gcloud release and the image's Python can move
  independently.
- AWS CLI
- Podman 4.3.1 + Nvidia container toolkit
- Python packages in-image: `pandas>=2.2`, `crcmod`, `google-crc32c`, `requests`

Entrypoint: `slurm_gcp_docker/docker_entrypoint_controller.sh`

## slurm_gcp_docker/ Structure

```
slurm_gcp_docker/
├── Dockerfile                         # main image definition
├── VERSION                            # current: 0.18.9
├── build_master_images.py             # builds and pushes the Docker image to GCR
├── provision_server.py                # provisions the SLURM controller VM
├── setup_remote.py                    # sets up remote user environment
├── slurm_resume.py                    # SLURM ResumeProgram: starts GCP nodes
├── slurm_suspend.sh                   # SLURM SuspendProgram: terminates GCP nodes
├── install_service.py                 # installs systemd services; exports PREFECT_API_URL
├── hung_disk_daemon.py                # watchdog for stuck attached disks
├── test_controller_environment.py     # pre-flight checks run at `pip install` time
├── docker_entrypoint_controller.sh    # container entrypoint
├── docker_entrypoint_worker.sh        # worker container entrypoint
├── services/
│   ├── caninebackend.service          # systemd: canine backend server
│   ├── prefectserver.service          # systemd: Prefect server (syntax already Prefect 3-compatible)
│   ├── wolfgui.service                # systemd: wolF web GUI
│   └── jupyternotebook.service        # systemd: Jupyter
└── podman_conf/                       # Podman config for running jobs in containers
```

## Worker heartbeat (`container_heartbeat.sh`)

Runs in every worker container, a pass about every five minutes. A node deletes itself
when podman has timed out twice in a row, a disk failed to attach, the controller has
not answered three checks in a row (about a minute apart), or its root filesystem has
under 5% free.

- The last is a backstop, not the normal course: the heartbeat starts
  `worker_boot_disk_resize.sh`, which looks every 10 s and grows the boot disk, its
  partition and its filesystem by 60% whenever less than 30% is free. The filesystem
  gets to 5% only if a resize fails or cannot keep up.

- The controller check is `scontrol ping` with a copy of `slurm.conf` on the node's own
  disk (`/var/spool/slurm/heartbeat_slurm.conf`, refreshed each pass under a 10 s timeout
  and kept when the share is slow). `SLURM_CONF` is on the NFS share, and read from there
  a slow share looked like a dead controller: on 2026-12-01, when two dozen workflows
  began writing to the share together, a third of each cluster's nodes deleted themselves
  on a single 30 s timeout, with slurmctld answering in milliseconds.
- Slurm is told of a preempted node by `worker_shutdown_script.sh`, but of a node that
  deleted itself only by `SlurmdTimeout` (48 s). That is why the timeout is short: its
  tasks are requeued a minute or two after the node goes.
- The script's log is on the share too (`/mnt/nfs/clust_logs/<node>.heartbeat.log`), so
  a line written while the share is stalled may be lost.

## Building the Image

```bash
# From inside the repo:
python slurm_gcp_docker/build_master_images.py
# This runs docker build and pushes to GCR.
```

### Flattening (no `--squash`)

The Dockerfile flattens the image itself: a final `FROM scratch` stage copies the build
stage's filesystem (`COPY --from=build / /`), so the script builds without `--squash`, and
on an unmodified Docker (BuildKit, the containerd image store, no experimental mode).
`--squash` needed the legacy builder and the classic store, and Docker 29 (Ubuntu 22.04's
`docker.io` since late 2026) fails it with `error squashing image: not implemented`.
- A new stage inherits none of the build stage's metadata, so `WORKDIR`, `ENTRYPOINT` and
  every `ENV` are in the final stage, and `PATH` is written out in full. There's no `CMD`: an
  `ENTRYPOINT` clears the base image's, as it did in the squashed images.
- Flattening drops only files deleted by a later step. Files still present at the end stay,
  so the build stage's last step removes apt's lists and caches, pip's cache, and the socket
  left by the MySQL setup.
- Checked (v0.18.8 on Docker 29.1.3 against the squashed v0.18.7): the same `Env`,
  `Entrypoint`, `Cmd` and `WorkingDir`; the same setuid/setgid files (24), file capabilities
  (1) and hard links (6); 110 MB less on disk. The base image's
  `org.opencontainers.image.version` label isn't carried over. The remaining differences are
  unpinned packages' newer versions (AWS CLI, nvidia-container-toolkit, pip packages).
- Build from a git clone, not a copy of a macOS checkout: `COPY` takes the source tree's
  files as they are, including macOS's `._*` metadata files and its file modes.

`setup.py` is unusual: running `pip install .` on the controller host triggers `test_controller_environment.check_all()` (validates gcloud, Docker, etc.) and `docker pull gcr.io/broad-getzlab-workflows/slurm_gcp_docker:latest`.

## Tests

`test/test_worker.sh` — shell script that creates real GCP VMs via `gcloud compute instances create` to validate the worker boot process. No Python unit tests exist.

## Python Version Upgrade Notes (3.8 → 3.14) ✅ DONE

The Dockerfile installs `python3.14` from `deadsnakes/ppa` and points `/usr/bin/python3` at
it; in-image `pandas` is `>=2.2`, matching canine.

## Prefect 3 Service Notes

`services/prefectserver.service` — The `ExecStart` command (`prefect server start --use-volume --volume-path /var/lib/prefectserver`) is already Prefect 3 syntax. No change needed to the service file itself.

**`install_service.py`** ✅ no longer writes `~/.prefect/backend.toml` (Prefect 3 has no such file); it exports `PREFECT_API_URL=http://127.0.0.1:4200/api` instead. wolF controllers don't use these services anyway: wolF starts its own Prefect server (see wolF's `CLAUDE.md`).

## Post-Upgrade Versioning

After changes are complete:
1. Update `slurm_gcp_docker/VERSION` (e.g., `0.18.6`).
2. Build and push new image: `python slurm_gcp_docker/build_master_images.py`.
3. Create the matching git tag (e.g. `v0.18.6`).
4. Update `canine/setup.py` to pin to the new tag.
