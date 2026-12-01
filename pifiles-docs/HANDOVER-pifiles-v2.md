# Handover: PiFiles v2 — add a database (SQLite) and containerization (Docker)

You're working on **PiFiles**, a private file-storage web app that runs on a Raspberry Pi 5. It's
the final project for a cloud computing course (ICE 415, USeP). The brief requires a **frontend,
backend and database**. It also expects the course technologies to be applied: **Docker/containerization**,
Tailscale, reverse proxies and DNS. PiFiles currently has no database and no container, so those two
are the job. Everything else already meets the brief, so don't redesign it.

Put this file at the root of the extracted `pifiles-docs/` folder. Read `README.md` there first.

---

## 0. Ground rules

1. **The installer is the source of truth.** `home/pi/setup-pifiles.sh` embeds every app file as a
   quoted heredoc. The markers are `PIFILES_SERVER_EOF`, `PIFILES_HTML_EOF`, `PIFILES_DOOM_EOF` and
   `PIFILES_CTL_EOF`. Generated files use unquoted heredocs (`EOF`, `UNIT_END`, `RULE_END`).
   The extracted copies (`opt/pifiles/server.py` and so on) must stay **byte-identical** to the embedded ones.
   Edit the extracted files, then re-embed them with a small sync script. Add
   `tools/sync-installer.sh` plus a `--check` mode that fails on drift. Don't hand-edit both copies.
2. **Stdlib only** for `server.py` (no pip). `sqlite3` is in the stdlib.
3. **Keep every existing security layer.** They're listed in the `server.py` docstring. Test each one again after the changes (section 4).
4. **Keep the bare-systemd mode working.** Add `--no-docker` to the installer. If Docker fails on
   demo day, the user needs a fallback.
5. **The USB drive holds only user files.** The database, image and config all stay on the microSD.
6. Re-running with `--keep-data` must upgrade an existing v1 install in place without losing
   files, the password or active sessions.
7. Bump `VERSION` to `2.0.0`.

---

## 1. Database: SQLite

**Location:** `/var/lib/pifiles/pifiles.db`. This is the existing systemd `StateDirectory`, mode 0700, owned by
the app user, on the microSD. Use WAL mode, `PRAGMA foreign_keys=ON`, and one connection per thread or a
small lock-guarded helper. `ThreadingHTTPServer` is multi-threaded.

### Schema (versioned through `PRAGMA user_version`; write a simple migration runner)

```sql
-- v1
CREATE TABLE sessions (
  token_hash TEXT PRIMARY KEY,          -- sha256 of the cookie token, same as today
  ip         TEXT NOT NULL,
  ts_login   TEXT,                      -- Tailscale-User-Login header, if present
  created    REAL NOT NULL,
  expires    REAL NOT NULL,
  last_seen  REAL
);
CREATE INDEX sessions_expires ON sessions(expires);

CREATE TABLE login_failures (           -- replaces the in-memory dict: lockouts now survive restarts
  ip           TEXT PRIMARY KEY,
  count        INTEGER NOT NULL,
  locked_until REAL NOT NULL DEFAULT 0,
  last_attempt REAL NOT NULL
);

CREATE TABLE login_events (             -- every sign-in attempt
  id      INTEGER PRIMARY KEY,
  ts      REAL NOT NULL,
  ip      TEXT NOT NULL,
  ts_login TEXT,
  success INTEGER NOT NULL,             -- 0/1
  reason  TEXT                          -- 'ok' | 'wrong_password' | 'locked' | 'no_password_set'
);

CREATE TABLE file_events (              -- audit trail of every change to files
  id       INTEGER PRIMARY KEY,
  ts       REAL NOT NULL,
  action   TEXT NOT NULL,               -- upload | mkdir | rename | move | delete | download | zip
  path     TEXT NOT NULL,               -- path relative to PIFILES_ROOT
  new_path TEXT,                        -- for rename/move
  bytes    INTEGER,
  ip       TEXT NOT NULL,
  ts_login TEXT
);
CREATE INDEX file_events_ts ON file_events(ts);
```

### Code changes in `server.py`
- Add a `Db` class with `open()`, `migrate()` and small typed methods. Use parameterised queries only.
- Point `Auth` at the DB for sessions and failures. Keep its public methods and behaviour exactly the same:
  5 tries, then 1 minute, doubling up to 1 hour, plus the `time.sleep(1)` slowdown. Keep the
  "password changed → sign everyone out" logic.
- **Migration:** if `sessions.json` exists and the `sessions` table is empty, import its rows, then rename
  the file to `sessions.json.migrated`.
- Write a `file_events` row after each successful mutating API call, and for downloads and zips. Write a
  `login_events` row on every login attempt.
- Add a `GET /api/activity?limit=100&before=<id>` route, sign-in required. It returns recent `file_events`
  and `login_events` merged by time, newest first.
- Prune expired sessions and events older than 180 days in the existing background thread. Make the
  retention period configurable as `PIFILES_RETENTION_DAYS`.
- If the DB can't be opened, the app still starts. Sign-ins fail with a clear message, and the
  error is logged. It must not crash-loop.
- Add `PIFILES_DB=/var/lib/pifiles/pifiles.db` to `pifiles.conf`.

### Frontend (`index.html`)
- Add an **Activity** page to the account menu, next to "Drive & server". It shows a table of recent file
  changes and sign-ins (time, action, path, device IP, Tailscale account), with "Load more".
  Match the existing styling, dark mode and mobile layout. Keep it within the existing strict CSP,
  so no inline scripts if the CSP forbids them. Check how the page is already built.

### pifiles-ctl
- Add `pifiles-ctl db` to the menu and as a one-liner. It prints table row counts, DB size, and the
  last 10 file events, read-only through `sqlite3` (`python3 -c` is fine, so the `sqlite3` CLI isn't needed).
- The command log stays a file in `/var/log`. Don't move it into the DB: root writes it, and the app user
  owns the DB.

---

## 2. Containerization: Docker

Only the **web app** goes in a container. `pifiles-ctl`, udev, fstab and Tailscale stay on the host,
because they need root and host devices.

### Decisions already made (with the reasons, so you don't undo them)

| Decision | Why |
|---|---|
| `network_mode: host`, app still binds `127.0.0.1:8000` | `server.py` trusts Tailscale Serve's identity headers only when the peer is **loopback** (`is_proxy()`), and the per-device lockout depends on that too. A published port on the bridge network makes every request come from the Docker gateway (172.17.x.x). That either breaks sign-in or, if "fixed" by trusting the bridge, widens trust. Host networking plus a loopback bind keeps the exact v1 trust model. |
| systemd still owns the lifecycle: `pifiles.service` runs `docker compose up` in the foreground and `ExecStop=docker compose down` | `pifiles-ctl` start/stop/restart, `_delayed()` restarts from the web page, `boot-on/off` and `applog` (journal) all keep working unchanged. Set compose `restart: "no"` and let systemd `Restart=always` do the restarting. |
| Bind-mount **`/srv` with `bind-propagation: rslave`**, not `/srv/files` | The USB drive is mounted and ejected on the host while the container runs. A plain bind of `/srv/files` freezes whatever was there at container start (often the empty microSD folder). `rslave` lets mounts and unmounts propagate into the container, so `os.path.ismount('/srv/files')` keeps telling the truth. |
| Don't add the user to the `docker` group | That group is root-equivalent. Compose only ever runs as root via systemd or `pifiles-ctl`. |
| Install Docker from Docker's official apt repo (arm64) | Debian's `docker-compose` package is old v1. You need the `docker compose` v2 plugin. |

### Files to add
- `opt/pifiles/Dockerfile`:
  - `FROM python:3.12-slim-bookworm`. Pin by digest in the installer if practical.
  - `COPY server.py index.html doom.html /app/` and copy `doom/` if present. Note that DOOM is downloaded at install time
    and might be missing, so it has to be optional in the build. Mount it read-only instead if that's simpler.
  - `USER` comes from compose. `CMD ["python3", "-I", "/app/server.py"]`.
- `opt/pifiles/compose.yaml`:
  - `image: pifiles:2.0.0` (built locally), `network_mode: host`, `user: "<uid>:<gid>"` of the app user
    (installer fills it in), `env_file: /etc/pifiles/pifiles.conf`
  - volumes:
    - `/srv` → `/srv`, with `bind: {propagation: rslave}`
    - `/etc/pifiles/auth.json` → read-only. The app watches its mtime, so a password change must still sign everyone out.
      Bind the **directory** `/etc/pifiles` read-only, not the single file, because `pifiles-passwd` may replace
      the file (new inode) and a single-file bind would keep pointing at the old one.
    - `/var/lib/pifiles` → read-write (DB)
    - `/run/pifiles-ctl.sock` → the same path, so the drive controls work from the web page. Its group must match
      the container's gid.
  - hardening to replace what the systemd sandbox did: `read_only: true`, `tmpfs: [/tmp]`,
    `cap_drop: [ALL]`, `security_opt: ["no-new-privileges:true"]`, `pids_limit: 256`, `mem_limit: 512m`
  - `healthcheck`: `python3 -c` GET of `http://127.0.0.1:8000/api/session` with a `Host` header the
    app accepts (check the Host allow-list in `server.py`)
- Regenerate `etc/systemd/system/pifiles.service` for Docker mode: `Requires=docker.service`,
  `After=docker.service srv-files.mount tailscaled.service`. Keep `--no-docker` producing the v1 unit.

### Installer changes (`setup-pifiles.sh`)
- Add a new step, **"Install Docker"**, before the app step. Skip it with `--no-docker`. Make it idempotent and verify
  `docker compose version`.
- Build the image on the Pi (`docker build -t pifiles:2.0.0 /opt/pifiles`). On failure, print a clear error
  and suggest `--no-docker`.
- Update the step count (now 9) and the final summary. The summary should print the mode (Docker or systemd), the image
  ID and the DB path.
- `pifiles-ctl status`: add `Runtime: docker (container pifiles, healthy)` or `systemd`, and the DB size.
- Upgrade path: on a v1 install, stop the old service, install Docker, build, start. Sessions migrate
  automatically (section 1).

### Things to verify that might break (this is a risk list, not a checklist)
- **Eject while the container is running.** With `rslave`, the host `umount` should succeed if no file is open.
  If you get `target is busy`, `pifiles-ctl eject` already offers to stop the app. Confirm that path works.
- **Re-plugging after eject.** The new mount must appear inside the container without a restart.
- `ProtectSystem`-style guarantee: the container must not be able to write anywhere except `/srv/files`,
  `/var/lib/pifiles` and `/tmp`. Test with `docker exec pifiles touch /etc/x` (must fail) and the same for `/srv/x`
  (must fail too, because `/srv` itself is on the microSD). Note that bind-mounting `/srv` read-write makes `/srv` writable.
  Either rely on the existing `chattr +i /srv/files` lock, or mount `/srv` read-only and **verify** that
  the submount `/srv/files` stays writable. Pick the option that holds up in testing and document why.
- Upload throughput and memory use on the Pi, compared with v1 (rough numbers are fine for the docs).

---

## 3. DNS (documentation and small code changes only)

PiFiles already relies on Tailscale **MagicDNS**: the `raspberrypi.<tailnet>.ts.net` name, resolved through
100.100.100.100, plus the HTTPS certificate that Serve gets for that name. Make it visible:
- `pifiles-ctl status`: print the MagicDNS name and confirm it resolves (`getent hosts <name>`).
- Docs: a short section on how the name resolves, why the cert needs it, and the certificate-transparency
  note (the name is publicly logged but unreachable without the tailnet).

**Out of scope:** public tunnels (Tailscale Funnel or Cloudflare Tunnel). Don't add one. The owner is deciding
that separately.

---

## 4. Testing (results go into the project documentation, so record them)

Create `TESTING.md` with a table (test, command or steps, expected, actual, pass/fail). The things you can
test off-Pi, test off-Pi, and mark the rest **"needs Pi"** with exact steps for the owner.

Must include:
1. **Every v1 security layer still holds, in Docker mode:** direct `:8000` unreachable from another tailnet
   device; wrong Tailscale account refused; password required; 5-fail lockout is **per device**;
   lockout **survives an app restart** (new behaviour); forged `Tailscale-User-Login` / `X-Forwarded-For`
   doesn't bypass anything; CSRF header required on mutations; `pifiles-ctl` refuses unknown actions
   sent over the socket.
2. **Database:** migration from `sessions.json` keeps the user signed in; every mutating action writes a
   `file_events` row; `/api/activity` requires sign-in; the DB survives container rebuilds.
3. **Container:** `docker inspect` shows caps dropped, read-only rootfs, no-new-privileges and a non-root user;
   the write tests from section 2; the healthcheck goes healthy.
4. **Drive:** mount, eject, re-plug and "stop app & eject" all work with the container running.
5. **Remote access (needs Pi):** the owner opens the HTTPS address from a phone on **mobile data, Wi-Fi off**
   and takes screenshots. List the exact screenshots to take: sign-in page with the padlock, file list, Activity page,
   Drive & server page, `pifiles-ctl status`, `docker ps`, `tailscale status`.
6. **Fallback:** `--no-docker` still installs and runs.

---

## 5. Documentation updates (the `pifiles-docs/` folder)

- `README.md`: update the file layout with the DB, `Dockerfile`, `compose.yaml` and the new service unit. Add a
  "v1 → v2 changes" section.
- `var/lib/pifiles/README.md`: describe the DB schema in place of `sessions.json` (no real data).
- Add `docs/ARCHITECTURE.md`, a text version of the diagram with the container boundary drawn in.
  It's a request path: devices → Tailscale (MagicDNS) → Tailscale Serve (HTTPS reverse proxy) → **[Docker container:
  PiFiles app ↔ SQLite on the microSD via bind mount]** → `pifiles-ctl` over the Unix socket → USB `/srv/files`.
  Mark which parts are host and which are container.
- Add `docs/CONCEPTS.md`, one short paragraph each on how the project applies **containerization**, **reverse proxy**,
  **DNS**, **Tailscale (mesh VPN / NAT traversal)** and the **database**, plus the tradeoffs above (host networking,
  rslave, systemd-owned lifecycle). The course grades on explaining these, so write them for a reader who
  knows the concepts but not this code.
- Regenerate `pifiles-docs.zip` at the end.

---

## 6. Submission documentation (do this LAST, after sections 1–5 work)

This is the graded deliverable. It goes in a Google Drive folder with the video. Write it as
`submission/PiFiles-Documentation.md`, then export it to `.docx` and `.pdf` with pandoc
(`pandoc -o PiFiles-Documentation.docx`, using a reference doc if you need styling). Diagrams are Mermaid
sources rendered to PNG (`mmdc`, or ask the owner to render them if it isn't available) and embedded.

**Audience:** the course instructor. Assume they know cloud concepts but haven't seen this code. Write it
as a technical report, not a README. Describe **v2 as deployed**, and mention v1 only in a short "evolution" note.

### Required structure (these headings come from the brief; keep the order)

1. **Title page:** project name, course (ICE 415 – Professional Elective 5, Cloud Computing), instructor
   (Matthew Feri Tanutan), `[GROUP MEMBERS]`, date.
2. **Project overview, objectives, system description**
   - Write a neutral draft, but mark it `<!-- GROUP: rewrite in your own words -->`. The group has to own this section.
   - Objectives should be measurable (for example: reachable from any network without opening ports; files only on USB;
     no admin rights in the web app).
3. **System architecture and technology stack**
   - Diagram 1: deployment architecture, with host vs. container, microSD vs. USB, and the trust boundaries.
   - Diagram 2: request flow (sequence) for a sign-in and an upload.
   - Diagram 3: the drive control path (web → socket → `pifiles-ctl` → mount/eject).
   - Tech stack table: component, technology, version, role.
4. **Frontend, backend, database components:** one subsection each. For the database, include the schema, an ER
   diagram, what each table is for, and why SQLite (single-node, embedded, no extra service, kept on
   the microSD).
5. **Deployment process and home server configuration:** hardware list, OS, installer steps 1–9 explained,
   the generated config files (`compose.yaml`, systemd units, fstab line, udev rule, `pifiles.conf`) shown
   with short annotations. Use example values only: never a real UUID, tailnet name, email or password hash.
6. **Cloud computing and networking concepts applied:** containerization, reverse proxy (Tailscale Serve),
   DNS (MagicDNS and the TLS certificate), Tailscale (WireGuard mesh, NAT traversal, CGNAT, DERP relay fallback), database,
   and security in depth (the six layers). For each one, explain the concept, how PiFiles uses it, and what you chose
   and why (host networking, rslave propagation, systemd-owned lifecycle, no public tunnel).
   Mark it `<!-- GROUP: review and be ready to explain in the video -->`.
7. **Configuration procedures:** numbered steps with `[SCREENSHOT: …]` placeholders. Each placeholder says
   exactly what to capture and the command to run first. The owner fills these in on the Pi.
8. **Testing results:** taken from `TESTING.md`. Off-Pi results go in as recorded; "needs Pi" rows stay as
   `[RESULT: …]` placeholders. Give remote access from mobile data its own subsection, with screenshot placeholders.
9. **Limitations and future work,** stated honestly: single point of failure, flash drive wear, no public
   access by design, alpha-era Tailscale features avoided, and so on.
10. **AI use statement:** `[GROUP: complete after confirming with the instructor what AI use is permitted]`.
    The course syllabus requires acknowledging any authorized AI assistance. Don't write the content of
    this section and don't remove the placeholder.
11. **Appendix:** file layout (from `README.md`), `pifiles-ctl` command reference, the full schema.

### Rules
- Every claim about behaviour must match the code as it now stands. If code and docs disagree, fix the docs and
  flag it to the owner.
- Make placeholders greppable (`[SCREENSHOT:`, `[RESULT:`, `[GROUP`) and finish with a list of all of them
  for the owner.
- Tables and diagrams over long prose. Target 15–25 pages excluding the appendix.

---

## 7. Done means

- [ ] `tools/sync-installer.sh --check` passes (embedded == extracted).
- [ ] `bash -n` and `shellcheck` are clean on the installer; `python3 -m py_compile` passes on `server.py` and `pifiles-ctl`.
- [ ] `server.py` runs locally (outside Docker) against a temp dir with `PIFILES_REQUIRE_MOUNT=0`, and the
      off-Pi tests in `TESTING.md` pass.
- [ ] `docker build` succeeds. Build for `linux/arm64` with buildx if you're not on ARM, or note it if you can't.
- [ ] Docs and zip updated.
- [ ] `submission/PiFiles-Documentation.{md,docx,pdf}` built, with a list of every remaining placeholder.
- [ ] A short summary for the owner: what changed, what's still "needs Pi", and the exact install
      command for the upgrade (`bash setup-pifiles.sh --device /dev/sda --keep-data`).
