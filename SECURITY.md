# Security policy

## Reporting a problem

Please do not open a public issue for a security problem. Use **Security → Report a vulnerability**
on this repository (GitHub private vulnerability reporting) so the report stays private until it is fixed.

Include what you found, how to reproduce it and what it could affect. We aim to reply within 5 working days.

## What is in scope

- The website in this repository (served from GitHub Pages).
- The SQL in `supabase/` and the Edge Functions in `supabase/functions/`.

## What never belongs in this repository

`config.js` holds only the Supabase Project URL and the **publishable** key. Secret or `service_role`
keys, function secrets, passwords and tokens are never committed. The CI check in
`scripts/security-check.mjs` blocks the common cases.
