# Backup and restore

## What is backed up today

The Supabase organization is on the **Free plan**, which has no automatic backups. Instead, the
**Nightly backup** workflow (`.github/workflows/nightly-backup.yml`) runs at 02:00 Bangkok time:

- dumps roles, schema and data of eGRC-sg with the Supabase CLI,
- copies the `egrc-files` Storage bucket if Storage keys are set,
- encrypts everything with `age` to the backup public key, deletes the plain copy,
- keeps the encrypted file as a workflow artifact for 30 days.

The repository is public, so any signed-in GitHub user can download the encrypted file. Only the
holder of the age **private** key can open it, so keep that key safe and offline.

## Set up the nightly backup (once)

1. On a trusted computer install age (`brew install age` on a Mac) and make a key pair:
   `age-keygen -o egrc-backup-key.txt`. It prints the public key, which starts with `age1`.
2. Store `egrc-backup-key.txt` in your password manager, then delete the file. Without it no
   backup can be opened. Give a second admin a copy so you are not the only one.
3. In Supabase open **Connect → Session pooler**, copy the connection string and put the database
   password in it. (Reset the password in Project Settings → Database if nobody has it.)
4. In GitHub open **Settings → Secrets and variables → Actions → New repository secret** and add
   `SUPABASE_DB_URL` (the string from step 3) and `BACKUP_AGE_RECIPIENT` (the `age1...` public key).
5. Optional, for uploaded files: in Supabase **Storage → S3 Connection** create an access key and
   add `STORAGE_S3_ACCESS_KEY_ID` and `STORAGE_S3_SECRET_ACCESS_KEY` the same way. Supabase cannot
   limit these keys to one bucket or to reading only: they can read and change every Storage file and
   skip the access rules. Keep them only in these secrets, name the key "nightly-backup" so it is easy
   to find, and revoke it in the same screen if it may have leaked.
6. In GitHub **Actions → Nightly backup → Run workflow** once, and check it ends green.

If a night fails, GitHub emails the repository owner.

## Restore from a nightly backup

1. In GitHub **Actions → Nightly backup**, open the run you want and download its artifact.
2. Unzip it, then decrypt: `age -d -i egrc-backup-key.txt egrc-sg-YYYYMMDD-HHMM.tar.gz.age | tar -xzf -`
3. Load it into a new Supabase project (or the existing one after a decision to overwrite):
   `psql "$NEW_DB_URL" -f backup/roles.sql`, then `-f backup/schema.sql`, then
   `psql "$NEW_DB_URL" -c "SET session_replication_role = replica" -f backup/data.sql`.
4. For files, upload `backup/storage/egrc-files` back into a bucket named `egrc-files`.
5. Point a local copy of the site at the restored project to check it before switching `config.js`.

## Take an extra backup by hand

With the Supabase CLI, signed in as a project owner, on a trusted computer:

```bash
supabase link --project-ref zvmqgtfsictryhihveta
supabase db dump -f egrc-roles-$(date +%F).sql --role-only
supabase db dump -f egrc-schema-$(date +%F).sql
supabase db dump -f egrc-data-$(date +%F).sql --use-copy --data-only
```

Encrypt the files (for example `age` or a password-protected 7-Zip archive) and store them where
only platform admins can read them. Never commit them to git. Keep at least 30 days.

The platform's own **Data & storage → Download full backup** is a second, app-level copy and is
the quickest way to restore records into a fresh project.

## Back up Storage files

Download the `egrc-files` bucket with the Supabase CLI (`supabase storage cp -r ss:///egrc-files ./egrc-files --experimental`)
or an S3-compatible tool using Storage's S3 keys, then encrypt and store as above.

## Test a restore (every quarter)

1. Create a scratch Supabase project.
2. Restore roles, schema, then data with `psql`.
3. Point a local copy of the site at it (edit `config.js` locally only) and check sign-in,
   a few registers, and **Security → Check the audit trail**.
4. Record the date, the backup used and the result. Delete the scratch project.
