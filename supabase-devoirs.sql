-- Comptabilité + : DEVOIRS (à coller dans SQL Editor de Supabase, puis « Run »).
-- À exécuter APRÈS supabase-setup.sql. Peut être relancé sans danger.

-- 0) Rôle « enseignante » (les élèves ne peuvent PAS se donner ce rôle)
alter table public.profils add column if not exists role text not null default 'eleve';
revoke update on public.profils from authenticated;
grant update (prenom, groupe) on public.profils to authenticated;

create or replace function public.est_ens() returns boolean
language sql security definer stable set search_path = public as $$
  select exists (select 1 from public.profils where id = auth.uid() and role = 'enseignante')
$$;
grant execute on function public.est_ens() to authenticated;

drop policy if exists "ens lit profils" on public.profils;
create policy "ens lit profils" on public.profils for select to authenticated using (public.est_ens());

-- 1) Devoirs : visibles par les élèves SEULEMENT quand l'heure d'ouverture est passée
create table if not exists public.devoirs (
  id uuid primary key default gen_random_uuid(),
  created_at timestamptz not null default now(),
  module int not null check (module between 1 and 23),
  titre text not null check (char_length(titre) between 1 and 150),
  consigne text check (char_length(consigne) <= 4000),
  type text not null default 'fichier' check (type in ('interactif','fichier')),
  correction text not null default 'manuelle' check (correction in ('auto','manuelle')),
  ouverture timestamptz not null default now(),
  echeance timestamptz,
  questions jsonb not null default '[]'::jsonb,   -- énoncés seulement, sans les bonnes réponses
  fichier_consigne text,
  actif boolean not null default true
);
alter table public.devoirs enable row level security;
drop policy if exists "eleves lisent devoirs ouverts" on public.devoirs;
create policy "eleves lisent devoirs ouverts" on public.devoirs for select to authenticated
  using (public.est_ens() or (actif and ouverture <= now()));
drop policy if exists "ens gere devoirs" on public.devoirs;
create policy "ens gere devoirs" on public.devoirs for all to authenticated
  using (public.est_ens()) with check (public.est_ens());

-- 2) Bonnes réponses : jamais visibles par les élèves
create table if not exists public.devoir_cles (
  devoir_id uuid primary key references public.devoirs(id) on delete cascade,
  cles jsonb not null default '[]'::jsonb
);
alter table public.devoir_cles enable row level security;
drop policy if exists "ens gere cles" on public.devoir_cles;
create policy "ens gere cles" on public.devoir_cles for all to authenticated
  using (public.est_ens()) with check (public.est_ens());

-- 3) Remises des élèves
create table if not exists public.remises (
  id uuid primary key default gen_random_uuid(),
  created_at timestamptz not null default now(),
  devoir_id uuid not null references public.devoirs(id) on delete cascade,
  eleve_id uuid not null default auth.uid() references public.profils(id) on delete cascade,
  reponses jsonb,
  fichier_path text,
  message text check (char_length(message) <= 1000),
  note numeric,
  sur numeric,
  resultat jsonb,
  statut text not null default 'remis' check (statut in ('remis','corrige')),
  commentaire text check (char_length(commentaire) <= 2000),
  unique (devoir_id, eleve_id)
);
alter table public.remises enable row level security;
drop policy if exists "eleve lit ses remises" on public.remises;
create policy "eleve lit ses remises" on public.remises for select to authenticated
  using (eleve_id = auth.uid() or public.est_ens());
drop policy if exists "eleve remet" on public.remises;
create policy "eleve remet" on public.remises for insert to authenticated
  with check (
    eleve_id = auth.uid() and statut = 'remis' and note is null and commentaire is null and resultat is null
    and exists (select 1 from public.devoirs d where d.id = devoir_id and d.actif and d.ouverture <= now()
                and d.correction = 'manuelle')
  );
drop policy if exists "ens corrige" on public.remises;
create policy "ens corrige" on public.remises for update to authenticated
  using (public.est_ens()) with check (public.est_ens());
drop policy if exists "ens supprime remise" on public.remises;
create policy "ens supprime remise" on public.remises for delete to authenticated using (public.est_ens());

-- 4) Avis pour l'enseignante (la « cloche »)
create table if not exists public.notifications (
  id uuid primary key default gen_random_uuid(),
  created_at timestamptz not null default now(),
  devoir_id uuid references public.devoirs(id) on delete cascade,
  remise_id uuid references public.remises(id) on delete cascade,
  module int,
  titre text,
  eleve_nom text,
  lu boolean not null default false
);
alter table public.notifications enable row level security;
drop policy if exists "ens lit avis" on public.notifications;
create policy "ens lit avis" on public.notifications for select to authenticated using (public.est_ens());
drop policy if exists "ens modifie avis" on public.notifications;
create policy "ens modifie avis" on public.notifications for update to authenticated
  using (public.est_ens()) with check (public.est_ens());
drop policy if exists "ens supprime avis" on public.notifications;
create policy "ens supprime avis" on public.notifications for delete to authenticated using (public.est_ens());

create or replace function public.aviser_remise() returns trigger
language plpgsql security definer set search_path = public as $$
declare d record; p record;
begin
  select titre, module into d from public.devoirs where id = new.devoir_id;
  select prenom, groupe into p from public.profils where id = new.eleve_id;
  insert into public.notifications (devoir_id, remise_id, module, titre, eleve_nom)
  values (new.devoir_id, new.id, d.module, d.titre,
          trim(coalesce(p.prenom, 'Un élève') || coalesce(' (' || nullif(p.groupe, '') || ')', '')));
  return new;
end $$;
drop trigger if exists a_la_remise on public.remises;
create trigger a_la_remise after insert on public.remises for each row execute function public.aviser_remise();

-- 5) Correction automatique (les bonnes réponses restent côté serveur)
create or replace function public._norm(t text) returns text
language sql immutable as $$
  select regexp_replace(
           translate(lower(trim(coalesce(t, ''))), 'àâäéèêëîïôöùûüç’', 'aaaeeeeiioouuuc'''),
           '\s+', ' ', 'g')
$$;

create or replace function public._egal(a text, b text) returns boolean
language plpgsql immutable as $$
declare x text := replace(public._norm(a), ',', '.'); y text := replace(public._norm(b), ',', '.');
begin
  if x = y then return true; end if;
  x := replace(x, ' ', ''); y := replace(y, ' ', '');
  if x ~ '^-?[0-9]+(\.[0-9]+)?$' and y ~ '^-?[0-9]+(\.[0-9]+)?$' then
    return abs(x::numeric - y::numeric) < 0.005;
  end if;
  return false;
end $$;

create or replace function public.corriger_remise(p_devoir uuid, p_reponses jsonb, p_message text default null)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare d record; k jsonb; q jsonb; i int := 0; ok int := 0; n int; det jsonb := '[]'::jsonb;
        rep text; good boolean; bonne jsonb; res jsonb; rid uuid;
begin
  if auth.uid() is null then raise exception 'connexion requise'; end if;
  select * into d from public.devoirs where id = p_devoir and actif and ouverture <= now();
  if not found then raise exception 'devoir non disponible'; end if;
  if d.type <> 'interactif' or d.correction <> 'auto' then raise exception 'correction automatique non prévue'; end if;
  if exists (select 1 from public.remises where devoir_id = p_devoir and eleve_id = auth.uid()) then
    raise exception 'devoir déjà remis';
  end if;
  select cles into k from public.devoir_cles where devoir_id = p_devoir;
  n := jsonb_array_length(d.questions);
  for q in select * from jsonb_array_elements(d.questions) loop
    rep := p_reponses ->> i;
    bonne := k -> i -> 'r';
    if q ->> 't' = 'court' then
      good := coalesce((select bool_or(public._egal(rep, a)) from jsonb_array_elements_text(bonne) a), false);
    else
      good := rep is not null and rep = (bonne #>> '{}');
    end if;
    if good then ok := ok + 1; end if;
    det := det || jsonb_build_array(jsonb_build_object('ok', good, 'bonne', bonne));
    i := i + 1;
  end loop;
  res := jsonb_build_object('details', det);
  insert into public.remises (devoir_id, eleve_id, reponses, message, note, sur, resultat, statut)
  values (p_devoir, auth.uid(), p_reponses, left(p_message, 1000), ok, n, res, 'corrige')
  returning id into rid;
  return jsonb_build_object('note', ok, 'sur', n, 'details', det);
end $$;
grant execute on function public.corriger_remise(uuid, jsonb, text) to authenticated;

-- 6) Fichiers : dossier privé « devoirs »
insert into storage.buckets (id, name, public, file_size_limit)
values ('devoirs', 'devoirs', false, 15728640)
on conflict (id) do update set public = false, file_size_limit = 15728640;

drop policy if exists "eleve depose son fichier" on storage.objects;
create policy "eleve depose son fichier" on storage.objects for insert to authenticated
  with check (bucket_id = 'devoirs' and (storage.foldername(name))[1] = auth.uid()::text);
drop policy if exists "lire ses fichiers et consignes" on storage.objects;
create policy "lire ses fichiers et consignes" on storage.objects for select to authenticated
  using (bucket_id = 'devoirs' and ((storage.foldername(name))[1] = auth.uid()::text
         or (storage.foldername(name))[1] = 'consignes' or public.est_ens()));
drop policy if exists "ens depose consigne" on storage.objects;
create policy "ens depose consigne" on storage.objects for insert to authenticated
  with check (bucket_id = 'devoirs' and (storage.foldername(name))[1] = 'consignes' and public.est_ens());

-- 7) TOI : devenir « enseignante » (remplace l'adresse par la tienne, puis Run)
-- update public.profils set role = 'enseignante'
--  where id = (select id from auth.users where email = 'ton.adresse@exemple.ca');
