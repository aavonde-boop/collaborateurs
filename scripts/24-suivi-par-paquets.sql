-- ═══════════════════════════════════════════════════════════════════
--  24 · Suivi La Poste par petits paquets
--  La Poste refuse les demandes envoyées toutes en même temps (erreur 429).
--  • 4 recommandés vérifiés par minute, de 6h à 18h (heure de Paris en hiver) ;
--  • chaque recommandé en cours est revérifié toutes les 5 heures environ ;
--  • une demande refusée est simplement retentée la minute suivante.
--  Prérequis : script 20 (avec la clé La Poste). Ne contient aucune clé.
-- ═══════════════════════════════════════════════════════════════════

create or replace function public.lp24_suivi_lancer() returns integer
language plpgsql security definer set search_path = public, extensions as $f$
declare k text; r record; rid bigint; n int := 0;
begin
  select okapi_key into k from public.lp24_laposte_config where id = 1;
  if k is null or k like '<<%' or btrim(k) = '' then return -1; end if;
  delete from public.lp24_laposte_requetes where le < now() - interval '1 day';
  for r in select x.id, x.numero from public.lp24_recommandes x
            where x.statut = 'envoye' and x.envoye_le > current_date - 180 and coalesce(x.numero,'') <> ''
              and (x.suivi_maj is null or x.suivi_maj < now() - interval '5 hours' or x.suivi_code in ('CLE','MANUEL'))
              and not exists (select 1 from public.lp24_laposte_requetes q where q.rec_id = x.id)
            order by x.suivi_maj nulls first limit 4 loop
    rid := net.http_get(
      url     := 'https://api.laposte.fr/suivi/v2/idships/' || regexp_replace(upper(r.numero), '[^A-Z0-9]', '', 'g') || '?lang=fr_FR',
      headers := jsonb_build_object('X-Okapi-Key', btrim(k), 'Accept', 'application/json'));
    insert into public.lp24_laposte_requetes(rid, rec_id) values (rid, r.id) on conflict do nothing;
    n := n + 1;
  end loop;
  return n;
end $f$;
revoke all on function public.lp24_suivi_lancer() from public, anon, authenticated;
do $c$ begin
  perform cron.unschedule(jobname) from cron.job where jobname in ('lp24_suivi_lancer','lp24_suivi_traiter');
  perform cron.schedule('lp24_suivi_lancer',  '* 5-17 * * *', 'select public.lp24_suivi_lancer()');
  perform cron.schedule('lp24_suivi_traiter', '* * * * *',    'select public.lp24_suivi_traiter()');
end $c$;
update public.lp24_recommandes set suivi_label = null, suivi_code = null, suivi_maj = null where suivi_label ilike '%vélo%';
select 'Installé' as resultat;
