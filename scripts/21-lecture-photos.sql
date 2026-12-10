-- ════════════════════════════════════════════════════════════════════
--  21 · Lecture des photos de recommandés (Google Cloud Vision) — plafonnée
--  • lit le numéro, le destinataire et l'expéditeur, écriture manuscrite comprise ;
--  • NE PEUT PAS devenir payant : au-delà de 30 lectures par jour ou de 900 par mois
--    (la part gratuite de Google est de 1 000 par mois), la lecture est refusée
--    et l'appli repasse toute seule sur la lecture gratuite du numéro seulement ;
--  • la clé Google ne se colle QUE dans Supabase (étape finale ci-dessous).
--  Prérequis : script 19. À lancer une fois dans Supabase → SQL Editor.
-- ════════════════════════════════════════════════════════════════════

create extension if not exists http with schema extensions;

-- Clé Google (jamais lisible depuis l'appli)
create table if not exists public.lp24_vision_config (
  id       int primary key default 1 check (id = 1),
  cle      text not null default '<<COLLE TA CLE ICI>>',
  par_jour int  not null default 30,
  par_mois int  not null default 900
);
insert into public.lp24_vision_config (id) values (1) on conflict do nothing;
alter table public.lp24_vision_config enable row level security;
revoke all on public.lp24_vision_config from anon, authenticated;

-- Compteur des lectures (par jour)
create table if not exists public.lp24_vision_compteur (
  jour date primary key,
  nb   int  not null default 0
);
alter table public.lp24_vision_compteur enable row level security;
revoke all on public.lp24_vision_compteur from anon, authenticated;

create or replace function public.lp24_lire_photo(p_image text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $f$
declare c record; jour_nb int; mois_nb int; rep extensions.http_response; js jsonb; aujourd date := (now() at time zone 'Europe/Paris')::date;
begin
  if not public.lp24_acces_recommandes() then raise exception 'Accès refusé'; end if;
  select * into c from public.lp24_vision_config where id = 1;
  if c.cle is null or c.cle like '<<%' or btrim(c.cle) = '' then return jsonb_build_object('ok', false, 'erreur', 'NOCLE'); end if;
  select coalesce(sum(nb) filter (where jour = aujourd), 0),
         coalesce(sum(nb) filter (where date_trunc('month', jour) = date_trunc('month', aujourd)), 0)
    into jour_nb, mois_nb from public.lp24_vision_compteur;
  -- Plafonds : jamais au-delà de la part gratuite
  if jour_nb >= c.par_jour or mois_nb >= c.par_mois then
    return jsonb_build_object('ok', false, 'erreur', 'PLAFOND', 'utilise', mois_nb, 'plafond', c.par_mois);
  end if;
  if length(coalesce(p_image, '')) > 4000000 then return jsonb_build_object('ok', false, 'erreur', 'IMAGE'); end if;
  -- On compte AVANT l'appel : même une lecture en erreur est comptée (prudence)
  insert into public.lp24_vision_compteur(jour, nb) values (aujourd, 1)
    on conflict (jour) do update set nb = public.lp24_vision_compteur.nb + 1;
  perform extensions.http_set_curlopt('CURLOPT_TIMEOUT_MS', '7000');
  select * into rep from extensions.http_post(
    'https://vision.googleapis.com/v1/images:annotate?key=' || btrim(c.cle),
    jsonb_build_object('requests', jsonb_build_array(jsonb_build_object(
      'image', jsonb_build_object('content', p_image),
      'features', jsonb_build_array(jsonb_build_object('type', 'DOCUMENT_TEXT_DETECTION')),
      'imageContext', jsonb_build_object('languageHints', jsonb_build_array('fr'))))))::text,
    'application/json');
  if rep.status <> 200 then
    return jsonb_build_object('ok', false, 'erreur', 'GOOGLE_' || rep.status, 'utilise', mois_nb + 1, 'plafond', c.par_mois);
  end if;
  js := rep.content::jsonb;
  return jsonb_build_object('ok', true,
    'texte', coalesce(js->'responses'->0->'fullTextAnnotation'->>'text', ''),
    'utilise', mois_nb + 1, 'plafond', c.par_mois);
exception when others then
  return jsonb_build_object('ok', false, 'erreur', left(sqlerrm, 200));
end $f$;
revoke all on function public.lp24_lire_photo(text) from public, anon;
grant execute on function public.lp24_lire_photo(text) to authenticated;

notify pgrst, 'reload schema';

-- ─────────────────────────────────────────────────────────────────────
--  ÉTAPE FINALE : remplace <<COLLE TA CLE ICI>> par ta clé Google (Cloud Vision), puis Run :
--
--  update public.lp24_vision_config set cle = '<<COLLE TA CLE ICI>>' where id = 1;
-- ─────────────────────────────────────────────────────────────────────

-- Vérification : doit afficher « Installé »
select 'Installé' as resultat,
       case when cle like '<<%' then 'Clé Google à coller (étape finale)' else 'Clé Google enregistrée' end as cle,
       par_jour || ' lectures max par jour, ' || par_mois || ' par mois' as plafonds
  from public.lp24_vision_config where id = 1;
