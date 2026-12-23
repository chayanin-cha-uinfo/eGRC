# Deploy and roll back

## Website (GitHub Pages)

1. Open a pull request into `main`. The **Security checks** workflow must pass.
2. Get one review (QA or the platform owner), then merge. GitHub Pages publishes `main` within about a minute.
3. Check the live site: sign in with MFA, open a register, open the QR confirm page with a test code.
4. If `supabase-bridge.js` changed, raise its `?v=` value in `index.html` so browsers fetch the new file.

**Roll back:** on GitHub open the merged pull request and press **Revert**, then merge the revert
pull request. Pages publishes the previous version. Never force-push `main`.

## Database (SQL migrations)

1. Write the change as a new file in `supabase/migrations/`, named `YYYYMMDD_short_name.sql`.
2. Run it on a staging project first (see the hardening plan, item 10) and test the affected screens.
3. Take a backup (see backup-and-restore.md) immediately before applying it to eGRC-sg.
4. Apply with the Supabase CLI (`supabase db push`) or the SQL Editor, using the same name as the file.
5. Run Supabase's security advisor and confirm no new warnings.

**Roll back:** write and apply a reverse migration. If data was damaged, restore from the backup
taken in step 3.

## Edge Functions

1. Confirm the function secrets it needs are set (`EGRC_APP_URL`, `EGRC_SECRET_KEY`, and for Drive
   `GOOGLE_CLIENT_ID` / `GOOGLE_CLIENT_SECRET`).
2. Deploy with `supabase functions deploy egrc-files --no-verify-jwt` (the function checks the
   session itself). Same for `egrc-law`.
3. Test the action you changed from the live site.

**Roll back:** redeploy the previous version of `supabase/functions/<name>/index.ts` from git.
