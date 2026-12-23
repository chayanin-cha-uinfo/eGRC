# Move eGRC into a GitHub organization

From `chayanin-cha-uinfo/eGRC` (site `https://chayanin-cha-uinfo.github.io/eGRC/`) to `uinmgmapp/eGRC`
(site `https://uinmgmapp.github.io/eGRC/`). The Supabase project (eGRC-sg) does not move.
The full plan, with the reasons, is in the hardening plan doc ("Move to a GitHub organization").

## What moves by itself and what doesn't

| Item | After the transfer |
|---|---|
| Code, history, issues, pull requests, stars | Move with the repository. |
| `github.com/chayanin-cha-uinfo/eGRC` links, `git clone/pull/push` | Redirect, unless a new repository named `eGRC` is created under the personal account. Update remotes anyway. |
| GitHub Pages address | **Does not redirect.** The old address shows 404 unless the forwarding page below is set up. |
| Actions secrets, deploy keys, webhooks | Stay attached, including the nightly backup workflow's secrets. |
| Nightly backup workflow | Moves with the repository. If it writes to storage through a token or key tied to the personal account or a personal repository, confirm that access still works. |
| Collaborators | Stay. The old owner is added as a collaborator. |
| `Protect main` ruleset, Security checks workflow | Repository rulesets and workflows go with the repository. Check after. |
| Claude GitHub App | Installed on the personal account only. Install it on the organization too. |
| People's browsers | Sign-in and saved language/theme are per address, so everyone signs in once more. |

## Where the address is used

- `supabase/functions/egrc-files` and `egrc-law`: allowed browser origin comes from `EGRC_APP_URL` (+ `EGRC_EXTRA_ORIGINS`).
- Supabase → Authentication → URL Configuration: **Site URL** and **Redirect URLs**.
- Supabase → Authentication → Email templates, if any template has the address typed in.
- QR codes printed from the platform, bookmarks, invitation and reset emails already sent: covered by the forwarding page.
- Nothing else in the repository hard-codes it. `index.html`, `confirm.html` and `supabase-bridge.js` build links from the page's own address.

## Steps

Before (nothing changes for users):
1. Create the organization (Free plan) and pick its name. Turn on required two-factor sign-in for members.
2. Merge the pull request that adds `EGRC_EXTRA_ORIGINS`, then redeploy both functions
   (`supabase functions deploy egrc-files --no-verify-jwt`, same for `egrc-law`). Confirm `EGRC_APP_URL` is set first.
3. Set `EGRC_EXTRA_ORIGINS` to `https://uinmgmapp.github.io`. Add `https://uinmgmapp.github.io/eGRC/` to Supabase Redirect URLs (keep the old one).
4. Create the public repository `chayanin-cha-uinfo.github.io` with `docs/ops/old-address-redirect/404.html` at its root,
   and turn on Pages from `main` / root. It only answers for addresses the live site doesn't have, so it takes over `/eGRC/` after the move.
5. Install the Claude GitHub App on the organization, with access to `eGRC`.

Move (about 10 minutes, away from the nightly backup's run time; ask admins not to edit during it):
6. Repository **Settings → General → Danger Zone → Transfer ownership** → the organization.
7. **Settings → Pages** in the moved repository: confirm it publishes `main` / root at the new address.
8. Set `EGRC_APP_URL` to `https://uinmgmapp.github.io/eGRC/` and `EGRC_EXTRA_ORIGINS` to `https://chayanin-cha-uinfo.github.io`.
   Set Supabase **Site URL** to the new address.
9. In every local clone: `git remote set-url origin https://github.com/uinmgmapp/eGRC.git`.

After:
10. Tell users the new address and that they need to sign in again.
11. When no old links or printed QR codes are in use any more, remove the old address from Redirect URLs and `EGRC_EXTRA_ORIGINS`.
    Keep the personal account and the forwarding repository, so nobody else can take the old name.

Never create a repository named `eGRC` under the personal account: that permanently removes GitHub's redirects.

## Roll back

Transfer the repository back to `chayanin-cha-uinfo`, set `EGRC_APP_URL` and Site URL back to the old address,
and swap `EGRC_EXTRA_ORIGINS` back. The old address stays in Redirect URLs throughout, so sign-in keeps working.
The forwarding repository can stay: the live project site takes the `/eGRC/` path back.

## Check after the move

- New address loads; sign-in with MFA works; a password-reset email opens the new address.
- Old address forwards, including `confirm.html#...` and `?files=...` links.
- A test pull request runs **Security checks**; the `Protect main` ruleset shows Active.
- Invitations and Thai law search work from the new address (functions allow its origin).
- `git pull` and `git push` work after `set-url`; Claude can open a pull request in the new repository.
- Run the nightly backup workflow by hand once; it finishes and the copy reaches private storage.
- Dependabot and secret scanning settings look the same as before.
