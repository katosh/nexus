# secrets/

Local secrets the nexus's services use: TLS certificates and keys, hashed
login passwords, and the like. **Everything here except this README and
`.gitignore` is git-ignored. Never commit, upload, paste or print the
contents of anything here.** Refer to a secret by its PATH only.

This file is a generic template, and it ships to the public mirror. Keep
anything specific to you (your name, where a key came from, paths in your
home directory) out of it: that goes in `PROVENANCE.md`, below.

## Layout

```
secrets/
  README.md          this template (tracked)
  .gitignore         ignores everything but the two tracked files (tracked)
  PROVENANCE.md      YOUR local provenance table (ignored, mode 600)
  <service>/         one directory per consumer, mode 700
    <name>           one file per secret, mode 600
```

- Directory modes are 700 and file modes 600: nothing here may grant any
  group or other bit. `monitor/secret-path.sh` refuses anything looser.
- **Name the subdirectory after the consumer**, normally the stem of its
  `monitor/services.registry` row (`jupyter`, …).
- **One copy of a key shared by several consumers** is a relative symlink
  inside this tree, for example `webapp/tls-key.pem -> ../jupyter/tls-key.pem`.
  A symlink that points OUTSIDE `secrets/` is refused.
- For TLS, the conventional names are `tls-cert.pem` and `tls-key.pem`.

## Using a secret from a service

Resolve the path. Never hard-code it:

```bash
cert=$("$NEXUS_ROOT"/monitor/secret-path.sh jupyter tls-cert.pem) || exit $?
key=$("$NEXUS_ROOT"/monitor/secret-path.sh jupyter tls-key.pem)   || exit $?
```

The resolver prints the absolute path (under the PRIMARY nexus root, even
when called from a clone under `work/`) and fails closed: rc 3 missing,
rc 4 loose permissions, rc 5 wrong owner/kind or a symlink leaving the tree.
Let that rc be the service's exit status, so a broken secret restart-loops
loudly instead of silently degrading to plain HTTP.

Checking a certificate without exposing anything secret:

```bash
openssl x509 -in "$cert" -noout -subject -enddate -fingerprint -sha256
openssl pkey -in "$key" -noout && echo "key opens"
```

Never run `openssl x509 -text` into a log, and never `cat` a key.

## Provenance

Record where each secret came from, when it was copied, and when it
expires, in `secrets/PROVENANCE.md` (ignored, `chmod 600`):

| Path | What | Source | Expires |
|---|---|---|---|
| `<service>/tls-cert.pem` | TLS certificate | where the original lives | yyyy-mm-dd |

## Guarantees

- `secrets/.gitignore` and a root `.gitignore` entry both ignore this tree.
- `monitor/secrets-guard.sh` (run by the `leak-screen` CI workflow) fails any
  PR that TRACKS a path under `secrets/` other than this README and
  `.gitignore`, including one added with `git add -f`. If a secret was ever
  pushed, untracking it is not enough: rotate it, because history keeps it.
