-- Tech Terminal – Supabase / Postgres schema with row-level security.
-- Run in the Supabase SQL editor (or `supabase db push`). Safe to read top to bottom.
-- Auth is Supabase Auth (email / phone / OAuth); auth.uid() is the signed-in user.

create extension if not exists pgcrypto;

-- ---------- helpers ----------
create table if not exists public.moderators (user_id uuid primary key references auth.users(id) on delete cascade);
create or replace function public.is_mod() returns boolean
language sql stable security definer set search_path = public as
$$ select exists (select 1 from public.moderators m where m.user_id = auth.uid()) $$;

create or replace function public.touch_updated_at() returns trigger language plpgsql as
$$ begin new.updated_at = now(); return new; end $$;

-- ---------- profiles ----------
create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  name text not null check (char_length(name) between 2 and 30),
  city text check (char_length(city) <= 40),
  bio text check (char_length(bio) <= 200),
  color text default '#2c52a8',
  phone_verified boolean not null default false,
  agreed_terms_at timestamptz,
  created_at timestamptz not null default now()
);

-- ---------- listings ----------
create table if not exists public.listings (
  id uuid primary key default gen_random_uuid(),
  seller_id uuid not null references public.profiles(id) on delete cascade,
  brand text not null,
  model text not null check (char_length(model) between 1 and 40),
  year int check (year between 2010 and 2027),
  storage text not null,
  price int not null check (price between 500 and 1000000),
  prev_price int,
  condition char(1) not null check (condition in ('A','B','C')),
  battery int check (battery between 1 and 100),
  color text,
  notes text check (char_length(notes) <= 500),
  city text,
  tested boolean not null default false,
  unlocked boolean not null default false,
  has_box boolean not null default false,
  status text not null default 'active' check (status in ('active','sold')),
  hidden boolean not null default false,          -- set by moderators
  created_at timestamptz not null default now(),  -- bumped on relist / bump
  updated_at timestamptz not null default now()
);
create index if not exists listings_brand_created on public.listings (brand, created_at desc);
create index if not exists listings_seller on public.listings (seller_id);
drop trigger if exists listings_touch on public.listings;
create trigger listings_touch before update on public.listings for each row execute function public.touch_updated_at();

-- anti-spam: max 15 active listings per seller
create or replace function public.limit_active_listings() returns trigger language plpgsql as $$
begin
  if new.status = 'active' and (select count(*) from public.listings
       where seller_id = new.seller_id and status = 'active' and id <> new.id) >= 15 then
    raise exception 'Too many active listings (limit 15)';
  end if;
  return new;
end $$;
drop trigger if exists listings_limit on public.listings;
create trigger listings_limit before insert or update of status on public.listings for each row execute function public.limit_active_listings();

create table if not exists public.listing_photos (
  id uuid primary key default gen_random_uuid(),
  listing_id uuid not null references public.listings(id) on delete cascade,
  path text not null,                -- storage object path: <seller_uid>/<listing_id>/<n>.jpg
  position int not null default 0
);
create index if not exists listing_photos_listing on public.listing_photos (listing_id, position);

-- ---------- conversations (private chat between buyer and seller) ----------
create table if not exists public.threads (
  id uuid primary key default gen_random_uuid(),
  listing_id uuid not null references public.listings(id) on delete cascade,
  buyer_id uuid not null references public.profiles(id) on delete cascade,
  seller_id uuid not null references public.profiles(id) on delete cascade,
  created_at timestamptz not null default now(),
  unique (listing_id, buyer_id),
  check (buyer_id <> seller_id)
);
create table if not exists public.messages (
  id bigint generated always as identity primary key,
  thread_id uuid not null references public.threads(id) on delete cascade,
  sender_id uuid not null references public.profiles(id) on delete cascade,
  body text not null check (char_length(body) between 1 and 2000),
  created_at timestamptz not null default now(),
  read_at timestamptz
);
create index if not exists messages_thread on public.messages (thread_id, created_at);

-- ---------- trust & safety ----------
create table if not exists public.reviews (
  reviewer_id uuid not null references public.profiles(id) on delete cascade,
  seller_id uuid not null references public.profiles(id) on delete cascade,
  stars int not null check (stars between 1 and 5),
  body text check (char_length(body) <= 240),
  created_at timestamptz not null default now(),
  primary key (reviewer_id, seller_id),
  check (reviewer_id <> seller_id)
);
create table if not exists public.reports (
  id uuid primary key default gen_random_uuid(),
  listing_id uuid references public.listings(id) on delete cascade,
  reporter_id uuid not null references public.profiles(id) on delete cascade,
  reason text not null,
  detail text check (char_length(detail) <= 300),
  created_at timestamptz not null default now(),
  resolved boolean not null default false
);
create table if not exists public.blocks (
  blocker_id uuid not null references public.profiles(id) on delete cascade,
  blocked_id uuid not null references public.profiles(id) on delete cascade,
  primary key (blocker_id, blocked_id),
  check (blocker_id <> blocked_id)
);

-- ---------- private per-user lists ----------
create table if not exists public.favorites (
  user_id uuid not null references public.profiles(id) on delete cascade,
  listing_id uuid not null references public.listings(id) on delete cascade,
  primary key (user_id, listing_id)
);
create table if not exists public.saved_searches (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles(id) on delete cascade,
  name text not null,
  query jsonb not null,      -- { q, filters }
  created_at timestamptz not null default now()
);

-- ---------- row-level security ----------
alter table public.moderators      enable row level security;
alter table public.profiles        enable row level security;
alter table public.listings        enable row level security;
alter table public.listing_photos  enable row level security;
alter table public.threads         enable row level security;
alter table public.messages        enable row level security;
alter table public.reviews         enable row level security;
alter table public.reports         enable row level security;
alter table public.blocks          enable row level security;
alter table public.favorites       enable row level security;
alter table public.saved_searches  enable row level security;

-- profiles: readable by signed-in users, writable only by their owner
create policy profiles_read   on public.profiles for select to authenticated using (true);
create policy profiles_insert on public.profiles for insert to authenticated with check (id = auth.uid());
create policy profiles_update on public.profiles for update to authenticated using (id = auth.uid()) with check (id = auth.uid());
create policy profiles_delete on public.profiles for delete to authenticated using (id = auth.uid());

-- listings: everyone signed in sees visible ones; sellers manage their own; moderators can hide
create policy listings_read   on public.listings for select to authenticated
  using ((hidden = false and not exists (select 1 from public.blocks b where b.blocker_id = seller_id and b.blocked_id = auth.uid()))
         or seller_id = auth.uid() or public.is_mod());
create policy listings_insert on public.listings for insert to authenticated with check (seller_id = auth.uid());
create policy listings_update on public.listings for update to authenticated
  using (seller_id = auth.uid() or public.is_mod()) with check (seller_id = auth.uid() or public.is_mod());
create policy listings_delete on public.listings for delete to authenticated using (seller_id = auth.uid());

-- photos follow their listing's owner
create policy photos_read   on public.listing_photos for select to authenticated using (true);
create policy photos_write  on public.listing_photos for all to authenticated
  using (exists (select 1 from public.listings l where l.id = listing_id and l.seller_id = auth.uid()))
  with check (exists (select 1 from public.listings l where l.id = listing_id and l.seller_id = auth.uid()));

-- chat: only the two people in the thread
create policy threads_read   on public.threads for select to authenticated using (auth.uid() in (buyer_id, seller_id));
create policy threads_insert on public.threads for insert to authenticated
  with check (buyer_id = auth.uid() and seller_id = (select l.seller_id from public.listings l where l.id = listing_id));
create policy messages_read  on public.messages for select to authenticated
  using (exists (select 1 from public.threads t where t.id = thread_id and auth.uid() in (t.buyer_id, t.seller_id)));
create policy messages_insert on public.messages for insert to authenticated
  with check (sender_id = auth.uid() and exists (select 1 from public.threads t where t.id = thread_id and auth.uid() in (t.buyer_id, t.seller_id)));
create policy messages_mark_read on public.messages for update to authenticated
  using (sender_id <> auth.uid() and exists (select 1 from public.threads t where t.id = thread_id and auth.uid() in (t.buyer_id, t.seller_id)));

-- reviews: public to read; you can only review someone you have actually chatted with, and only as yourself
create policy reviews_read   on public.reviews for select to authenticated using (true);
create policy reviews_write  on public.reviews for all to authenticated
  using (reviewer_id = auth.uid())
  with check (reviewer_id = auth.uid() and exists (
    select 1 from public.threads t where (t.buyer_id = auth.uid() and t.seller_id = reviews.seller_id)));

-- reports: anyone can file; only moderators read/resolve
create policy reports_insert on public.reports for insert to authenticated with check (reporter_id = auth.uid());
create policy reports_mod    on public.reports for select to authenticated using (public.is_mod());
create policy reports_mod_up on public.reports for update to authenticated using (public.is_mod());

-- private lists
create policy blocks_own    on public.blocks         for all to authenticated using (blocker_id = auth.uid()) with check (blocker_id = auth.uid());
create policy favorites_own on public.favorites      for all to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());
create policy searches_own  on public.saved_searches for all to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());
create policy moderators_self on public.moderators   for select to authenticated using (user_id = auth.uid());

-- ---------- Supabase-only extras (run these in Supabase, not plain Postgres) ----------
-- alter publication supabase_realtime add table public.listings, public.messages;
-- Storage: create a PUBLIC-READ bucket "listing-photos"; allow authenticated uploads only under their own folder:
--   create policy "own folder upload" on storage.objects for insert to authenticated
--     with check (bucket_id = 'listing-photos' and (storage.foldername(name))[1] = auth.uid()::text);
--   create policy "own folder delete" on storage.objects for delete to authenticated
--     using (bucket_id = 'listing-photos' and (storage.foldername(name))[1] = auth.uid()::text);
