# FabLab Fort Smith off-site backup

Members can keep an encrypted copy of the lab's backups on a machine of their own. This repo holds
the one script that sets that up, on the member's side and on the lab's side.

The copy is one-way, and it is set up so that clearing the backup directory at the lab does not
clear the members' copies.

## What a contributor holds

- **Ciphertext only.** Each backup is encrypted with [age](https://age-encryption.org) before it
  leaves the machine it was taken on, then stored in a [restic](https://restic.net) repository,
  which is encrypted again. Neither key is ever on a contributor's machine.
- **A folder that only grows.** Your copy ignores the lab's deletions on purpose, including the
  routine pruning of old backups. Give it a directory of its own, ideally on its own volume or
  under a quota.
- **No open ports and no account.** [Syncthing](https://syncthing.net) makes the connection.

## Why one-way sync is not enough

A Syncthing "Receive Only" folder still applies deletions and overwrites that come from the sender.
Left at that, wiping the lab's copy would wipe yours. The script sets three things on your side,
where the lab cannot undo them:

| Setting | What it stops |
|---|---|
| Ignore Delete | deletions sent by the lab |
| Simple file versioning, 100000 versions, never cleaned out | overwrites: every old version is kept in `.stversions` |
| Receive Only | anything on your machine flowing back to the lab |

Syncthing's documentation discourages Ignore Delete for ordinary folders. It is used here on
purpose, on a folder that only receives and is never edited by hand.

## Set up as a contributor

You need `bash`, `curl` and Syncthing running as your own user, with the `syncthing` command on
your PATH. For a non-default port, set `SYNCTHING_URL`. For Syncthing in Docker, set
`SYNCTHING_URL` and `SYNCTHING_API_KEY`, and mount the directory at the **same absolute path**
inside the container as on the host: the script checks the path where it runs, and Syncthing
resolves it where it runs.

1. Download `offsite-sync.sh` and `SHA256SUMS` from the
   [latest release](https://github.com/FabLab-Fort-Smith/offsite-backup/releases/latest), check it,
   and read it. It is one file.
   ```bash
   sha256sum -c SHA256SUMS        # macOS: shasum -a 256 -c SHA256SUMS
   ```
2. Run it with the lab's Syncthing device ID and an **absolute** path:
   ```bash
   bash offsite-sync.sh contributor \
     --lab-id NKGJ3R7-VPS2KIV-V4YJANN-7R44BWE-BZWBKZJ-FSZHCJL-CP7S57T-VOOFIQT \
     --path /path/to/dedicated/dir
   ```
   It prints a `PASS` line for each protection, then your own device ID.
3. Post that device ID in the FabLab Fort Smith Discord and ask to be added. A lab admin shares
   the folder with you, and it starts filling.

The lab's device ID is not a secret. Knowing it gives no access: nothing syncs until the lab adds
your device.

Do not accept the share from the Syncthing pop-up instead. That creates the folder without the
protections.

### Windows, or the macOS app

The script needs `bash` and the `syncthing` command on your PATH. Without them, do it in the web
UI, in this order:

1. Add the lab's device, `NKGJ3R7-VPS2KIV-V4YJANN-7R44BWE-BZWBKZJ-FSZHCJL-CP7S57T-VOOFIQT`.
2. Add a folder with ID `fablab-offsite`, type **Receive Only**, shared with the lab's device.
   Under File Versioning choose **Simple**, Keep Versions `100000`, Clean Out After `0`.
3. Actions > Advanced > Folders > the folder with ID `fablab-offsite` > tick **Ignore Delete**.

### Afterwards

- `bash offsite-sync.sh verify` re-checks the settings at any time.
- Re-running `contributor` with the same `--path` is safe. It refuses a different path, because
  that would point the folder at a new empty directory and strand what you have kept. To move the
  copy: stop Syncthing, move the directory, start Syncthing, re-run with the new path.
- Turning Ignore Delete off applies every deletion it had been ignoring. The versioning moves
  those files into `.stversions`.
- Do not edit or tidy the folder by hand.

## How the lab checks a copy

The lab cannot see your settings, but it can see their effect. When the lab deletes a file and
your machine keeps it, Syncthing on the lab's side reports that your device is still holding a
deleted item. `offsite-sync.sh lab-check` reads that for every contributor.

## For lab admins

The same script has the lab's side:

```bash
offsite-sync.sh lab-folder --path <restic repo directory>   # once: share the repo, send only
offsite-sync.sh lab-add --device-id <ID> --name <who>       # per contributor
offsite-sync.sh lab-check                                   # who is provably protected
```

`lab-check` reports each contributor as:

- `PROTECTED`: connected, their folder is live, and they are holding items the lab has deleted.
- `NO PROOF`: connected, but holding nothing the lab deleted. Either nothing has been deleted
  since they joined, or they are applying deletions.
- `UNKNOWN`: offline, or their folder is paused or not shared.

## Tests

```bash
bash offsite-sync.test.sh     # offline; curl is mocked
shellcheck offsite-sync.sh offsite-sync.test.sh
```
