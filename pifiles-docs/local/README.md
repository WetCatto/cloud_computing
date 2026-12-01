# Run PiFiles on your Mac (simulation)

Until the Raspberry Pi is ready, your Mac plays the Pi. **`http://localhost:8000` stands in
for the Pi's address**, and a folder stands in for the USB drive. Everything runs as your
normal user: no `sudo`, no disk formatting, nothing installed system-wide. Everything it
creates is in `local/data/` (git ignores it).

The files in `local/` are for this simulation only. The Pi uses
`home/pi/setup-pifiles.sh`, which never reads this folder.

## What you need

| For | Install |
|---|---|
| Plain Python mode | Python 3.9+. Check with `python3 --version`. If it's missing: `xcode-select --install` |
| Docker mode | [Docker Desktop for Mac](https://www.docker.com/products/docker-desktop/), started (whale icon in the menu bar) |
| Smoke test | `curl` (already on every Mac) |

Apple Silicon Macs (M1 and later) are ARM64 like the Pi 5, so the Docker image you build is
the same architecture the Pi will run.

## Quick start

Open Terminal in the `pifiles-docs` folder.

**1. One-time setup.** This creates `local/data/` with a couple of sample folders and asks
you to choose a password (at least 8 characters):

```bash
local/run-local.sh setup
```

**2. Start PiFiles.** Pick one:

```bash
local/run-local.sh python
```

```bash
local/run-local.sh docker
```

`python` runs the app straight with python3. On the Pi this is the `--no-docker` fallback.
`docker` builds the real image from `opt/pifiles/Dockerfile` and runs it with the same
lock-down settings the Pi uses. The first build downloads the Python base image (about 50 MB).

**3. Open http://localhost:8000** in your browser and sign in.

**4. Stop it** with Ctrl+C. In Docker mode, also run this to remove the containers:

```bash
local/run-local.sh docker-down
```

## Check that it works

With PiFiles running, open a second Terminal window:

```bash
PIFILES_PASSWORD='your password' local/run-local.sh smoke
```

It checks sign-in, the CSRF header, the Host-header check, folder creation, upload and
delete, and that the drive controls answer. Every line should say `PASS`. Without
`PIFILES_PASSWORD` it runs only the checks that don't need a sign-in.

## The simulated USB drive

| On the Pi | In the simulation |
|---|---|
| USB drive mounted at `/srv/files` | The folder `local/data/srv/files` |
| `pifiles-ctl eject` unmounts it | Renamed to `local/data/srv/files.ejected`, so the app sees no drive |
| `pifiles-ctl mount` mounts it again | Renamed back |
| `pifiles-ctl` runs as root through a systemd socket | `local/fake-ctl.py` speaks the same protocol and allows the same fixed list of actions |

Try it: in PiFiles, open the account menu (top right) and choose **Drive & server**, then **Eject**.
The file list says the drive isn't connected. **Mount** brings it back. Stop, restart and
backup only print the commands the Pi would run; they don't stop your local app.

You can put your own test files into `local/data/srv/files` with Finder while PiFiles is
running. They show up after a refresh.

## Other commands

| Command | What it does |
|---|---|
| `local/run-local.sh passwd` | Change the password (signs every browser out, like `sudo pifiles-passwd`) |
| `local/run-local.sh reset` | Delete `local/data/` (simulated files, password, sign-ins) and start over |
| `PIFILES_LOCAL_PORT=8080 local/run-local.sh python` | Use another port if 8000 is taken |

## Simulating Tailscale's account check (Python mode only)

On the Pi, Tailscale Serve tells PiFiles which Tailscale account each visitor uses, and
only `PIFILES_ALLOWED_USERS` gets in. In Python mode, the simulation trusts requests from
`localhost` the way the Pi trusts Serve, and allows only `you@example.com`. Pretend to be someone else:

```bash
curl -H 'Tailscale-User-Login: mallory@example.com' http://localhost:8000/api/session
```

PiFiles answers `This Tailscale account (mallory@example.com) isn't allowed to use PiFiles`.

## How this differs from the real Pi

| | Pi (v2) | Mac simulation |
|---|---|---|
| Address | `https://raspberrypi.<tailnet>.ts.net` through Tailscale Serve | `http://localhost:8000`, no HTTPS, no Tailscale |
| Docker networking | `network_mode: host`, app on `127.0.0.1:8000` | Published port `127.0.0.1:8000`. Docker Desktop runs containers in a Linux VM, so host networking would mean the VM, not your Mac |
| Who the app sees connecting | The real device (through Serve) | In Docker mode, always the Docker gateway (e.g. `172.18.0.1`). So the account check is off (`PIFILES_TRUST_PROXY=0`) and a password lockout locks out every browser at once |
| USB drive | Real ext4 mount, `PIFILES_REQUIRE_MOUNT=1` | A folder, `PIFILES_REQUIRE_MOUNT=0` |
| `/srv` in the container | Read-only, only the USB mount under it writable | Read-write (there is no real mount under it) |
| Drive controls | `pifiles-ctl` as root, via `/run/pifiles-ctl.sock` | `fake-ctl.py`, via a shared Docker volume or `/tmp/pifiles-local-<uid>/ctl.sock` |

The Docker-mode row about "who the app sees" is the reason the Pi uses host networking: with a
published port, PiFiles can't tell devices apart or trust Tailscale's identity header.

## Troubleshooting

| Problem | Fix |
|---|---|
| `Address already in use` | Something else uses port 8000. Use `PIFILES_LOCAL_PORT=8080` (and open http://localhost:8080) |
| `Docker isn't running` | Start Docker Desktop and wait until it says it's running |
| "Too many wrong passwords" | Wait the time it shows (1 minute after 5 wrong tries, doubling up to 1 hour). Lockouts are stored in the database, so restarting doesn't clear them; `local/run-local.sh reset` does (it deletes everything) |
| Drive page says "Drive controls aren't installed" | The fake control service isn't running. Restart with `local/run-local.sh python` or `docker` |
| The file list says the drive isn't connected | You ejected it. Choose **Mount** on the Drive & server page, or rename `local/data/srv/files.ejected` back to `files` |
