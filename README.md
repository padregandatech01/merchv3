# Loxada Merchandise V3

Clean-room Next.js authentication foundation. The deployment accepts only its assigned V3 Supabase URL and a publishable key. The sign-in page uses provider password auth, confirmed email and an active scoped account. The account view is read-only under RLS. Session refresh is handled by the Next.js proxy; the protected page independently verifies current user and account. No public sign-up, role assignment, invite/recovery or business command exposure yet. Enroll only via an authorized administrative process; never insert real Auth credentials through SQL.

`/api/ready` checks the assigned Data API and requires anonymous denial of the account view. It returns only a status, not database details. No service-role key is used.

Direct runtime dependencies pinned; transitive lockfile and clean npm ci verification remain required. No legacy code/data imported. See [central architecture](https://github.com/hilocarloarmenion03/superadminv3/tree/main/loxada-third).
