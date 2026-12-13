# FORGED app

One installable web app for clients and coach, hosted free on GitHub Pages.

## Files
- `index.html` — the whole app
- `manifest.webmanifest`, `icon.svg`, `sw.js` — make it installable on iPhone and Android
- `schema.sql` — the database (run once in Supabase)

## Put it online at www.forgedhybridperformance.com (GitHub Pages, free)
1. On GitHub (account titantechnogies-afk), create a new public repository called `forged-app`.
2. Upload every file in this folder, including `CNAME` (Add file > Upload files > Commit).
3. Settings > Pages > Source: Deploy from a branch > `main` / root > Save.
4. In the same Pages screen, check Custom domain shows `www.forgedhybridperformance.com`.
5. At xneelo (Control Panel > your domain > Manage DNS), replace the existing website records with:
   - A record, host `@` (blank/root): 185.199.108.153
   - A record, host `@`: 185.199.109.153
   - A record, host `@`: 185.199.110.153
   - A record, host `@`: 185.199.111.153
   - CNAME record, host `www`, destination `titantechnogies-afk.github.io.` (with the full stop)
   Leave any MX (email) records alone.
6. Wait for DNS to update (minutes to a few hours), then tick Enforce HTTPS in GitHub Pages.

## Go live with real accounts (Supabase, free)
5. Create a Supabase project. In SQL Editor, paste `schema.sql` and run it.
6. Authentication > URL Configuration: set the Site URL to https://www.forgedhybridperformance.com.
7. Project Settings > API: copy the Project URL and the anon public key.
8. In `index.html`, find `const CONFIG` near the top of the script and paste them in. Upload the file again.
9. Sign up in the app with your own email. Then in Supabase SQL Editor run:
   `update public.profiles set role = 'admin' where email = 'your@email';`
   Sign out and back in: you now have the coach view.

New clients sign up in the app and appear under Clients, locked until you switch on their access.

## Daily use: bookings and EFT
- More > Account: enter your EFT banking details once.
- More > Sessions: add session times (price, spots, optional weekly repeat).
- Clients book in the app and get a unique payment reference (e.g. FGD-7K2QP).
- When the EFT reflects in your bank: More > Sessions > Payment received, then Switch on access.
- You can switch access off, or set an end date, on each client's page.
