# /run/pifiles-ctl.sock (not a file you keep: created at boot)

The private socket the web app uses to ask `pifiles-ctl` (running as root) for one of
a fixed list of actions: status, mount, eject, off, stop, restart, backup, log, applog.
Created by etc/systemd/system/pifiles-ctl.socket: owner root, group = your user, mode 660.
