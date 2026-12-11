# Loxada Merchandise — Third

Clean Next.js foundation, intentionally without application features. The only page is the Merchandise name. No public registration, login, tutorial, sample records, dashboard, privileged endpoint, or database migration is included.

## Development

```sh
npm install
npm run dev
```

Supabase browser and server client adapters are retained as infrastructure only; no page calls them. The server adapter's cookie writes require a writable server context. Implement and verify session refresh, scope and authorization before adding protected routes. Use the new isolated database only. Configure environment variables from `.env.example` outside version control. Do not import legacy code or business data.

The dependency manifest retains the starter's core version declarations; exact dependency pinning, lockfile generation and build/security checks remain the implementation setup gate.

Central architecture reference: https://github.com/hilocarloarmenion03/superadminv3/tree/main/loxada-third

No business implementation or data population in this cleanup.
