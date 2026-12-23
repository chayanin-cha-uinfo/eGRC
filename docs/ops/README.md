# Operations runbooks

How the eGRC Platform is released, recovered and kept safe. The platform is a static site on
GitHub Pages (`main` branch, repository root) with all data, sign-in and files in the Supabase
project **eGRC-sg** (`zvmqgtfsictryhihveta`, Singapore).

| Runbook | Use it when |
|---|---|
| [deploy-and-rollback.md](deploy-and-rollback.md) | Releasing a change, or undoing a bad release |
| [backup-and-restore.md](backup-and-restore.md) | Taking, checking or restoring a backup |
| [incident-response.md](incident-response.md) | Something looks wrong: leaked key, odd access, outage |
| [key-rotation.md](key-rotation.md) | Changing a key or secret on a schedule or after a leak |
| [components.md](components.md) | Checking third-party code for security updates |
| [move-to-organization.md](move-to-organization.md) | Moving the repository to a GitHub organization (new site address) |

Rule for every runbook: a change to production (the live Supabase project, its settings, its
functions, or the `main` branch) is made by the platform owner or with their written approval,
and is recorded as a change in the platform's own change log.
