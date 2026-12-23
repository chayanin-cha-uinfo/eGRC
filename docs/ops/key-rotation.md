# Key and secret rotation

| Secret | Where it lives | Rotate | How |
|---|---|---|---|
| Supabase publishable key | `config.js` (public by design) | After any suspected abuse | Supabase → Project Settings → API Keys: create a new publishable key, update `config.js`, merge, then revoke the old key |
| Supabase secret / service_role key | Supabase only; used by Edge Functions automatically | Yearly, and at once if exposed | Create a new secret key, redeploy functions, revoke the old key |
| `EGRC_SECRET_KEY` | Edge Function secret | Yearly, and when an admin leaves | Stored Drive and Nextcloud credentials are encrypted with it: after changing it, reconnect Google and re-enter the Nextcloud app password |
| `GOOGLE_CLIENT_SECRET` | Edge Function secret | Yearly | Google Cloud console → the OAuth client → add a new secret, update the function secret, delete the old one |
| Nextcloud app password | Encrypted in `egrc_secrets` | Yearly | Create a new app password in Nextcloud, enter it with **Set app password**, revoke the old one |
| Database password | Supabase only | When anyone who knew it leaves | Project Settings → Database → Reset password |

Record each rotation (date, secret, who) in the platform's change log.
