-- ============================================================
-- VERA — Schéma de base de données (Supabase / PostgreSQL 15+)
-- Version 0.1 — 18/09/2026
--
-- Exécution : Supabase Dashboard → SQL Editor → coller → Run
-- Ordre : extensions → types → tables → index → fonctions → RLS
-- ============================================================

create extension if not exists "uuid-ossp";
create extension if not exists pg_trgm;

-- ============================================================
-- 1. TYPES
-- ============================================================

create type user_role as enum ('user', 'support', 'admin');
create type plan_tier as enum ('trial', 'veille', 'pro', 'multi');
create type sub_status as enum ('trialing', 'active', 'past_due', 'canceled', 'expired');
create type sub_platform as enum ('stripe', 'apple');
create type review_sentiment as enum ('positive', 'neutral', 'negative');
create type review_verdict as enum ('pending', 'legitimate', 'suspicious', 'reportable');
create type case_status as enum ('draft', 'submitted', 'under_review', 'removed', 'rejected', 'escalated', 'closed');
create type case_kind as enum ('google_report', 'legal_notice');
create type notif_channel as enum ('push', 'email');

-- ============================================================
-- 2. PROFILS
-- Étend auth.users (géré par Supabase Auth).
-- ============================================================

create table public.profiles (
  id            uuid primary key references auth.users(id) on delete cascade,
  email         text not null,
  full_name     text,
  phone         text,
  role          user_role not null default 'user',
  locale        text not null default 'fr',
  avatar_url    text,
  onboarded_at  timestamptz,
  deleted_at    timestamptz,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now()
);

comment on column public.profiles.role is
  'Élévation de rôle réservée au service_role. Jamais modifiable par le client (voir policies).';

-- ============================================================
-- 3. ÉTABLISSEMENTS
-- ============================================================

create table public.establishments (
  id              uuid primary key default uuid_generate_v4(),
  owner_id        uuid not null references public.profiles(id) on delete cascade,
  name            text not null,
  google_place_id text,
  google_cid      text,
  address         text,
  city            text,
  postal_code     text,
  country         text not null default 'FR',
  category        text,
  rating          numeric(2,1) check (rating between 0 and 5),
  review_count    integer not null default 0 check (review_count >= 0),
  brand_voice     text,           -- ton de réponse souhaité, utilisé par l'IA
  is_active       boolean not null default true,
  last_polled_at  timestamptz,
  created_at      timestamptz not null default now(),
  updated_at      timestamptz not null default now(),
  unique (owner_id, google_place_id)
);

create index idx_establishments_owner   on public.establishments(owner_id);
create index idx_establishments_polling on public.establishments(last_polled_at)
  where is_active = true;

-- ============================================================
-- 4. ABONNEMENTS
-- Source de vérité du statut premium. Écrite UNIQUEMENT par
-- les webhooks Stripe et la validation serveur des reçus StoreKit.
-- ============================================================

create table public.subscriptions (
  id                     uuid primary key default uuid_generate_v4(),
  user_id                uuid not null references public.profiles(id) on delete cascade,
  platform               sub_platform not null,
  tier                   plan_tier not null default 'trial',
  status                 sub_status not null default 'trialing',
  seats                  integer not null default 1 check (seats >= 1),
  stripe_customer_id     text,
  stripe_subscription_id text unique,
  apple_original_tx_id   text unique,
  apple_product_id       text,
  current_period_start   timestamptz,
  current_period_end     timestamptz,
  trial_ends_at          timestamptz,
  cancel_at_period_end   boolean not null default false,
  canceled_at            timestamptz,
  created_at             timestamptz not null default now(),
  updated_at             timestamptz not null default now()
);

create unique index idx_sub_one_active_per_user
  on public.subscriptions(user_id)
  where status in ('trialing', 'active', 'past_due');

create index idx_sub_user   on public.subscriptions(user_id);
create index idx_sub_status on public.subscriptions(status, current_period_end);

-- ============================================================
-- 5. AVIS
-- ============================================================

create table public.reviews (
  id                uuid primary key default uuid_generate_v4(),
  establishment_id  uuid not null references public.establishments(id) on delete cascade,
  google_review_id  text not null,
  author_name       text,
  author_photo_url  text,
  rating            smallint not null check (rating between 1 and 5),
  body              text,
  language          text,
  posted_at         timestamptz,
  detected_at       timestamptz not null default now(),
  sentiment         review_sentiment,
  verdict           review_verdict not null default 'pending',
  verdict_reason    text,              -- motif de violation des règles Google
  verdict_confidence numeric(3,2) check (verdict_confidence between 0 and 1),
  qualified_at      timestamptz,
  replied_at        timestamptz,
  reply_body        text,
  is_removed        boolean not null default false,
  removed_at        timestamptz,
  created_at        timestamptz not null default now(),
  unique (establishment_id, google_review_id)
);

create index idx_reviews_establishment on public.reviews(establishment_id, posted_at desc);
create index idx_reviews_actionable    on public.reviews(establishment_id)
  where verdict = 'reportable' and is_removed = false;
create index idx_reviews_pending       on public.reviews(detected_at)
  where verdict = 'pending';
create index idx_reviews_body_trgm     on public.reviews using gin (body gin_trgm_ops);

-- ============================================================
-- 6. DOSSIERS (signalements et mises en demeure)
-- ============================================================

create table public.cases (
  id               uuid primary key default uuid_generate_v4(),
  review_id        uuid not null references public.reviews(id) on delete cascade,
  establishment_id uuid not null references public.establishments(id) on delete cascade,
  owner_id         uuid not null references public.profiles(id) on delete cascade,
  kind             case_kind not null default 'google_report',
  status           case_status not null default 'draft',
  ground           text,              -- base légale ou règle Google invoquée
  narrative        text,              -- exposé des faits généré puis éditable
  submitted_at     timestamptz,
  resolved_at      timestamptz,
  outcome_note     text,
  created_at       timestamptz not null default now(),
  updated_at       timestamptz not null default now()
);

create index idx_cases_owner  on public.cases(owner_id, created_at desc);
create index idx_cases_status on public.cases(status) where status not in ('closed', 'removed');

create table public.case_documents (
  id          uuid primary key default uuid_generate_v4(),
  case_id     uuid not null references public.cases(id) on delete cascade,
  label       text not null,
  storage_path text not null,         -- bucket privé 'case-documents'
  mime_type   text,
  size_bytes  bigint,
  created_at  timestamptz not null default now()
);

create index idx_case_documents_case on public.case_documents(case_id);

create table public.case_events (
  id         uuid primary key default uuid_generate_v4(),
  case_id    uuid not null references public.cases(id) on delete cascade,
  actor_id   uuid references public.profiles(id) on delete set null,
  label      text not null,
  payload    jsonb,
  created_at timestamptz not null default now()
);

create index idx_case_events_case on public.case_events(case_id, created_at desc);

-- ============================================================
-- 7. NOTIFICATIONS
-- ============================================================

create table public.device_tokens (
  id         uuid primary key default uuid_generate_v4(),
  user_id    uuid not null references public.profiles(id) on delete cascade,
  token      text not null unique,
  platform   text not null default 'ios',
  last_seen  timestamptz not null default now(),
  created_at timestamptz not null default now()
);

create index idx_device_tokens_user on public.device_tokens(user_id);

create table public.notifications (
  id         uuid primary key default uuid_generate_v4(),
  user_id    uuid not null references public.profiles(id) on delete cascade,
  channel    notif_channel not null,
  title      text not null,
  body       text,
  deep_link  text,
  sent_at    timestamptz,
  read_at    timestamptz,
  created_at timestamptz not null default now()
);

create index idx_notifications_user on public.notifications(user_id, created_at desc);

create table public.notification_preferences (
  user_id             uuid primary key references public.profiles(id) on delete cascade,
  push_new_review     boolean not null default true,
  push_reportable     boolean not null default true,
  push_case_update    boolean not null default true,
  email_weekly_report boolean not null default true,
  email_product       boolean not null default false,
  quiet_hours_start   smallint check (quiet_hours_start between 0 and 23),
  quiet_hours_end     smallint check (quiet_hours_end between 0 and 23),
  updated_at          timestamptz not null default now()
);

-- ============================================================
-- 8. AUDITS GRATUITS (acquisition, sans compte)
-- ============================================================

create table public.public_audits (
  id               uuid primary key default uuid_generate_v4(),
  query            text not null,
  google_place_id  text,
  establishment_name text,
  rating           numeric(2,1),
  review_count     integer,
  flagged_count    integer not null default 0,
  result           jsonb,
  email            text,              -- capturé si le visiteur veut le rapport
  converted_user_id uuid references public.profiles(id) on delete set null,
  ip_hash          text,              -- haché, jamais l'IP en clair (RGPD)
  created_at       timestamptz not null default now()
);

create index idx_public_audits_created on public.public_audits(created_at desc);
create index idx_public_audits_email   on public.public_audits(email) where email is not null;

-- ============================================================
-- 9. JOURNAL D'AUDIT (sécurité, traçabilité)
-- ============================================================

create table public.audit_log (
  id          bigserial primary key,
  actor_id    uuid references public.profiles(id) on delete set null,
  action      text not null,
  entity      text not null,
  entity_id   uuid,
  metadata    jsonb,
  ip_hash     text,
  created_at  timestamptz not null default now()
);

create index idx_audit_log_actor  on public.audit_log(actor_id, created_at desc);
create index idx_audit_log_entity on public.audit_log(entity, entity_id);

-- ============================================================
-- 10. FONCTIONS
-- ============================================================

-- Mise à jour automatique de updated_at
create or replace function public.touch_updated_at()
returns trigger language plpgsql as $$
begin
  new.updated_at = now();
  return new;
end $$;

do $$
declare t text;
begin
  foreach t in array array[
    'profiles','establishments','subscriptions','cases','notification_preferences'
  ] loop
    execute format(
      'create trigger trg_touch_%1$s before update on public.%1$s
       for each row execute function public.touch_updated_at()', t);
  end loop;
end $$;

-- Création automatique du profil à l'inscription
create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  insert into public.profiles (id, email, full_name)
  values (new.id, new.email, new.raw_user_meta_data->>'full_name');

  insert into public.notification_preferences (user_id) values (new.id);

  insert into public.subscriptions (user_id, platform, tier, status, trial_ends_at)
  values (new.id, 'stripe', 'trial', 'trialing', now() + interval '14 days');

  return new;
end $$;

create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

-- Statut premium — lu côté serveur, jamais déclaré par le client
create or replace function public.has_active_subscription(p_user uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from public.subscriptions s
    where s.user_id = p_user
      and (
        (s.status = 'active')
        or (s.status = 'trialing' and s.trial_ends_at > now())
        or (s.status = 'past_due' and s.current_period_end > now() - interval '3 days')
      )
  );
$$;

create or replace function public.is_admin(p_user uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from public.profiles p
    where p.id = p_user and p.role in ('admin', 'support')
  );
$$;

-- Limite d'établissements selon la formule
create or replace function public.enforce_seat_limit()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  allowed integer;
  used    integer;
begin
  select case s.tier
           when 'trial'  then 1
           when 'veille' then 1
           when 'pro'    then 1
           when 'multi'  then s.seats
           else 1
         end
    into allowed
  from public.subscriptions s
  where s.user_id = new.owner_id
    and s.status in ('trialing','active','past_due')
  limit 1;

  if allowed is null then
    raise exception 'Aucun abonnement actif pour cet utilisateur';
  end if;

  select count(*) into used
  from public.establishments
  where owner_id = new.owner_id and is_active = true;

  if used >= allowed then
    raise exception 'Limite d''établissements atteinte pour cette formule (%).', allowed;
  end if;

  return new;
end $$;

create trigger trg_enforce_seat_limit
  before insert on public.establishments
  for each row execute function public.enforce_seat_limit();

-- ============================================================
-- 11. RLS — la sécurité est appliquée dans la base
-- ============================================================

alter table public.profiles                 enable row level security;
alter table public.establishments           enable row level security;
alter table public.subscriptions            enable row level security;
alter table public.reviews                  enable row level security;
alter table public.cases                    enable row level security;
alter table public.case_documents           enable row level security;
alter table public.case_events              enable row level security;
alter table public.device_tokens            enable row level security;
alter table public.notifications            enable row level security;
alter table public.notification_preferences enable row level security;
alter table public.public_audits            enable row level security;
alter table public.audit_log                enable row level security;

-- Profils
create policy "profil visible par son propriétaire"
  on public.profiles for select
  using (auth.uid() = id or public.is_admin(auth.uid()));

create policy "profil modifiable par son propriétaire"
  on public.profiles for update
  using (auth.uid() = id)
  with check (auth.uid() = id and role = (select role from public.profiles where id = auth.uid()));
-- ↑ empêche l'auto-élévation de rôle

-- Établissements
create policy "établissements du propriétaire"
  on public.establishments for select
  using (auth.uid() = owner_id or public.is_admin(auth.uid()));

create policy "création d'établissement"
  on public.establishments for insert
  with check (auth.uid() = owner_id and public.has_active_subscription(auth.uid()));

create policy "modification d'établissement"
  on public.establishments for update
  using (auth.uid() = owner_id) with check (auth.uid() = owner_id);

create policy "suppression d'établissement"
  on public.establishments for delete
  using (auth.uid() = owner_id);

-- Abonnements : lecture seule côté client. Écriture réservée au service_role.
create policy "abonnement visible par son titulaire"
  on public.subscriptions for select
  using (auth.uid() = user_id or public.is_admin(auth.uid()));

-- Avis
create policy "avis des établissements du propriétaire"
  on public.reviews for select
  using (
    exists (select 1 from public.establishments e
            where e.id = reviews.establishment_id
              and (e.owner_id = auth.uid() or public.is_admin(auth.uid())))
  );

create policy "édition de la réponse à un avis"
  on public.reviews for update
  using (
    exists (select 1 from public.establishments e
            where e.id = reviews.establishment_id and e.owner_id = auth.uid())
  );

-- Dossiers
create policy "dossiers du propriétaire"
  on public.cases for select
  using (auth.uid() = owner_id or public.is_admin(auth.uid()));

create policy "création de dossier"
  on public.cases for insert
  with check (auth.uid() = owner_id and public.has_active_subscription(auth.uid()));

create policy "modification de dossier"
  on public.cases for update
  using (auth.uid() = owner_id) with check (auth.uid() = owner_id);

create policy "pièces jointes du dossier"
  on public.case_documents for select
  using (
    exists (select 1 from public.cases c
            where c.id = case_documents.case_id
              and (c.owner_id = auth.uid() or public.is_admin(auth.uid())))
  );

create policy "ajout de pièce jointe"
  on public.case_documents for insert
  with check (
    exists (select 1 from public.cases c
            where c.id = case_documents.case_id and c.owner_id = auth.uid())
  );

create policy "historique du dossier"
  on public.case_events for select
  using (
    exists (select 1 from public.cases c
            where c.id = case_events.case_id
              and (c.owner_id = auth.uid() or public.is_admin(auth.uid())))
  );

-- Notifications et appareils
create policy "appareils du propriétaire"
  on public.device_tokens for all
  using (auth.uid() = user_id) with check (auth.uid() = user_id);

create policy "notifications du destinataire"
  on public.notifications for select
  using (auth.uid() = user_id);

create policy "marquage lu"
  on public.notifications for update
  using (auth.uid() = user_id) with check (auth.uid() = user_id);

create policy "préférences du propriétaire"
  on public.notification_preferences for all
  using (auth.uid() = user_id) with check (auth.uid() = user_id);

-- Audits publics : insertion via service_role uniquement (API serveur),
-- lecture réservée aux admins.
create policy "audits visibles par les admins"
  on public.public_audits for select
  using (public.is_admin(auth.uid()));

-- Journal d'audit : lecture admin, écriture service_role uniquement.
create policy "journal visible par les admins"
  on public.audit_log for select
  using (public.is_admin(auth.uid()));

-- ============================================================
-- 12. STORAGE
-- ============================================================

insert into storage.buckets (id, name, public)
values ('case-documents', 'case-documents', false)
on conflict (id) do nothing;

create policy "lecture des pièces de ses dossiers"
  on storage.objects for select
  using (
    bucket_id = 'case-documents'
    and (storage.foldername(name))[1] = auth.uid()::text
  );

create policy "dépôt de pièce dans son dossier"
  on storage.objects for insert
  with check (
    bucket_id = 'case-documents'
    and (storage.foldername(name))[1] = auth.uid()::text
  );

-- ============================================================
-- 13. VUES ADMIN
-- ============================================================

create or replace view public.admin_metrics as
select
  (select count(*) from public.profiles where deleted_at is null)             as total_users,
  (select count(*) from public.profiles
     where created_at > now() - interval '30 days')                           as new_users_30d,
  (select count(*) from public.subscriptions where status = 'active')         as active_subs,
  (select count(*) from public.subscriptions where status = 'trialing')       as trialing,
  (select count(*) from public.subscriptions
     where status = 'canceled' and canceled_at > now() - interval '30 days')  as churned_30d,
  (select count(*) from public.establishments where is_active)                as establishments,
  (select count(*) from public.reviews where verdict = 'reportable'
     and is_removed = false)                                                  as open_reportable,
  (select count(*) from public.cases where status = 'removed')                as cases_won,
  (select count(*) from public.cases
     where status not in ('closed','removed','rejected'))                     as cases_open;

-- Fin du schéma.
