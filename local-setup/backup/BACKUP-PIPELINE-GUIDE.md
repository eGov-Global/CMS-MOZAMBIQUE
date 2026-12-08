# Building an off-site backup pipeline for a DIGIT server

This guide walks you through building, from scratch, a nightly backup of a DIGIT
server into an encrypted restic repository on a separate backup server. The
backup server can only reach the DIGIT server through a bastion host, which
opens a VPN only while the backup runs.

Follow the parts in order. Every command is run by hand, one at a time, and
each part ends with a test before you move on.

## What you will build
```mermaid
flowchart LR
    subgraph SITE["Backup site"]
        BS["Backup server<br/>cron + digit-backup-pull<br/>restic repository"]
        BA["Bastion<br/>digit-backup-vpn<br/>OpenVPN (on demand)"]
    end
    subgraph DC["DIGIT site"]
        DS["DIGIT server<br/>digit-backup-export<br/>Postgres · Mongo · MinIO · OpenBao · config"]
    end
    BS -- "SSH: up / down" --> BA
    BS -. "SSH through the bastion (ProxyJump)" .-> DS
    BA == "VPN tunnel, only during the backup" ==> DS
```

- **The DIGIT server stores nothing.** A small script, `digit-backup-export`,
  streams one item at a time (a database dump or a `tar` of a folder) to its
  output.
- **The backup server pulls.** Every night, `digit-backup-pull` asks the
  bastion to open the VPN, pulls the six items over SSH into restic, applies
  retention and closes the VPN.
- **The bastion only relays.** It passes the SSH connection through and stores
  nothing. SSH is encrypted end to end, so the bastion can't read the data.
- **Every account is locked down.** The backup server's key can only switch the
  VPN on or off on the bastion, and only run the export script on the DIGIT
  server.

### Names used in this guide

Replace these with your own values.

| Placeholder | Meaning |
|---|---|
| `<backup-server>` | The server that keeps the backups (Ubuntu) |
| `<bastion>` | The jump host, the only machine with the VPN (Ubuntu) |
| `<digit-server>` | The DIGIT server being backed up (Docker Compose stack in `/opt/digit`) |
| `digit-server` | The name the bastion uses for the DIGIT server, in its `/etc/hosts` |
| `<backup-server-ip>` | The backup server's address, as the bastion sees it |
| `<bastion-port>` | The bastion's SSH port |
| `<vpn>` | The OpenVPN profile name; the service becomes `openvpn-client@<vpn>` |
| `<vpn-subnet>` | The VPN's client subnet, for example `10.0.0.0/24` |
| `bastion-backup`, `remote-backup` | SSH names on the backup server for the bastion and the DIGIT server |

---

## Part 1: Measure what to back up (DIGIT server, read-only)

Before writing anything, find out where the data lives and how big it is.

1. Ask Docker where it keeps its data. It isn't always `/var/lib/docker`:

   ```bash
   docker info -f '{{.DockerRootDir}}'
   ```

2. Show the size of each named volume (use the folder from step 1):

   ```bash
   du -sh /opt/docker/volumes/*_data
   ```

   The prefix (`digit_`) is the Compose project name. Back up `postgres_data`,
   `novu_mongo_data`, `minio_data`, `openbao_data` and `mcp_postgres_data`. Skip
   monitoring and cache volumes (Prometheus, Loki, Tempo, Grafana, Gatus,
   ClamAV): they can be rebuilt.

3. List the databases and their sizes:

   ```bash
   docker exec docker-postgres psql -U egov -d egov -c "select datname, pg_size_pretty(pg_database_size(datname)) from pg_database where not datistemplate;"
   ```

4. List the data containers' names:

   ```bash
   docker ps --format '{{.Names}}' | grep -iE 'mongo|openbao|minio|postgres'
   ```

5. Check the size of the configuration folders, and what takes the space:

   ```bash
   du -sh /opt/digit /etc/nginx
   ```

   ```bash
   du -sh /opt/digit/* /opt/digit/.[!.]* | sort -h
   ```

   `.build` (UI build output), `otel` (the OpenTelemetry agent) and
   `configurator` come back with a deploy, so the backup leaves them out. Keep
   `.env` and `.openbao/init.json`: without OpenBao's keys, encrypted personal
   data in Postgres can't be read.

---

## Part 2: Write the export script (your workstation)

Write the scripts in a branch of the repository, so they are tracked in git.

```bash
git fetch origin develop
```

```bash
git worktree add -b tools/digit-backup ../cms-mozambique-backup origin/develop
```

```bash
cd ../cms-mozambique-backup && mkdir -p local-setup/backup
```

Create `local-setup/backup/digit-backup-export.sh`:

```bash
#!/usr/bin/env bash
# Streams ONE backup item of this DIGIT box to stdout, for the backup server to pull into restic.
set -euo pipefail

# Usage: digit-backup-export <item>
#   postgres      pg_dumpall of docker-postgres (all databases + users)
#   mcp-postgres  pg_dumpall of digit-mcp-postgres
#   mongo         mongodump archive of novu-mongo (Novu templates, subscribers)
#   minio         tar of the MinIO volume (complaint attachments)
#   openbao       tar of the OpenBao volume (secret storage)
#   config        tar of /opt/digit (incl. .env, .openbao/init.json) and /etc/nginx

# CONFIGURATION
DIR="${DIGIT_DIR:-/opt/digit}"
PROJ="$(basename "$DIR")"
PG="${PG_CONTAINER:-docker-postgres}"
DBU="${DB_USER:-egov}"
MCPPG="${MCP_PG_CONTAINER:-digit-mcp-postgres}"
MONGO="${MONGO_CONTAINER:-novu-mongo}"

# Ask Docker where a volume lives given $1
volume_dir() {
  docker volume inspect -f '{{.Mountpoint}}' "${PROJ}_$1"
}

# Copy live volumes (while they are still being used) : tar exits 1 if a file changes while it is read. Accept 1, fail on 2 (error).
tar_live() {
  tar --warning=no-file-changed -cf - "$@" || [ $? -eq 1 ]
}

case "${1:-}" in
postgres) docker exec "$PG" pg_dumpall -U "$DBU" ;;
mcp-postgres) docker exec "$MCPPG" sh -c 'pg_dumpall -U "${POSTGRES_USER:-postgres}"' ;;
mongo) docker exec "$MONGO" sh -c 'mongodump --quiet --archive --authenticationDatabase admin --username "$MONGO_INITDB_ROOT_USERNAME" --password "$MONGO_INITDB_ROOT_PASSWORD"' ;;
minio) tar_live -C "$(volume_dir minio_data)" . ;;
openbao) tar_live -C "$(volume_dir openbao_data)" . ;;
config) tar_live -C / --exclude="${DIR#/}/.build" --exclude="${DIR#/}/otel" --exclude="${DIR#/}/configurator" "${DIR#/}" etc/nginx ;;
*) echo "usage: digit-backup-export postgres|mcp-postgres|mongo|minio|openbao|config" >&2; exit 2 ;;
esac
```

How it works:

- **`set -euo pipefail`** stops at the first error (`-e`), treats unset
  variables as errors (`-u`) and makes a pipeline fail if any part fails.
- **`${NAME:-default}`** uses an environment variable when it's set and the
  default otherwise, so the same script fits another server.
- **`volume_dir`** asks Docker for a volume's folder, so the script works
  whatever Docker's data folder is.
- **`tar -cf -`** writes the archive to stdout: nothing is saved on the server.
  `tar_live` accepts exit code 1 (a file changed while it was read, normal on a
  live system) and fails on 2 (a real error).
- **The single quotes in `sh -c '…'`** make `$POSTGRES_USER` and the Mongo
  credentials expand *inside* the container, so no password is ever in the
  script.
- **`${DIR#/}`** removes the leading `/` (`opt/digit`), because tar stores paths
  without it and `--exclude` must match that form.
- **`*)`** refuses anything else with exit 2. Later, this is what limits the
  backup key to these six words.

Make it executable and commit it:

```bash
chmod +x local-setup/backup/digit-backup-export.sh
```

```bash
git add local-setup/backup/digit-backup-export.sh
```

```bash
git commit -m "backup: add digit-backup-export (streams one backup item to stdout)"
```

> **Mistakes to watch for.** `bash -n` (syntax check) catches none of these:
> - `#!usr/bin/env bash` without the first `/` gives "bad interpreter".
> - `{{.MountPoint}}` is wrong: Docker's field is `{{.Mountpoint}}`.
> - `"$POSTGRES_USER:-postgres"` without braces becomes the user `mcp:-postgres`.
> - A misspelt variable (`$MONOG_…`) is just empty, so the login fails.
> - `--excule` is an unknown option; `${DIR#}` (no `/`) silently stops the exclude matching.
> - `echo "usage…" exit 2 >&2` prints "exit 2" and returns 0. It needs `>&2; exit 2`.

---

## Part 3: Install and test the export script (DIGIT server)

Copy the script over and install it as a root-owned tool:

```bash
scp local-setup/backup/digit-backup-export.sh <digit-server>:/tmp/
```

```bash
sudo install -o root -g root -m 755 /tmp/digit-backup-export.sh /usr/local/sbin/digit-backup-export
```

```bash
rm /tmp/digit-backup-export.sh
```

`install` copies a file and sets its owner, group and permissions in one step.

Test every item. Count the bytes with `wc -c` (the data contains personal
information, so never print it), then check both exit codes:

```bash
sudo /usr/local/sbin/digit-backup-export postgres | wc -c
```

```bash
echo "${PIPESTATUS[@]}"
```

Expect a size close to the measurements of Part 1, and `0 0`. Repeat for
`mcp-postgres`, `mongo`, `minio`, `openbao` and `config`.

Check that the important files are in the config archive. This lists names
only:

```bash
sudo /usr/local/sbin/digit-backup-export config | tar -tf - | grep -E 'opt/digit/\.env$|\.openbao/init\.json$|etc/nginx/nginx\.conf$'
```

Check that anything else is refused:

```bash
sudo /usr/local/sbin/digit-backup-export hello
```

```bash
echo $?
```

Expect the usage line and `2`.

---

## Part 4: Prepare the backup server

### 4.1 Install restic

Ubuntu's own restic package is too old: the pull script needs
`--stdin-from-command` (restic 0.17 or later). Install the official release and
verify it:

```bash
uname -m
```

```bash
mkdir ~/restic-0.20.0
```

```bash
cd ~/restic-0.20.0
```

```bash
curl -LO https://github.com/restic/restic/releases/download/v0.20.0/restic_0.20.0_linux_amd64.bz2
```

```bash
curl -LO https://github.com/restic/restic/releases/download/v0.20.0/SHA256SUMS
```

```bash
sha256sum --check --ignore-missing SHA256SUMS
```

Continue only if it prints `restic_0.20.0_linux_amd64.bz2: OK`.

```bash
bunzip2 restic_0.20.0_linux_amd64.bz2
```

```bash
sudo install -o root -g root -m 755 restic_0.20.0_linux_amd64 /usr/local/bin/restic
```

```bash
restic version
```

### 4.2 Give the backups their own disk

If backups ever fill `/`, the server stops working. Use a separate LVM volume
instead. Check for unassigned space:

```bash
df -h
```

```bash
sudo vgs
```

If `VFree` is large enough, create, format and mount a volume (it can be grown
later without unmounting):

```bash
sudo lvcreate -n backup -L 200G ubuntu-vg
```

```bash
sudo mkfs.ext4 -L backup /dev/ubuntu-vg/backup
```

```bash
sudo mkdir /srv/backup
```

Add this line to `/etc/fstab` (`nofail` lets the server still boot if this disk
has a problem):

```
/dev/ubuntu-vg/backup  /srv/backup  ext4  defaults,nofail  0  2
```

Check `/etc/fstab` before using it, reload systemd's copy, then mount:

```bash
sudo findmnt --verify
```

```bash
sudo systemctl daemon-reload
```

```bash
sudo mount /srv/backup
```

```bash
df -h /srv/backup
```

```bash
sudo chmod 700 /srv/backup
```

### 4.3 Create the encrypted repository

Keep the settings in a root-only folder:

```bash
sudo install -d -o root -g root -m 700 /etc/digit-backup
```

Create the password file empty and private *before* writing the secret, then
fill it with a random password without printing it:

```bash
sudo install -o root -g root -m 600 /dev/null /etc/digit-backup/remote.restic-pass
```

```bash
openssl rand -base64 32 | sudo tee /etc/digit-backup/remote.restic-pass > /dev/null
```

Show it once and save it in your team's password manager. **Without it, the
backups can't be opened, and it can't be recovered.**

```bash
sudo cat /etc/digit-backup/remote.restic-pass
```

restic has no configuration file. It reads its settings from environment
variables, so put them in a small file, `/etc/digit-backup/falacidadao.env`:

```bash
RESTIC_REPOSITORY=/srv/backup/restic/falacidadao
RESTIC_PASSWORD_FILE=/etc/digit-backup/remote.restic-pass
```

Create the repository:

```bash
sudo restic init --repo /srv/backup/restic/falacidadao --password-file /etc/digit-backup/remote.restic-pass
```

### 4.4 Create the SSH key

The nightly job runs as root, without anyone to type a passphrase. The limits
on the bastion and on the DIGIT server (Part 6) protect the key instead.

```bash
sudo ssh-keygen -t ed25519 -N '' -C 'digit-backup' -f /root/.ssh/digit-backup
```

---

## Part 5: The on-demand VPN (bastion)

The VPN runs on the bastion as a systemd service that is **not** started at
boot. Only the backup job switches it on, and back off.

### 5.1 Install the VPN profile

```bash
sudo apt install -y openvpn
```

Copy your OpenVPN profile (`.ovpn`) to the bastion, then move it into
OpenVPN's client folder, readable by root only. The file name (`<vpn>.conf`)
gives the service its name, `openvpn-client@<vpn>`:

```bash
sudo install -o root -g root -m 600 /tmp/<vpn>.ovpn /etc/openvpn/client/<vpn>.conf
```

```bash
rm /tmp/<vpn>.ovpn
```

Create the login file empty and private, then write **exactly two lines**: the
user name and the password. An extra empty line makes the server answer
`AUTH_FAILED`.

```bash
sudo install -o root -g root -m 600 /dev/null /etc/openvpn/client/<vpn>.auth
```

```bash
sudo nvim /etc/openvpn/client/<vpn>.auth
```

In `/etc/openvpn/client/<vpn>.conf`, point `auth-user-pass` at that file:

```
auth-user-pass /etc/openvpn/client/<vpn>.auth
```

Test it, look at the routes, test the path to the DIGIT server, and stop it:

```bash
sudo systemctl start openvpn-client@<vpn>
```

```bash
ip route show dev tun0
```

```bash
nc -zv <digit-server-ip> 22
```

```bash
sudo systemctl stop openvpn-client@<vpn>
```

> **Watch out:** `systemctl start` returns success even when the VPN login is
> refused. Check `systemctl status openvpn-client@<vpn>` for `AUTH_FAILED`.
> Also, the VPN may allow **one session per user**: if the same account is
> connected elsewhere, the two sessions push each other off. Use a dedicated
> account for the bastion.

### 5.2 The VPN script

Create `local-setup/backup/digit-backup-vpn.sh` in the branch:

```bash
#!/usr/bin/env bash
# Starts or stops the bastion's on-demand VPN for the nightly backup pull.
set -euo pipefail

# Usage: digit-backup-vpn up|down

# The VPN's systemd unit is named on the bastion only, in a root-only file (not in git).
. /etc/digit-backup/vpn.env
: "${VPN_UNIT:?VPN_UNIT must be set in /etc/digit-backup/vpn.env}"

case "${1:-}" in
up)
  systemctl start "$VPN_UNIT"
  # systemctl returns 0 even when the VPN login is refused, so check the service is really running.
  systemctl is-active --quiet "$VPN_UNIT" || {
    echo "VPN did not come up" >&2
    exit 1
  }
  ;;
down) systemctl stop "$VPN_UNIT" ;;
*)
  echo "usage: digit-backup-vpn up|down" >&2
  exit 2
  ;;
esac
```

- **The service name comes from a root-only file on the bastion,** never from
  git or from the caller. The script runs as root, so a caller who could choose
  the name could stop any service.
- **`systemctl is-active`** catches the refused-login case that
  `systemctl start` doesn't report.

Make it executable, commit it, copy it to the bastion and install it:

```bash
chmod +x local-setup/backup/digit-backup-vpn.sh
```

```bash
git add local-setup/backup/digit-backup-vpn.sh && git commit -m "backup: add digit-backup-vpn (on-demand VPN up/down on the bastion)"
```

```bash
scp -P <bastion-port> local-setup/backup/digit-backup-vpn.sh <bastion>:/tmp/
```

On the bastion:

```bash
sudo install -o root -g root -m 755 /tmp/digit-backup-vpn.sh /usr/local/sbin/digit-backup-vpn
```

```bash
rm /tmp/digit-backup-vpn.sh
```

```bash
sudo install -d -o root -g root -m 700 /etc/digit-backup
```

Create `/etc/digit-backup/vpn.env` with one line:

```bash
VPN_UNIT=openvpn-client@<vpn>
```

Test both directions:

```bash
sudo /usr/local/sbin/digit-backup-vpn up
```

```bash
sudo /usr/local/sbin/digit-backup-vpn down
```

Each should print nothing and exit 0. After `down`, `tun0` is gone.

---

## Part 6: Locked-down accounts

The backup server's key is installed in two places, with different limits.

| Where | Account | The key can only… |
|---|---|---|
| Bastion | `digitbackup` | run `digit-backup-vpn up` or `down`, and forward to `digit-server:22` |
| DIGIT server | `digitbackup` | run `digit-backup-export <item>` for the six items |

### 6.1 Bastion

Give the DIGIT server a name the bastion can resolve. Add a line to the
bastion's `/etc/hosts`:

```
<digit-server-ip>  digit-server
```

Create the account. It has no password; `/bin/sh` is only there because SSH
runs the forced command through the user's shell.

```bash
sudo useradd --system --create-home --shell /bin/sh digitbackup
```

Allow exactly two commands as root. `visudo` refuses to save a broken rule:

```bash
sudo visudo -f /etc/sudoers.d/digit-backup
```

```
digitbackup ALL=(root) NOPASSWD: /usr/local/sbin/digit-backup-vpn up, /usr/local/sbin/digit-backup-vpn down
```

```bash
sudo -l -U digitbackup
```

Create the `.ssh` folder, then the key file. On the backup server, show the
**public** key and copy it exactly; don't retype it:

```bash
sudo cat /root/.ssh/digit-backup.pub
```

On the bastion:

```bash
sudo install -d -o digitbackup -g digitbackup -m 700 ~digitbackup/.ssh
```

```bash
sudo nvim ~digitbackup/.ssh/authorized_keys
```

Write **one line**: the options, a space, then the public key:

```
from="<backup-server-ip>",restrict,port-forwarding,permitopen="digit-server:22",command="sudo -n /usr/local/sbin/digit-backup-vpn \"$SSH_ORIGINAL_COMMAND\"" ssh-ed25519 AAAA… digit-backup
```

| Option | Effect |
|---|---|
| `from=` | The key works only from the backup server. It must be an IP: host names only match if sshd does reverse DNS, which is off by default |
| `restrict` | Turns off everything: terminal, forwarding, agent, X11 |
| `port-forwarding` + `permitopen=` | Turns forwarding back on, but only to `digit-server:22`. The name is compared as text, so it must equal the `HostName` used on the backup server |
| `command=` | Whatever is requested, only this runs. The requested word arrives in `$SSH_ORIGINAL_COMMAND`; `sudo -n` fails instead of asking for a password |

Compare fingerprints. Both sides must print the same `SHA256:…`:

```bash
sudo ssh-keygen -lf ~digitbackup/.ssh/authorized_keys
```

```bash
sudo ssh-keygen -lf /root/.ssh/digit-backup.pub
```

> "is not a public key file" means the line is broken: usually a retyped
> character or a line break. sshd then refuses the key without logging why.

### 6.2 DIGIT server

The same pattern, limited to the export script. The connection arrives from
the bastion's VPN address, so `from=` names the VPN subnet:

```bash
sudo useradd --system --create-home --shell /bin/sh digitbackup
```

```bash
sudo visudo -f /etc/sudoers.d/digit-backup
```

```
digitbackup ALL=(root) NOPASSWD: /usr/local/sbin/digit-backup-export postgres, /usr/local/sbin/digit-backup-export mcp-postgres, /usr/local/sbin/digit-backup-export mongo, /usr/local/sbin/digit-backup-export minio, /usr/local/sbin/digit-backup-export openbao, /usr/local/sbin/digit-backup-export config
```

```bash
sudo install -d -o digitbackup -g digitbackup -m 700 ~digitbackup/.ssh
```

`~digitbackup/.ssh/authorized_keys`:

```
from="<vpn-subnet>",restrict,command="sudo -n /usr/local/sbin/digit-backup-export \"$SSH_ORIGINAL_COMMAND\"" ssh-ed25519 AAAA… digit-backup
```

```bash
ssh-keygen -lf ~digitbackup/.ssh/authorized_keys
```

On servers with SELinux (a `.` after the permissions in `ls -l`), reset the
labels so sshd is allowed to read the file:

```bash
sudo restorecon -Rv ~digitbackup/.ssh
```

---

## Part 7: SSH from the backup server

Create `/root/.ssh/config` on the backup server:

```
Host bastion-backup
  HostName <bastion>
  Port <bastion-port>
  User digitbackup
  IdentityFile /root/.ssh/digit-backup
  IdentitiesOnly yes
  BatchMode yes

Host remote-backup
  HostName digit-server
  User digitbackup
  IdentityFile /root/.ssh/digit-backup
  IdentitiesOnly yes
  ProxyJump bastion-backup
  BatchMode yes
```

- **`HostName digit-server`** isn't resolved by the backup server: it's passed
  to the bastion, which looks it up in its own `/etc/hosts`.
- **`IdentitiesOnly yes`** offers only this key, so the bastion doesn't lock the
  account out after other keys fail.
- **`BatchMode yes`** never prompts, so a problem at night fails clearly
  instead of hanging.

Make the first connection to each host by hand, so you can confirm its
identity. On the bastion and on the DIGIT server, show the host fingerprint:

```bash
ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub
```

On the backup server, switch the VPN on and pull one item. When SSH shows the
fingerprint, type `yes` only if it matches:

```bash
sudo ssh -o BatchMode=no bastion-backup up
```

```bash
sudo ssh -o BatchMode=no remote-backup postgres | wc -c
```

`wc -c` prints only at the end, so on a slow link this looks frozen while it
works.

Check that nothing else is allowed, then switch the VPN off:

```bash
sudo ssh bastion-backup id
```

```bash
sudo ssh remote-backup id
```

Both must answer `sudo: a password is required`.

```bash
sudo ssh bastion-backup down
```

---

## Part 8: The pull script (backup server)

Create `local-setup/backup/digit-backup-pull.sh` in the branch:

```bash
#!/usr/bin/env bash
# Nightly pull of one DIGIT server into restic, through the bastion's on-demand VPN.
set -euo pipefail

# Usage: digit-backup-pull <server>   (a Host in /root/.ssh/config, e.g. remote-backup)
SERVER="${1:?usage: digit-backup-pull <server>}"

# Repository and password file: RESTIC_REPOSITORY, RESTIC_PASSWORD_FILE (root-only, not in git).
set -a
. /etc/digit-backup/falacidadao.env
set +a

BASTION=bastion-backup

# Whatever happens next, switch the VPN off when the script ends.
trap 'ssh "$BASTION" down || true' EXIT
ssh "$BASTION" up

# Pull one item into restic. Up to 3 tries, 15 s apart: the first connection
# right after the VPN comes up can time out.
pull_item() {
  for try in 1 2 3; do
    restic backup --host "$SERVER" --tag "$1" --stdin-filename "$1" \
      --stdin-from-command -- ssh "$SERVER" "$1" && return 0
    echo "try $try failed for $1" >&2
    sleep 15
  done
  return 1
}

failed=0
for item in postgres mcp-postgres mongo minio openbao config; do
  echo "== $item"
  pull_item "$item" || {
    echo "FAILED: $item" >&2
    failed=1
  }
done

# Retention per server and item: keep 7 daily and 4 weekly snapshots, delete the rest.
restic forget --host "$SERVER" --keep-daily 7 --keep-weekly 4 --prune

exit "$failed"
```

- **`set -a`** exports the variables read from the settings file, because
  restic is a separate program and only sees exported variables.
- **`trap … EXIT`** switches the VPN off whenever the script ends, even after
  an error.
- **`--stdin-from-command`** makes restic run the SSH command itself and
  **discard the snapshot if it fails**, so a broken pull never looks like a good
  backup.
- **`--host` and `--tag`** label each snapshot with the server and the item.
- **`pull_item`** retries: right after the VPN comes up, the first connection
  often fails with "Connection timed out" or "Network is unreachable".
- **One failed item doesn't stop the others.** The script reports `FAILED:` and
  exits 1 at the end.
- **`forget --prune`** keeps the newest snapshot of each of the last 7 days and
  4 weeks, per item, and deletes data nothing else needs.

Make it executable, commit it, copy it through the bastion and install it:

```bash
chmod +x local-setup/backup/digit-backup-pull.sh
```

```bash
git add local-setup/backup/digit-backup-pull.sh && git commit -m "backup: add digit-backup-pull (nightly restic pull through the bastion VPN)"
```

```bash
scp -J <you>@<bastion>:<bastion-port> local-setup/backup/digit-backup-pull.sh <you>@<backup-server>:/tmp/
```

```bash
sudo install -o root -g root -m 755 /tmp/digit-backup-pull.sh /usr/local/sbin/digit-backup-pull
```

```bash
rm /tmp/digit-backup-pull.sh
```

Run it by hand inside `tmux`, so it survives a dropped connection:

```bash
tmux new -s backup
```

```bash
sudo /usr/local/sbin/digit-backup-pull remote-backup
```

```bash
echo $?
```

Expect six `snapshot … saved` lines and exit 0. Run it a second time: thanks to
deduplication and compression, "stored" should be only a few MB.

```bash
sudo restic --repo /srv/backup/restic/falacidadao --password-file /etc/digit-backup/remote.restic-pass snapshots
```

---

## Part 9: Schedule it (backup server)

Check the server's time zone. Cron uses it:

```bash
timedatectl
```

Create `/etc/cron.d/digit-backup`. The times below are UTC; 23:00 UTC is 01:00
at UTC+2. End the file with a newline: cron ignores a last line without one.

```
# DIGIT backups (times are UTC). Log: /var/log/digit-backup.log
SHELL=/bin/sh
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

# Every night: pull the DIGIT server
0 23 * * *  root  /usr/local/sbin/digit-backup-pull remote-backup >> /var/log/digit-backup.log 2>&1

# Sunday: read back all stored data to prove it is intact
0 3 * * 0   root  sh -c 'set -a; . /etc/digit-backup/falacidadao.env; restic check --read-data' >> /var/log/digit-backup.log 2>&1
```

```bash
ls -l /etc/cron.d/digit-backup
```

It must be `-rw-r--r-- root root`. To prove cron really runs the job in its
bare environment, set the pull line to a time three minutes ahead
(`date -u +%H:%M`), wait, then check:

```bash
grep -E '^== |FAILED|failed for|snapshot .* saved' /var/log/digit-backup.log
```

Put the nightly time back afterwards.

---

## Part 10: Operating the backups

Load the repository settings in a root shell before running restic by hand:

```bash
sudo -i
```

```bash
set -a; . /etc/digit-backup/falacidadao.env; set +a
```

| Task | Command |
|---|---|
| List snapshots | `restic snapshots --host remote-backup` |
| Run a backup now | `/usr/local/sbin/digit-backup-pull remote-backup` |
| Check the repository | `restic check --read-data` |
| Repository size | `restic stats --mode raw-data` |
| Last night's result | `grep -E 'FAILED\|snapshot .* saved' /var/log/digit-backup.log \| tail -8` |

### Restoring

Each snapshot holds one item, so always filter by tag:

```bash
restic dump --host remote-backup --tag postgres latest /postgres > postgres.sql
```

```bash
restic dump --host remote-backup --tag minio latest /minio | tar -xf - -C /restore/minio
```

- **Postgres:** `postgres.sql` is a `pg_dumpall` script. Load it into an empty
  Postgres 16 with `psql -U egov -f postgres.sql postgres`.
- **Mongo:** pipe `restic dump … /mongo` into `mongorestore --archive`.
- **MinIO, OpenBao, config:** they are `tar` archives. Unpack into an empty
  folder, then copy back what you need.

Test a restore regularly into a throwaway database. A backup only counts once
a restore from it has worked.

---

## Things to remember

- **One VPN session per user.** If the bastion's VPN account is used anywhere
  else at night, the backup fails. Give the bastion its own account.
- **Keep the restic password safe.** Without it, every backup is unreadable.
- **If a name is pointed at a different server,** remove the old host key on
  the backup server (`sudo ssh-keygen -R digit-server`) and confirm the new
  fingerprint by hand once.
- **Never retype keys.** Copy them, and compare fingerprints with
  `ssh-keygen -lf`.
- **Grow the backup volume** when needed with
  `sudo lvextend -r -L +50G /dev/ubuntu-vg/backup`; `-r` resizes the filesystem
  too.
