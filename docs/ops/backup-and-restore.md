# Backup and restore

## What is backed up today

The Supabase organization is on the **Free plan**, which has **no automatic backups** and no
point-in-time recovery. Until the plan changes, take backups by hand as below.

On the Pro plan, Supabase keeps 7 days of daily database backups, restorable from
**Database → Backups**. Point-in-time recovery is a paid add-on. Neither covers files in Supabase
Storage, which need their own copy.

## Take a database backup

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
