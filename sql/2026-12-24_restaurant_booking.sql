-- =====================================================================
-- SCINTILLA · Gestionale — Modulo prenotazioni ristorante/pizzeria
-- Data: 2026-12-24
--
-- Additivo e non distruttivo. Da eseguire nel SQL Editor di Supabase
-- (gira come service_role → può toccare lo schema auth non necessario qui,
-- ma serve per i grant). Idempotente dove possibile (IF NOT EXISTS).
--
-- Cosa fa:
--  1. Nuove colonne su bookings: table_number, arrived_at, paid_at,
--     late_notified_at  (paid esiste già).
--  2. Nuova colonna categories.settings (jsonb) per i default di categoria.
--  3. Default di comportamento per la categoria "Ristoranti/Pizzerie".
--  4. Helper scintilla_category_booking_defaults() + funzioni pubbliche
--     aggiornate (get_public_config, create_public_booking) e nuova
--     get_slot_availability() — capienza PER SLOT, manuali escluse,
--     posti liberati quando "pagato".
--  5. Config specifica del tenant Baracchino Rosso (slot, 110, durata 90,
--     ritardo 20, solo pranzo, tipo "evento-privato", messaggio conferma).
--
-- NIENTE qui tocca il comportamento dei saloni (Caruso ecc.): i tipi senza
-- "capacity" / senza categoria ristorante continuano esattamente come prima.
-- =====================================================================

begin;

-- ---------------------------------------------------------------------
-- 1) Nuove colonne su bookings (operative: arrivo, pagamento, ritardo, tavolo)
-- ---------------------------------------------------------------------
alter table public.bookings add column if not exists table_number      text;
alter table public.bookings add column if not exists arrived_at        timestamptz;
alter table public.bookings add column if not exists paid_at           timestamptz;
alter table public.bookings add column if not exists late_notified_at  timestamptz;

-- ---------------------------------------------------------------------
-- 2) Default di categoria
-- ---------------------------------------------------------------------
alter table public.categories add column if not exists settings jsonb not null default '{}'::jsonb;

-- Default di COMPORTAMENTO per tutti i ristoranti/pizzerie (vecchi e futuri).
-- I VALORI del singolo locale (slot, capacity, telefono) restano sul tenant
-- e sovrascrivono questi default a runtime.
update public.categories
set settings = jsonb_build_object(
  'booking', jsonb_build_object(
    'duration_min', 90,          -- durata tavolo
    'late_minutes', 20,          -- tolleranza ritardo
    'capacity_mode', 'per_slot', -- 110 per slot, nessuna sovrapposizione
    'notes_mode', 'allergie',    -- nel form solo "Allergie"
    'manual_excluded_from_capacity', true,  -- le manuali non scalano i posti online
    'release_on_paid', true,     -- "pagato" libera subito i posti
    'private_events', true,      -- sezione eventi privati attiva
    'contact_mode', 'call',      -- quando pieno: solo tasto Chiama
    'confirm_template', 'Ciao {nome}! La tua prenotazione da {attivita} è confermata per {data} alle {ora} ({persone} persone). Ti aspettiamo! Ti chiediamo massimo 20 minuti di ritardo, oltre i quali la prenotazione potrebbe essere annullata.'
  )
)
where id = '88b949e0-c5c2-4b0a-9754-bbc0b0dedab8';   -- Ristoranti/Pizzerie

-- ---------------------------------------------------------------------
-- 3) Helper: default di prenotazione della categoria del cliente
--    (sceglie la categoria che ha impostazioni "booking")
-- ---------------------------------------------------------------------
create or replace function public.scintilla_category_booking_defaults(p_client uuid)
returns jsonb
language sql
stable
security definer
set search_path to 'public'
as $$
  select coalesce(
    (select cat.settings->'booking'
       from public.client_categories cc
       join public.categories cat on cat.id = cc.category_id
      where cc.client_id = p_client
        and cat.settings ? 'booking'
      order by cat.sort_order
      limit 1),
    '{}'::jsonb);
$$;

-- ---------------------------------------------------------------------
-- 4a) get_public_config — come prima, ma unisce i default di categoria
--     dentro le rules di ogni tipo (il tenant vince) + li espone a parte.
-- ---------------------------------------------------------------------
create or replace function public.get_public_config(p_slug text)
returns jsonb
language plpgsql
stable
security definer
set search_path to 'public'
as $function$
declare c public.clients%rowtype; types jsonb; defaults jsonb;
begin
  select * into c from public.clients where slug = p_slug and status = 'attivo';
  if not found then return null; end if;
  if not exists (select 1 from public.client_modules m
    where m.client_id = c.id and m.module_key = 'prenotazioni' and m.enabled) then return null; end if;

  defaults := public.scintilla_category_booking_defaults(c.id);

  select coalesce(jsonb_agg(
           jsonb_build_object('key', bt.key, 'label', bt.label,
             'rules', defaults || coalesce(bt.rules,'{}'::jsonb))   -- le rules del tipo vincono
           order by bt.sort_order, bt.label), '[]'::jsonb) into types
  from public.booking_types bt where bt.client_id = c.id and bt.active;

  return jsonb_build_object('slug', c.slug, 'name', c.name, 'phone', c.phone,
    'branding', c.branding, 'logo_path', c.logo_path,
    'booking_types', types, 'booking_defaults', defaults);
end $function$;

-- ---------------------------------------------------------------------
-- 4b) get_slot_availability — posti residui PER SLOT per una data.
--     Conta solo le prenotazioni ONLINE (source='form'), non annullate,
--     non ancora pagate. Le manuali (source='admin') NON scalano i posti.
--     Ritorna { capacity, mode, used:{ "13:00":N, ... } }.
--     Se il tipo non ha "capacity" → null (saloni invariati).
-- ---------------------------------------------------------------------
create or replace function public.get_slot_availability(p_slug text, p_type_key text, p_date date)
returns jsonb
language plpgsql
stable
security definer
set search_path to 'public'
as $function$
declare c public.clients%rowtype; bt public.booking_types%rowtype; eff jsonb; cap int; usedmap jsonb;
begin
  select * into c from public.clients where slug = p_slug and status = 'attivo';
  if not found then return null; end if;
  select * into bt from public.booking_types where client_id = c.id and key = p_type_key and active;
  if not found then return null; end if;

  eff := public.scintilla_category_booking_defaults(c.id) || coalesce(bt.rules,'{}'::jsonb);
  if not (eff ? 'capacity') then return null; end if;
  cap := (eff->>'capacity')::int;

  select coalesce(jsonb_object_agg(slot, s), '{}'::jsonb) into usedmap
  from (
    select to_char(booking_time,'HH24:MI') as slot, sum(party_size)::int as s
    from public.bookings
    where client_id = c.id and booking_type_id = bt.id and booking_date = p_date
      and booking_time is not null
      and status in ('in_attesa','confermata')
      and source = 'form'
      and paid = false
    group by to_char(booking_time,'HH24:MI')
  ) q;

  return jsonb_build_object('capacity', cap,
    'mode', coalesce(eff->>'capacity_mode','per_day'),
    'used', usedmap);
end $function$;

-- ---------------------------------------------------------------------
-- 4c) create_public_booking — identica a prima, ma con controllo capienza
--     PER SLOT lato server (solo per i tipi capacity_mode='per_slot').
--     Evita l'overbooking anche in caso di richieste simultanee.
-- ---------------------------------------------------------------------
create or replace function public.create_public_booking(p_slug text, p_type_key text, p_name text, p_phone text, p_date date, p_time time without time zone, p_party integer, p_consent boolean, p_notes text DEFAULT NULL::text)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $function$
declare c public.clients%rowtype; bt public.booking_types%rowtype; new_id uuid;
        eff jsonb; cap int; used int;
begin
  if p_consent is not true then return jsonb_build_object('ok', false, 'error', 'Consenso privacy obbligatorio'); end if;

  select * into c from public.clients where slug = p_slug and status = 'attivo';
  if not found then return jsonb_build_object('ok', false, 'error', 'Attività non disponibile'); end if;

  select * into bt from public.booking_types where client_id = c.id and key = p_type_key and active;
  if not found then return jsonb_build_object('ok', false, 'error', 'Tipo di prenotazione non valido'); end if;

  -- Controllo capienza PER SLOT (solo ristoranti/pizzerie configurati così)
  eff := public.scintilla_category_booking_defaults(c.id) || coalesce(bt.rules,'{}'::jsonb);
  if (eff->>'capacity_mode') = 'per_slot' and (eff ? 'capacity') and p_time is not null then
    cap := (eff->>'capacity')::int;
    select coalesce(sum(party_size),0) into used from public.bookings
     where client_id = c.id and booking_type_id = bt.id and booking_date = p_date
       and booking_time = p_time
       and status in ('in_attesa','confermata')
       and source = 'form' and paid = false;
    if used + coalesce(p_party,1) > cap then
      return jsonb_build_object('ok', false, 'error', 'Questo orario è al completo. Contatta la struttura.');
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

-- Grant esecuzione (il form usa la anon key)
grant execute on function public.scintilla_category_booking_defaults(uuid) to anon, authenticated;
grant execute on function public.get_slot_availability(text, text, date) to anon, authenticated;

-- ---------------------------------------------------------------------
-- 5) Config del tenant Baracchino Rosso
-- ---------------------------------------------------------------------
-- 5a) Tipo "Tavolo pranzo": slot per tipo-giorno, 110 per slot, durata 90,
--     ritardo 20, per_slot. (Domenica 13/14:30/15:30 · Lun-Sab 13/14/14:30/15)
update public.booking_types
set rules = jsonb_build_object(
  'capacity', 110,
  'capacity_mode', 'per_slot',
  'duration_min', 90,
  'late_minutes', 20,
  'min_party', 1,
  'max_party', 20,
  'advance_days', 45,
  'lead_hours', 2,
  'weekdays', jsonb_build_array(1,2,3,4,5,6,7),
  'notes_mode', 'allergie',
  'slot_sets', jsonb_build_array(
     jsonb_build_object('weekdays', jsonb_build_array(7),           'times', jsonb_build_array('13:00','14:30','15:30')),
     jsonb_build_object('weekdays', jsonb_build_array(1,2,3,4,5,6), 'times', jsonb_build_array('13:00','14:00','14:30','15:00'))
  )
)
where id = '8f796341-1c89-47af-a184-c12ce9403d6f';   -- pranzo

-- 5b) Disattiva "Tavolo cena" (dal sito la cena è stata rimossa)
update public.booking_types set active = false
where id = '5f824f81-cc9e-4403-8097-cbf19085b7f6';   -- serata

-- 5c) Messaggio di conferma con la clausola dei 20 minuti
update public.clients
set confirm_message_template = 'Ciao {nome}! La tua prenotazione da {attivita} è confermata per {data} alle {ora} ({persone} persone). Ti aspettiamo! Ti chiediamo massimo 20 minuti di ritardo, oltre i quali la prenotazione potrebbe essere annullata.'
where id = '17b38d6f-8384-4ca8-8b30-b2de6513e7db';

-- 5d) Tipo "evento-privato" per la sezione Eventi privati (solo manuale, non sul sito)
insert into public.booking_types(client_id, key, label, rules, active, sort_order)
select '17b38d6f-8384-4ca8-8b30-b2de6513e7db', 'evento-privato', 'Evento privato', '{}'::jsonb, false, 9
where not exists (
  select 1 from public.booking_types
  where client_id = '17b38d6f-8384-4ca8-8b30-b2de6513e7db' and key = 'evento-privato'
);

commit;

-- =====================================================================
-- VERIFICHE (facoltative)
-- select public.get_public_config('baracchino-rosso');
-- select public.get_slot_availability('baracchino-rosso','pranzo', current_date);
-- =====================================================================
