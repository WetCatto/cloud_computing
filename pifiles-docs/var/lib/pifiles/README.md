# /var/lib/pifiles (not included: live sign-in sessions)

`sessions.json` holds active sign-ins. Created by systemd (StateDirectory=pifiles),
mode 700, owned by the app's user. Only a SHA-256 of each session token is stored,
so the file can't be used to sign in:

```json
{ "<sha256 of token>": { "exp": 1767100000, "ip": "100.80.1.2", "created": 1764500000 } }
```

"Keep me signed in" sessions last 30 days, others 12 hours.
`pifiles-ctl` or the web page's "Sign out all devices" empties it.
