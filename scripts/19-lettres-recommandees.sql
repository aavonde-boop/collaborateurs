-- ════════════════════════════════════════════════════════════════════
--  19 · Lettres recommandées
--  • crée la table de suivi des lettres recommandées envoyées par l'accueil de Levallois,
--    et celle de leurs photos (preuve de dépôt, accusé de réception) ;
--  • accès réservé aux comptes de l'application (Réglages → Comptes).
--  À lancer une fois dans Supabase → SQL Editor. Ne touche à aucune autre donnée.
-- ════════════════════════════════════════════════════════════════════

create table if not exists public.lp24_recommandes (
  id           text primary key,
  site         text not null default 'Levallois',
  numero       text not null,
  envoye_le    date not null default current_date,
  type         text not null default 'R1',
  avec_ar      boolean not null default true,
  destinataire text not null default '',
  adresse      text not null default '',
  objet        text not null default '',
  demandeur    text not null default '',
  service      text not null default '',
  note         text not null default '',
  statut       text not null default 'envoye',
  distribue_le date,
  cree_par     text not null default '',
  cree_le      timestamptz not null default now(),
  maj          timestamptz not null default now()
);
create index if not exists lp24_recommandes_envoye on public.lp24_recommandes (envoye_le desc);

-- Qui a le droit : tout compte enregistré dans Réglages → Comptes
create or replace function public.lp24_acces_recommandes() returns boolean
language plpgsql stable security definer set search_path = public as $f$
declare em text;
begin
  if coalesce(current_setting('request.jwt.claims', true), '') = '' then return true; end if;  -- SQL Editor
  em := public.lp24_email_appelant();
  return exists (
    select 1 from public.lp24_settings s,
           jsonb_array_elements(coalesce(public.lp24_json(s.data)->'users', '[]'::jsonb)) e
     where s.id = 1 and lower(trim(e->>'email')) = em
       and coalesce(e->>'role','user') <> 'fleet'
       and coalesce(nullif(e->>'site',''),'Levallois') <> 'Hexagone');
end $f$;

alter table public.lp24_recommandes enable row level security;
revoke all on public.lp24_recommandes from anon;
drop policy if exists "recommandes" on public.lp24_recommandes;
create policy "recommandes" on public.lp24_recommandes for all to authenticated
  using ((select public.lp24_acces_recommandes())) with check ((select public.lp24_acces_recommandes()));
grant select, insert, update, delete on public.lp24_recommandes to authenticated;

-- Photos (preuve de dépôt, accusé de réception), à part pour garder la liste légère
create table if not exists public.lp24_recommandes_photos (
  id      text primary key,
  rec_id  text not null references public.lp24_recommandes(id) on delete cascade,
  type    text not null,
  data    text not null,
  le      timestamptz not null default now()
);
create index if not exists lp24_recommandes_photos_rec on public.lp24_recommandes_photos (rec_id);
alter table public.lp24_recommandes_photos enable row level security;
revoke all on public.lp24_recommandes_photos from anon;
drop policy if exists "recommandes_photos" on public.lp24_recommandes_photos;
create policy "recommandes_photos" on public.lp24_recommandes_photos for all to authenticated
  using ((select public.lp24_acces_recommandes())) with check ((select public.lp24_acces_recommandes()));
grant select, insert, update, delete on public.lp24_recommandes_photos to authenticated;

-- Prévient l'API que de nouvelles tables existent
notify pgrst, 'reload schema';

-- Vérification : doit afficher « Installé »
select 'Installé' as resultat, count(*) as recommandes from public.lp24_recommandes;
