# Tech Terminal – backend handoff

The front-end (`../index.html`, a single file) already has the full UI. Today it stores data in
either the Claude page's built-in database or `localStorage` (the GitHub Pages demo). This
folder is what's needed to swap that for a real backend: **Supabase** (Postgres + Auth + Storage + Realtime).

## What's done
- `schema.sql` – tables, constraints, row-level-security policies, a 15-active-listing limit per seller.
- **Tested** against a local PostgreSQL 16 with a stubbed `auth.uid()`: users can't write each other's
  profiles/listings, can't read other people's chats/favourites, can't review someone they haven't chatted
  with, moderators can hide listings and read reports, hidden listings disappear for everyone else.
- **Not tested** against a real Supabase project (Auth, Storage policies, Realtime) – those lines are
  commented at the bottom of `schema.sql`.

## Steps that need your accounts (can't be done from a cloud sandbox)
1. Create a Supabase project. Copy the **project URL** and the **anon (publishable) key** – the anon key is
   safe in front-end code *only because* RLS is on. Never put the `service_role` key in the page.
2. SQL editor → run `schema.sql`, then the commented "Supabase-only extras" block at its bottom
   (realtime publication + the `listing-photos` storage bucket and its policies).
3. Auth → enable Email (magic link or password) and, if you want phone numbers, Phone (needs an SMS
   provider such as Twilio). Set the site URL to your Pages address and add it to the redirect list.
4. Add yourself as moderator: `insert into moderators values ('<your auth user id>');`
5. Put the URL + anon key into the page config (see "Front-end work" below) and deploy.

## Front-end work still to do (next session)
The page talks to storage through one object, `backend` in `index.html`. Replace its methods:

| `backend.…`        | Supabase call |
|--------------------|---------------|
| `save(listing)`    | `from('listings').upsert(row)` (map `box→has_box`, `prevPrice→prev_price`) |
| `remove(listing)`  | `from('listings').delete().eq('id', id)` (photos cascade) |
| `setPhotos/getPhotos` | `storage.from('listing-photos').upload('<uid>/<listing>/<n>.jpg', blob)` + rows in `listing_photos` |
| `saveProfile`      | `from('profiles').upsert(row)` |
| `saveReview`       | `from('reviews').upsert(row)` |
| `report`           | `from('reports').insert(row)` |
| `hide`             | `from('listings').update({hidden:true})` (moderators only) |
| `saveFavs / saveSearches` | `favorites` / `saved_searches` tables |
| `deleteMine`       | delete the profile row – everything cascades |
| live updates       | `channel('listings').on('postgres_changes', …)` |

Also needed: real sign-in/sign-out screens (the Claude identity is replaced by Supabase Auth), an
**in-app chat** UI on top of `threads` / `messages` (and removing the public `contact` field from
listings, since chat replaces it), a report/block UI wired to `blocks`, and email/push notifications for
saved-search matches (today alerts only fire while the page is open).

## Not covered yet
- **Payments / escrow** (GCash, Maya, PayMongo etc.) – needs a business account and legal review.
- **Offers/negotiation** – natural to build on `messages` once chat exists.
- **IMEI / blacklist checks** – needs a third-party lookup service.
- **Terms and privacy text** in the page are starting-point templates, not legal advice.
- Rate limiting beyond the listing cap, image moderation, and abuse monitoring.
