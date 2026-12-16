-- ═══════════════════════════════════════════════════════════════════
--  25 · Nettoyage Track123
--  Supprime tout ce que le script 23 (Track123, abandonné) avait créé :
--  tâches automatiques, fonctions, tables et colonnes. Sans effet sur le
--  suivi La Poste (scripts 20 et 24), qui reste actif.
--  Peut être lancé plusieurs fois sans risque.
-- ═══════════════════════════════════════════════════════════════════

do $c$ begin
  perform cron.unschedule(jobname) from cron.job where jobname in ('lp24_t123_lancer','lp24_t123_traiter');
end $c$;

drop function if exists public.lp24_t123_maintenant(text);
drop function if exists public.lp24_t123_lancer();
drop function if exists public.lp24_t123_traiter();
drop function if exists public.lp24_t123_utilise();
drop table if exists public.lp24_track123_requetes;
drop table if exists public.lp24_track123_config;

alter table public.lp24_recommandes drop column if exists prioritaire;
alter table public.lp24_recommandes drop column if exists t123_le;
update public.lp24_recommandes set suivi_code = null where suivi_code = 'T123_ERR';

notify pgrst, 'reload schema';
select 'Nettoyé' as resultat;
