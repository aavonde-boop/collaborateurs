-- ════════════════════════════════════════════════════════════════════
--  20 · Suivi La Poste automatique des recommandés
--  • chaque matin (7h) et chaque début d'après-midi (13h), interroge l'API
--    officielle « Suivi v2 » de La Poste pour les recommandés « En cours » ;
--  • met à jour le statut tout seul : distribué (AR reçu), retourné à l'expéditeur,
--    et garde le dernier événement La Poste (avisé, en instance, en cours…) ;
--  • bouton « Suivi La Poste » dans l'appli pour lancer une vérification à la demande.
--  Prérequis : script 19 lancé. À lancer une fois dans Supabase → SQL Editor.
--  ⚠️ La clé La Poste ne se colle QUE dans Supabase (étape finale ci-dessous).
-- ════════════════════════════════════════════════════════════════════

create extension if not exists pg_net;
create extension if not exists pg_cron;

-- Dernier événement La Poste, gardé sur chaque recommandé
alter table public.lp24_recommandes add column if not exists suivi_code  text;
alter table public.lp24_recommandes add column if not exists suivi_label text;
alter table public.lp24_recommandes add column if not exists suivi_date  timestamptz;
alter table public.lp24_recommandes add column if not exists suivi_maj   timestamptz;

-- Clé de l'API La Poste (jamais lisible depuis l'appli)
create table if not exists public.lp24_laposte_config (
  id        int primary key default 1 check (id = 1),
  okapi_key text not null default '<<COLLE TA CLE ICI>>'
);
insert into public.lp24_laposte_config (id) values (1) on conflict do nothing;
alter table public.lp24_laposte_config enable row level security;
revoke all on public.lp24_laposte_config from anon, authenticated;

-- Requêtes envoyées à La Poste, en attente de réponse
create table if not exists public.lp24_laposte_requetes (
  rid     bigint primary key,
  rec_id  text not null,
  le      timestamptz not null default now()
);
alter table public.lp24_laposte_requetes enable row level security;
revoke all on public.lp24_laposte_requetes from anon, authenticated;

-- 1) Envoie les demandes de suivi pour les recommandés en cours (moins de 6 mois)
create or replace function public.lp24_suivi_lancer() returns integer
language plpgsql security definer set search_path = public, extensions as $f$
declare k text; r record; rid bigint; n int := 0;
begin
  select okapi_key into k from public.lp24_laposte_config where id = 1;
  if k is null or k like '<<%' or btrim(k) = '' then return -1; end if;
  delete from public.lp24_laposte_requetes where le < now() - interval '1 day';
  for r in select id, numero from public.lp24_recommandes
            where statut = 'envoye' and envoye_le > current_date - 180 and coalesce(numero,'') <> ''
            order by suivi_maj nulls first limit 300 loop
    rid := net.http_get(
      url     := 'https://api.laposte.fr/suivi/v2/idships/' || regexp_replace(upper(r.numero), '[^A-Z0-9]', '', 'g') || '?lang=fr_FR',
      headers := jsonb_build_object('X-Okapi-Key', btrim(k), 'Accept', 'application/json'));
    insert into public.lp24_laposte_requetes(rid, rec_id) values (rid, r.id) on conflict do nothing;
    n := n + 1;
  end loop;
  return n;
end $f$;

-- 2) Lit les réponses reçues et met à jour les recommandés
create or replace function public.lp24_suivi_traiter() returns integer
language plpgsql security definer set search_path = public, extensions as $f$
declare q record; js jsonb; ev jsonb; code text; lab text; dt timestamptz; dep timestamptz; n int := 0;
begin
  for q in select rq.rid, rq.rec_id, rs.status_code, rs.content
             from public.lp24_laposte_requetes rq join net._http_response rs on rs.id = rq.rid loop
    begin
      js := q.content::jsonb;
      if q.status_code = 200 and js ? 'shipment' then
        select e into ev from jsonb_array_elements(coalesce(js->'shipment'->'event', '[]'::jsonb)) e
          order by (e->>'date')::timestamptz desc nulls last limit 1;
        code := ev->>'code'; lab := ev->>'label'; dt := (ev->>'date')::timestamptz;
        -- date d'envoi réelle = premier événement La Poste (dépôt / prise en charge)
        select min((e->>'date')::timestamptz) into dep from jsonb_array_elements(coalesce(js->'shipment'->'event', '[]'::jsonb)) e;
        update public.lp24_recommandes set suivi_code = code, suivi_label = lab, suivi_date = dt, suivi_maj = now(),
               envoye_le = coalesce((dep at time zone 'Europe/Paris')::date, envoye_le),
               statut = case when statut <> 'envoye' then statut
                             when code = 'DI1' then 'distribue'
                             when code in ('DI2','RE1') then 'retourne' else statut end,
               distribue_le = case when statut = 'envoye' and code in ('DI1','DI2','RE1') then (dt at time zone 'Europe/Paris')::date else distribue_le end,
               maj = now()
         where id = q.rec_id;
        n := n + 1;
      elsif q.status_code in (400, 404) then
        update public.lp24_recommandes set suivi_code = 'INCONNU',
               suivi_label = coalesce(js->>'returnMessage', 'Numéro inconnu de La Poste pour l''instant'), suivi_maj = now()
         where id = q.rec_id;
      elsif q.status_code in (401, 403) then
        update public.lp24_recommandes set suivi_code = 'CLE', suivi_label = 'Clé La Poste refusée', suivi_maj = now()
         where id = q.rec_id;
      end if;
    exception when others then null;
    end;
    delete from public.lp24_laposte_requetes where rid = q.rid;
  end loop;
  return n;
end $f$;

-- 3) Appelable depuis l'appli (bouton « Suivi La Poste »)
create or replace function public.lp24_suivi_maintenant(p_etape text default 'lancer') returns integer
language plpgsql security definer set search_path = public as $f$
begin
  if not public.lp24_acces_recommandes() then raise exception 'Accès refusé'; end if;
  if p_etape = 'traiter' then return public.lp24_suivi_traiter(); end if;
  return public.lp24_suivi_lancer();
end $f$;
revoke all on function public.lp24_suivi_lancer() from public, anon, authenticated;
revoke all on function public.lp24_suivi_traiter() from public, anon, authenticated;
grant execute on function public.lp24_suivi_maintenant(text) to authenticated;

-- 4) Vérifications automatiques (heures de Paris en hiver : 7h et 13h)
do $c$ begin
  perform cron.unschedule(jobname) from cron.job where jobname in ('lp24_suivi_lancer','lp24_suivi_traiter');
  perform cron.schedule('lp24_suivi_lancer',  '0 6,12 * * *', 'select public.lp24_suivi_lancer()');
  perform cron.schedule('lp24_suivi_traiter', '*/10 * * * *', 'select public.lp24_suivi_traiter()');
end $c$;

notify pgrst, 'reload schema';

-- ─────────────────────────────────────────────────────────────────────
--  ÉTAPE FINALE : remplace <<COLLE TA CLE ICI>> par ta clé La Poste
--  (developer.laposte.fr → Mes applications → clé « X-Okapi-Key »), puis Run :
--
--  update public.lp24_laposte_config set okapi_key = '<<COLLE TA CLE ICI>>' where id = 1;
-- ─────────────────────────────────────────────────────────────────────

-- Vérification : doit afficher « Installé »
select 'Installé' as resultat,
       case when okapi_key like '<<%' then 'Clé La Poste à coller (étape finale)' else 'Clé La Poste enregistrée' end as cle
  from public.lp24_laposte_config where id = 1;
