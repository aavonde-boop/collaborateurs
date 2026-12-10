-- ════════════════════════════════════════════════════════════════════
--  22 · Compteur des lectures de photos (affiché dans Recommandés)
--  • permet à l'appli d'afficher « Lectures photo : x/900 ce mois · y/30 aujourd'hui » ;
--  • lecture seule : ne modifie rien. Prérequis : script 21.
--  À lancer une fois dans Supabase → SQL Editor.
-- ════════════════════════════════════════════════════════════════════

create or replace function public.lp24_compteur_lectures() returns jsonb
language plpgsql stable security definer set search_path = public as $f$
declare c record; j int; m int; aujourd date := (now() at time zone 'Europe/Paris')::date;
begin
  if not public.lp24_acces_recommandes() then raise exception 'Accès refusé'; end if;
  select par_jour, par_mois into c from public.lp24_vision_config where id = 1;
  select coalesce(sum(nb) filter (where jour = aujourd), 0),
         coalesce(sum(nb) filter (where date_trunc('month', jour) = date_trunc('month', aujourd)), 0)
    into j, m from public.lp24_vision_compteur;
  return jsonb_build_object('jour', j, 'mois', m, 'par_jour', coalesce(c.par_jour, 30), 'par_mois', coalesce(c.par_mois, 900));
end $f$;
revoke all on function public.lp24_compteur_lectures() from public, anon;
grant execute on function public.lp24_compteur_lectures() to authenticated;

notify pgrst, 'reload schema';

-- Vérification : doit afficher le compteur du mois
select public.lp24_compteur_lectures() as compteur;
