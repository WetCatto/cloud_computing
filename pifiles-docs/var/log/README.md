# Logs (not included: they're created while PiFiles runs)

| File | What's in it | How to read it |
|---|---|---|
| /var/log/pifiles-ctl.log | Every control action (terminal or web), each command it ran, its output and result. Rotates to .1 at 1 MB. | `pifiles-ctl log` |
| /var/log/pifiles-backup.log | One line per nightly backup | `tail /var/log/pifiles-backup.log` |
| systemd journal, unit pifiles | The app's own log: sign-ins, wrong passwords, refused accounts, errors | `pifiles-ctl applog` |
