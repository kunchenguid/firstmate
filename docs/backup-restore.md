# Back up and restore

Firstmate has no built-in backup or restore command.
Its code comes from Git, but your records and settings are private, gitignored files that exist only on your computer.
This page explains how to save them and bring them back.

## What to back up

| Path | What it holds | Back it up? |
| --- | --- | --- |
| `data/` | Tasks, preferences, learned notes, project list, reports | Yes, this is the most important folder |
| `config/` | Local settings, which can include tokens | Yes |
| `.env` | Optional credentials | Yes, if it exists |
| `projects/` | Project clones | Not if every commit is pushed; see [Local-only projects](#local-only-projects) |
| `state/` | Records of running workers and sessions | No, it describes processes that will not exist after a restore |

If your backlog uses a storage backend other than the default `data/backlog.md`, back up that storage too.
[Backlog backend](configuration.md#backlog-backend-taskstoml--configbacklog-backend) explains how to tell.

## Back up

1. Let active work finish, then close firstmate, because its files can change while it runs.
2. Run the remaining commands from your firstmate folder.
   List project work that exists only on this computer, and push anything it prints:

   ```sh
   for d in projects/*/; do
     echo "== $d"
     git -C "$d" status --short
     git -C "$d" log --branches --not --remotes --oneline
   done
   ```

3. Save each project's Git address, because `data/projects.md` does not record it:

   ```sh
   for d in projects/*/; do
     printf '%s %s\n' "$(basename "$d")" "$(git -C "$d" remote get-url origin 2>/dev/null)"
   done > data/project-remotes.txt
   ```

4. Create the backup so that only your user can read it:

   ```sh
   (umask 077 && tar -czf ~/firstmate-backup.tar.gz data config $(ls -d .env 2>/dev/null))
   ```

5. Copy the file to another device.
   It can contain credentials and private reports, so encrypt it before you put it in shared or cloud storage.

## Restore

1. Install firstmate's tools and sign in to your Git host and agent again.
   The backup does not contain those logins.
2. Clone firstmate to the same path as before if you can, because some saved records contain full paths:

   ```sh
   git clone https://github.com/kunchenguid/firstmate.git <your-firstmate-folder>
   ```

3. Extract the backup before you start firstmate for the first time.
   If that folder already has its own records, follow [Restore over existing data](#restore-over-existing-data) first.

   ```sh
   tar -xzf ~/firstmate-backup.tar.gz -C <your-firstmate-folder>
   ```

4. Clone each project from `data/project-remotes.txt` into `projects/`, using the same folder name.
   For projects that ship through no-mistakes, run `no-mistakes init` inside the clone.
5. Start firstmate and ask "what's in the works?".
   Your tasks and preferences should be back.

## Restore over existing data

Do not extract a backup on top of existing records.
Files with the same name are overwritten, other files stay, and you end up with a mix of two histories.
Keep one side whole instead:

1. Finish or stop active work, push it, and close firstmate.
2. From your firstmate folder, move the existing records out of the way.
   Keep them outside the folder so that Git does not see them as new files:

   ```sh
   old=~/firstmate-before-restore-$(date +%Y%m%d-%H%M%S)
   (umask 077 && mkdir "$old")
   for p in data config state .env; do
     if [ -e "$p" ]; then mv "$p" "$old/"; fi
   done
   ```

3. Extract the backup and start firstmate.
4. Ask firstmate to compare the old folder with the restored records and list what is missing.
   Approve what it should add back, such as newer tasks, preferences or notes.
5. Delete the old folder only when you are sure you no longer need it.

When both sides changed the same record, the newer one is usually right, but check preferences and permissions yourself.
To undo the restore, close firstmate and move the old folder's contents back in place of the restored ones.

## Local-only projects

A project with no remote exists only on your computer.
Add its folder to the `tar` command, for example `projects/my-notes`, or it will be lost.

## Second mates

Each second mate has its own home with its own `data/` and `config/`.
Its home also holds two hidden identity files, `.fm-secondmate-home` and `.fm-secondmate-parent`.
Add the ones that exist to that home's `tar` command, because firstmate does not recognize the home without them.
`data/secondmates.md` lists where each home is.
Back up every home separately, and see [remote second mates](remote-secondmates.md) for homes on other computers.

## What is not covered

- Work that was still running when you made the backup.
- Data that your projects store outside the firstmate folder.
- [Record export](configuration.md#record-export-configrecord-export-root), which copies selected records for other tools and is not a full backup.
