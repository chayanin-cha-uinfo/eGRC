# Incident response

## 1. Contain (first hour)

| What happened | Do this first |
|---|---|
| A secret or `service_role` key was exposed | Rotate it now (key-rotation.md), then check the logs for use |
| An account looks taken over | Set the member's status to inactive in Administration → Users, then in Supabase **Authentication → Users** sign them out of all sessions |
| Data changed that should not have | Check **Security → Check the audit trail**; note the user and time; do not delete anything |
| The site or database is down | Check status.supabase.com and githubstatus.com before changing anything |
| A bad release | Revert it (deploy-and-rollback.md) |

## 2. Investigate

- Supabase **Logs** (API, Auth, Postgres, Edge Functions). On the Free plan these cover about one
  day, so export what you need straight away.
- `egrc_audit_trail` for record changes (who, when, old and new values).
- GitHub **Security log** and the repository's commit history.

## 3. Recover and record

- Restore from backup if data was lost (backup-and-restore.md).
- Record the incident in the platform's incident register: timeline, cause, data affected, fix.
- If personal data was affected, the PDPA requires notifying the PDPC within 72 hours of becoming
  aware, unless the breach is unlikely to cause risk to people. Involve the DPO at once.
