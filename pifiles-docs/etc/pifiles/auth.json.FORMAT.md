# /etc/pifiles/auth.json (not included: it holds your password hash)

Written by `sudo pifiles-passwd`. Owner root, group = your user, mode 640.
The password itself is never stored, only a salted PBKDF2-SHA256 hash:

```json
{
  "algo": "pbkdf2_sha256",
  "iterations": 600000,
  "salt": "<16 random bytes, base64>",
  "hash": "<32-byte derived key, base64>",
  "set": 1764500000
}
```

Changing the password (rewriting this file) signs out every device automatically.
