# Database

The schema lives here, so a new Supabase project can be set up from the repo.

| File | What it does |
|---|---|
| `000_schema.sql` | Full baseline: tables, functions, triggers, row-level security rules, the poll-expiry job |
| `001_performance_cleanup.sql` | Removes per-write table sweeps, duplicate and unused indexes, the per-member status rows for group messages; adds the indexes login and expiry jobs need |

## New database

Use the **session pooler (port 5432)** or the direct connection for these
scripts, not the transaction pooler (6543):

```bash
psql "$DIRECT_URL" -v ON_ERROR_STOP=1 --single-transaction -f backend/db/000_schema.sql
psql "$DIRECT_URL" -v ON_ERROR_STOP=1 --single-transaction -f backend/db/001_performance_cleanup.sql
```

`000_schema.sql` needs the `pg_cron` extension, which every Supabase project
can enable (the script does it). Each migration is safe to run again.

## Existing database

Run only the migrations it hasn't had yet, in order.

## Notes

- The backend connects as the table owner, so row-level security does not
  apply to it. The rules block access through Supabase's public API keys,
  which the app does not use.
- Expired chat requests, temporary blocks, media and notifications are swept
  by `pg_cron` jobs (every 1–5 minutes). Code that needs exact expiry checks
  `expires_at` itself.
