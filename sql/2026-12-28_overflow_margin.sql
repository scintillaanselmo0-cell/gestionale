-- =====================================================================
-- SCINTILLA · Gestionale — Capienza per-slot con MARGINE EXTRA (max 5)
-- Data: 2026-12-28
--
-- Regola (categoria Ristoranti/Pizzerie, vale per tutti i tenant):
--   used = coperti online (source='form', non pagati) nello slot
--   cap  = capacity del tipo (es. 110)
--   margin = overflow_margin (default categoria = 5)
--     • used >= cap                   -> BLOCCATA (contatta la struttura)
--     • used < cap e used+party <= cap+margin -> CONFERMATA (sfora max 'margin')
--     • used < cap ma used+party > cap+margin -> BLOCCATA (contatta la struttura)
--   Il margine vale solo per la singola prenotazione che attraversa il tetto;
--   raggiunti/superati i 'cap' coperti, stop (niente altre, nemmeno entro il margine).
--
-- Additivo e idempotente. Eseguire nel SQL Editor di Supabase.
-- =====================================================================

begin;

-- 1) Default di categoria: aggiungo overflow_margin = 5 (riusabile per tutti i ristoranti)
update public.categories
set settings = jsonb_set(
      coalesce(settings,'{}'::jsonb),
      '{booking,overflow_margin}',
      '5'::jsonb,
      true)
where id = '88b949e0-c5c2-4b0a-9754-bbc0b0dedab8';   -- Ristoranti/Pizzerie

-- 2) create_public_booking con la nuova regola (blocco + margine)
create or replace function public.create_public_booking(p_slug text, p_type_key text, p_name text, p_phone text, p_date date, p_time time without time zone, p_party integer, p_consent boolean, p_notes text DEFAULT NULL::text)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $function$
declare c public.clients%rowtype; bt public.booking_types%rowtype; new_id uuid;
        eff jsonb; cap int; used int; margin int; req int;
begin
  if p_consent is not true then return jsonb_build_object('ok', false, 'error', 'Consenso privacy obbligatorio'); end if;

  select * into c from public.clients where slug = p_slug and status = 'attivo';
  if not found then return jsonb_build_object('ok', false, 'error', 'Attività non disponibile'); end if;

  select * into bt from public.booking_types where client_id = c.id and key = p_type_key and active;
  if not found then return jsonb_build_object('ok', false, 'error', 'Tipo di prenotazione non valido'); end if;

  -- Controllo capienza PER SLOT con margine (solo tipi capacity_mode='per_slot')
  eff := public.scintilla_category_booking_defaults(c.id) || coalesce(bt.rules,'{}'::jsonb);
  if (eff->>'capacity_mode') = 'per_slot' and (eff ? 'capacity') and p_time is not null then
    cap    := (eff->>'capacity')::int;
    margin := coalesce((eff->>'overflow_margin')::int, 0);
    req    := coalesce(p_party,1);
    select coalesce(sum(party_size),0) into used from public.bookings
     where client_id = c.id and booking_type_id = bt.id and booking_date = p_date
       and booking_time = p_time
       and status in ('in_attesa','confermata')
       and source = 'form' and paid = false;
    if used >= cap then
      return jsonb_build_object('ok', false, 'error', 'Al completo per questo orario. Contatta la struttura.');
    elsif used + req > cap + margin then
      return jsonb_build_object('ok', false, 'error', 'Posti non sufficienti per questo orario. Contatta la struttura.');
    end if;
  end if;

  insert into public.bookings(
    client_id, booking_type_id, customer_name, customer_phone,
    booking_date, booking_time, party_size, status,
    notes, consent_given, consent_at, source
  ) values (
    c.id, bt.id, trim(p_name), p_phone,
    p_date, p_time, coalesce(p_party,1), 'in_attesa',
    nullif(trim(p_notes),''), true, now(), 'form'
  ) returning id into new_id;

  return jsonb_build_object('ok', true, 'id', new_id);
exception when others then
  return jsonb_build_object('ok', false, 'error', SQLERRM);
end $function$;

commit;

-- Ricarica la cache dello schema (buona abitudine dopo modifiche a funzioni/colonne)
notify pgrst, 'reload schema';

-- VERIFICA: select public.get_public_config('baracchino-rosso');  -- deve mostrare overflow_margin:5 nelle rules
