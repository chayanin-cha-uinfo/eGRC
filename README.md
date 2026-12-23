# eGRC Platform (standalone)

The eGRC Platform as a normal website: the pages are hosted on GitHub Pages, and sign-in, data and file attachments are in your own Supabase project. Your whole team signs in and shares one dataset.

The claude.ai version keeps working on its own. Nothing here changes it.

## What is in this folder

| File | What it does |
|---|---|
| `index.html` | The platform (same modules as the claude.ai version). |
| `config.js` | The only file you edit: your Supabase Project URL and publishable key. |
| `supabase-bridge.js` | Connects the platform to Supabase: sign-in screen, database, live updates, files. |
| `vendor/supabase-js-2.120.0.min.js` | The Supabase library, kept here so the site does not depend on a CDN. |
| `basemap-th.js` | Outline map data (Natural Earth, public domain) for the Facility Management site map. The street map uses OpenStreetMap / CARTO tiles and Leaflet from cdn.jsdelivr.net. |
| `pdf-forms.js` | Makes the PDF files of forms and reports (pdfmake, and the Sarabun font for Thai). Loaded only when somebody downloads one. |
| `confirm.html`, `confirm.js` | Public page that a QR code opens. People without an account confirm a policy or an asset handover there. It can only call two database functions. |
| `supabase/setup.sql` | Creates the database table, access rules and file storage. Run it once. |
| `.nojekyll` | Tells GitHub Pages to serve the files as they are. |

## Part 1. Create the Supabase project (about 5 minutes)

1. Go to <https://supabase.com/dashboard> and sign in (GitHub sign-in is fine).
2. Click **New project**.
   - Name: `egrc-platform`
   - Database password: press **Generate a password** and save it in your password manager.
   - Region: **Southeast Asia (Singapore)**.
   - Click **Create new project** and wait about a minute.
3. In the left menu click **SQL Editor**, then **New query**.
4. Open `supabase/setup.sql`, copy all of it, paste it into the editor and click **Run**. Then do the same with every file in `supabase/migrations/`, oldest first.
5. Deploy the function in `supabase/functions/egrc-files` (Edge Functions → Deploy new function, JWT verification **off**). It handles invitations and Drive/Nextcloud files.
6. **Authentication → Sign In / Providers**: turn **off** "Allow new users to sign up". Access is by invitation only.
7. Get the two connection values: click **Connect** at the top of the page (or **Project Settings → API Keys**) and copy:
   - the **Project URL**, like `https://abcdefghijkl.supabase.co`
   - the **Publishable key**, starting with `sb_publishable_`. Older projects call it the **anon public** key, starting with `eyJ`.
   - **Never** copy the **secret** or **service_role** key. The site refuses to start if one is put in `config.js`.

## Part 2. Put the site on GitHub Pages (about 5 minutes)

1. On GitHub click **+ → New repository**.
   - Name: for example `egrc-platform`.
   - Visibility: **Public**. (Pages on a private repo needs a paid GitHub plan. Public is safe here: the code holds no data, and the publishable key only works together with the database access rules.)
   - Click **Create repository**.
2. On the new repository page click **uploading an existing file**. Drag in everything from this folder, including the `vendor` and `supabase` folders and `.nojekyll`. Click **Commit changes**.
   - On a Mac, press Cmd+Shift+. in Finder to see `.nojekyll`.
3. In the repository click `config.js`, then the pencil icon. Paste the Project URL and publishable key between the quotes. Click **Commit changes**.
4. Click **Settings → Pages**. Under **Build and deployment** pick **Deploy from a branch**, branch **main**, folder **/ (root)**, then **Save**.
5. After about a minute the page shows the address, like `https://YOUR-NAME.github.io/egrc-platform/`.

## Part 3. Tell Supabase the site address (1 minute)

1. In Supabase go to **Authentication → URL Configuration**.
2. **Site URL**: paste the GitHub Pages address from Part 2, step 5.
3. **Redirect URLs**: click **Add URL** and paste the same address. Save.

This makes the confirmation, password-reset and sign-in emails link back to your site.

## Part 4. First sign-in

1. In Supabase, **Authentication → Users → Add user → Send invitation** to your own work email.
2. Click the link in the email, set a password, then set up an authenticator app (Microsoft Authenticator, Google Authenticator or similar). Every sign-in asks for its 6-digit code.
3. **The first person who signs in with MFA becomes the platform owner and admin.** Because sign-up is off, only people you invite can sign in at all.
4. Load your data:
   - Fresh start: use the starter libraries in each module, as on claude.ai.
   - Move your claude.ai data: in the claude.ai version open **Data & storage → Download full backup**. In the new site open **Data & storage → Restore** and pick that file. It can take a few minutes. Accounts are not copied: teammates create an account here and you approve them. Their old claude.ai entries show in Users & access; set those to Removed.

## Adding teammates

1. In the platform open **Users & access → Invite**, enter their name and email and press **Send invitation**.
2. Set their module roles in the dialog that opens. A **role template** (GC analyst, Control owner, Risk owner, Approver, Viewer) fills every module in one step.
3. They click the link in the email, set a password and set up an authenticator app.

If someone loses their authenticator: **Authentication → Users**, open the person, remove their MFA factor. They set up a new one at the next sign-in.

## Good to know

- **Email limit.** Supabase's built-in email sender only sends a few emails an hour and is meant for testing. Before you invite the whole team, add your own mail service under **Authentication → Emails → SMTP Settings** (for example Resend, SendGrid or Microsoft 365).
- **Free plan pauses.** A free Supabase project pauses after about a week with no use, and has no automatic backups. The database keeps its own nightly snapshot (the last 7, table `egrc_snapshots`) so an accidental bulk change can be undone, but that is not an off-site copy: still download a full backup monthly (Data & storage) and keep it in company storage.
- **Language:** people switch between English and Thai with the button at the bottom of the menu or on the sign-in page. A platform admin sets the language for new users on the Organisation profile. Records, the activity log, exports and Excel templates stay as typed or in English.
- **Thai law search (iApp)** runs through the Edge Function `egrc-law` (JWT verification off; it checks the session, MFA and the "Thai law search" right itself). Save the iApp key as the function secret `IAPP_API_KEY`, then switch iApp on in **Integrations & security**. Each search costs 0.1 IC on that iApp account.
- **Removing someone.** Set them to Removed in Users & access, and delete their user in **Authentication → Users**.
- **Updating the platform.** Replace `index.html` (and the other files next to it that changed) in the repository with the new version. Leave `config.js` as it is.

## Access rules (enforced by the database)

Every data call must come from a session that passed multi-factor sign-in (`aal2`); without it the database returns nothing.

| Who | Can read | Can change |
|---|---|---|
| Invited, not active | Only their own member and presence record | Their own presence record |
| Active member | Everything, except data subject requests (Data Privacy role needed) and incidents (Incidents or Data Privacy role needed) | Records in modules where they hold a role with more than view rights (some shared records, such as findings and links, take a write role in any module). Comments and document acknowledgements: any active member. The activity log: add only |
| Platform admin, and the owner | Everything | Also users, roles, organisation, integrations, security and access-review settings |

- **Module roles.** When a platform admin has the app open, it writes each person's effective rights (`members/<id>.eff`) and the module that owns each collection (`config/rolecat`). Both are admin-only, so nobody can raise their own rights. Finer rights inside a module (approve vs edit) and department limits are still checked by the app.
- **Activity log.** Entries can be added, never changed or removed, and the server stamps who and when.
- **Audit trail.** Every insert, update and delete of a record is copied to `egrc_audit_trail` with the old and new values, the user and the time. Rows are hash-chained and cannot be changed or deleted by anyone, admins included. Security → Check the audit trail verifies the chain.
- **Separation of duties.** People cannot approve their own work (evidence, finding verification, risk acceptance, assessment sign-off, document versions). High and Critical risk acceptances need a Remediation module admin or a platform admin. Security → Separation of duties can allow self-approval for very small teams; each use is logged.

## File storage (Supabase, Google Drive or Nextcloud)

Admins choose where new uploads go in **Administration → Integrations → File storage**. Supabase Storage is the default. Google Drive and Nextcloud go through the Edge Function `supabase/functions/egrc-files` (deployed with JWT verification off; it checks the session itself), which keeps credentials encrypted in `public.egrc_secrets` (SQL in `supabase/file-storage.sql`, also in `setup.sql`). Existing files stay where they were saved.

Function secrets: `EGRC_SECRET_KEY` (32+ random characters), `EGRC_APP_URL` (this site's URL), and for Drive `GOOGLE_CLIENT_ID` / `GOOGLE_CLIENT_SECRET` from a Google OAuth client of type *Web application* with redirect URI `https://<project>.supabase.co/functions/v1/egrc-files?action=google-callback` and the Drive API enabled. For Nextcloud, create an app password for a service account and enter it with *Set app password*.
