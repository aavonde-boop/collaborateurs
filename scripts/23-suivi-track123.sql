-- ════════════════════════════════════════════════════════════════════
--  23 · Suivi Track123 des recommandés « prioritaires » — plafonné à 50 par mois
--  • en attendant La Poste : les recommandés cochés « Suivi prioritaire » sont suivis
--    automatiquement via Track123 (gratuit jusqu'à 50 nouveaux suivis par mois) ;
--  • NE PEUT PAS devenir payant : au-delà de 50 recommandés enregistrés dans le mois,
--    Supabase refuse d'en envoyer d'autres à Track123 (les suivants attendent le mois suivant) ;
--  • un recommandé distribué n'est plus interrogé ;
--  • vérification à 7h et 13h, et à l'ouverture de l'onglet Recommandés.
--  Prérequis : scripts 19 et 20. À lancer une fois dans Supabase → SQL Editor.
--  ⚠️ La clé Track123 ne se colle QUE dans Supabase (étape finale ci-dessous).
-- ════════════════════════════════════════════════════════════════════

create extension if not exists pg_net;
create extension if not exists pg_cron;

alter table public.lp24_recommandes add column if not exists prioritaire boolean not null default false;
alter table public.lp24_recommandes add column if not exists t123_le timestamptz;   -- date d'envoi à Track123 (compte dans le plafond)

create table if not exists public.lp24_track123_config (
  id       int primary key default 1 check (id = 1),
  cle      text not null default '<<COLLE TA CLE ICI>>',
  par_mois int  not null default 50
);
insert into public.lp24_track123_config (id) values (1) on conflict do nothing;
alter table public.lp24_track123_config enable row level security;
revoke all on public.lp24_track123_config from anon, authenticated;

create table if not exists public.lp24_track123_requetes (
  rid  bigint primary key,
  type text not null,
  le   timestamptz not null default now()
);
alter table public.lp24_track123_requetes enable row level security;
revoke all on public.lp24_track123_requetes from anon, authenticated;

-- Nombre de recommandés envoyés à Track123 ce mois-ci
create or replace function public.lp24_t123_utilise() returns int
language sql stable security definer set search_path = public as $f$
  select count(*)::int from public.lp24_recommandes
   where t123_le is not null and date_trunc('month', t123_le at time zone 'Europe/Paris') = date_trunc('month', now() at time zone 'Europe/Paris');
$f$;

-- 1) Enregistre les nouveaux prioritaires (dans la limite du plafond) puis demande les statuts
create or replace function public.lp24_t123_lancer() returns integer
language plpgsql security definer set search_path = public, extensions as $f$
declare c record; reste int; nums jsonb; ids text[]; rid bigint; n int := 0;
begin
  select * into c from public.lp24_track123_config where id = 1;
  if c.cle is null or c.cle like '<<%' or btrim(c.cle) = '' then return -1; end if;
  delete from public.lp24_track123_requetes where le < now() - interval '1 day';
  -- a) nouveaux prioritaires, sans jamais dépasser le plafond du mois
  reste := greatest(c.par_mois - public.lp24_t123_utilise(), 0);
  if reste > 0 then
    select array_agg(id), jsonb_agg(jsonb_build_object('trackNo', regexp_replace(upper(numero), '[^A-Z0-9]', '', 'g')))
      into ids, nums
      from (select id, numero from public.lp24_recommandes
             where prioritaire and statut = 'envoye' and t123_le is null and coalesce(numero,'') <> ''
             order by envoye_le limit least(reste, 40)) x;
    if ids is not null then
      update public.lp24_recommandes set t123_le = now() where id = any(ids);   -- compté avant l'envoi (prudence)
      rid := net.http_post(url := 'https://api.track123.com/gateway/open-api/tk/v2/track/import',
        headers := jsonb_build_object('Track123-Api-Secret', btrim(c.cle), 'Content-Type', 'application/json', 'accept', 'application/json'),
        body := nums);
      insert into public.lp24_track123_requetes(rid, type) values (rid, 'import');
      n := n + array_length(ids, 1);
    end if;
  end if;
  -- b) statuts des prioritaires déjà enregistrés et encore en cours
  select jsonb_agg(regexp_replace(upper(numero), '[^A-Z0-9]', '', 'g')) into nums
    from (select numero from public.lp24_recommandes
           where t123_le is not null and statut = 'envoye' and t123_le < now() - interval '2 minutes'
           order by suivi_maj nulls first limit 100) x;
  if nums is not null then
    rid := net.http_post(url := 'https://api.track123.com/gateway/open-api/tk/v2/track/query',
      headers := jsonb_build_object('Track123-Api-Secret', btrim(c.cle), 'Content-Type', 'application/json', 'accept', 'application/json'),
      body := jsonb_build_object('trackNos', nums, 'queryPageSize', 100));
    insert into public.lp24_track123_requetes(rid, type) values (rid, 'query');
    n := n + jsonb_array_length(nums);
  end if;
  return n;
end $f$;

-- 2) Lit les réponses et met à jour les recommandés
create or replace function public.lp24_t123_traiter() returns integer
language plpgsql security definer set search_path = public, extensions as $f$
declare q record; js jsonb; t jsonb; ev jsonb; st text; dt timestamptz; liv timestamptz; n int := 0;
begin
  for q in select rq.rid, rq.type, rs.status_code, rs.content
             from public.lp24_track123_requetes rq join net._http_response rs on rs.id = rq.rid loop
    begin
      js := q.content::jsonb;
      if q.type = 'import' and (q.status_code <> 200 or coalesce(js->>'code','') <> '00000') then
        update public.lp24_recommandes set suivi_code = 'T123_ERR', suivi_label = 'Track123 : ' || left(coalesce(js->>'msg', 'refus (' || q.status_code || ')'), 120), suivi_maj = now()
         where t123_le > now() - interval '1 day' and suivi_code is distinct from 'T123';
      elsif q.type = 'import' then
        -- numéros refusés par Track123 (format inconnu…) : on le signale
        for t in select * from jsonb_array_elements(coalesce(js->'data'->'rejected', '[]'::jsonb)) loop
          if coalesce(t->'error'->>'code','') <> 'A0400' then  -- A0400 = déjà enregistré : sans gravité
            update public.lp24_recommandes set suivi_code = 'T123_ERR', suivi_label = 'Track123 : ' || left(coalesce(t->'error'->>'msg','numéro refusé'), 120), suivi_maj = now()
             where regexp_replace(upper(numero), '[^A-Z0-9]', '', 'g') = t->>'trackNo';
          end if;
        end loop;
      elsif q.status_code = 200 then
        for t in select * from jsonb_array_elements(coalesce(js->'data'->'accepted'->'content', '[]'::jsonb)) loop
          st := t->>'transitStatus';
          ev := t->'localLogisticsInfo'->'trackingDetails'->0;
          dt := nullif(ev->>'eventTimeZeroUTC','')::timestamptz;
          liv := nullif(t->>'deliveredTime','')::timestamp at time zone 'Europe/Paris';
          update public.lp24_recommandes set
                 suivi_code = 'T123', suivi_maj = now(),
                 suivi_label = coalesce(nullif(ev->>'eventDetail',''), case st when 'DELIVERED' then 'Distribué' when 'NO_RECORD' then 'Pas encore d''information' else st end),
                 suivi_date = coalesce(dt, suivi_date),
                 statut = case when statut = 'envoye' and st = 'DELIVERED' then 'distribue' else statut end,
                 distribue_le = case when statut = 'envoye' and st = 'DELIVERED' then coalesce((liv at time zone 'Europe/Paris')::date, (now() at time zone 'Europe/Paris')::date) else distribue_le end,
                 maj = now()
           where regexp_replace(upper(numero), '[^A-Z0-9]', '', 'g') = t->>'trackNo';
          n := n + 1;
        end loop;
      end if;
    exception when others then null;
    end;
    delete from public.lp24_track123_requetes where rid = q.rid;
  end loop;
  return n;
end $f$;

-- 3) Appelable depuis l'appli
create or replace function public.lp24_t123_maintenant(p_etape text default 'lancer') returns jsonb
language plpgsql security definer set search_path = public as $f$
declare c record;
begin
  if not public.lp24_acces_recommandes() then raise exception 'Accès refusé'; end if;
  select par_mois, (cle like '<<%') as sans_cle into c from public.lp24_track123_config where id = 1;
  if p_etape = 'traiter' then return jsonb_build_object('n', public.lp24_t123_traiter(), 'utilise', public.lp24_t123_utilise(), 'plafond', c.par_mois); end if;
  if p_etape = 'compteur' then return jsonb_build_object('utilise', public.lp24_t123_utilise(), 'plafond', c.par_mois, 'cle', not c.sans_cle); end if;
  return jsonb_build_object('n', public.lp24_t123_lancer(), 'utilise', public.lp24_t123_utilise(), 'plafond', c.par_mois);
end $f$;
revoke all on function public.lp24_t123_lancer() from public, anon, authenticated;
revoke all on function public.lp24_t123_traiter() from public, anon, authenticated;
revoke all on function public.lp24_t123_utilise() from public, anon;
grant execute on function public.lp24_t123_maintenant(text) to authenticated;

-- 4) Les prioritaires sont suivis par Track123 : La Poste ne les écrase plus (en attendant sa validation)
create or replace function public.lp24_suivi_lancer() returns integer
language plpgsql security definer set search_path = public, extensions as $f$
declare k text; r record; rid bigint; n int := 0;
begin
  select okapi_key into k from public.lp24_laposte_config where id = 1;
  if k is null or k like '<<%' or btrim(k) = '' then return -1; end if;
  delete from public.lp24_laposte_requetes where le < now() - interval '1 day';
  for r in select id, numero from public.lp24_recommandes
            where statut = 'envoye' and envoye_le > current_date - 180 and coalesce(numero,'') <> '' and t123_le is null
            order by suivi_maj nulls first limit 300 loop
    rid := net.http_get(
      url     := 'https://api.laposte.fr/suivi/v2/idships/' || regexp_replace(upper(r.numero), '[^A-Z0-9]', '', 'g') || '?lang=fr_FR',
      headers := jsonb_build_object('X-Okapi-Key', btrim(k), 'Accept', 'application/json'));
    insert into public.lp24_laposte_requetes(rid, rec_id) values (rid, r.id) on conflict do nothing;
    n := n + 1;
  end loop;
  return n;
end $f$;

-- 5) Automatique : 7h05 et 13h05 (heure d'hiver), lecture des réponses toutes les 10 min
do $c$ begin
  perform cron.unschedule(jobname) from cron.job where jobname in ('lp24_t123_lancer','lp24_t123_traiter');
  perform cron.schedule('lp24_t123_lancer',  '5 6,12 * * *', 'select public.lp24_t123_lancer()');
  perform cron.schedule('lp24_t123_traiter', '*/10 * * * *', 'select public.lp24_t123_traiter()');
end $c$;

notify pgrst, 'reload schema';

-- ─────────────────────────────────────────────────────────────────────
--  ÉTAPE FINALE : remplace <<COLLE TA CLE ICI>> par ta clé Track123 (Developers → API), puis Run :
--
--  update public.lp24_track123_config set cle = '<<COLLE TA CLE ICI>>' where id = 1;
-- ─────────────────────────────────────────────────────────────────────

-- Vérification : doit afficher « Installé »
select 'Installé' as resultat,
       case when cle like '<<%' then 'Clé Track123 à coller (étape finale)' else 'Clé Track123 enregistrée' end as cle,
       par_mois || ' nouveaux suivis max par mois' as plafond
  from public.lp24_track123_config where id = 1;
