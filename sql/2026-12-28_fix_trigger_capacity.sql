-- =====================================================================
-- SCINTILLA · Fix trigger bookings_before_ins — capienza per-slot + margine
-- Data: 2026-12-28
--
-- PROBLEMA: il trigger BEFORE INSERT su bookings faceva un controllo
-- capienza PER GIORNO, senza margine, contando anche manuali e pagate,
-- e bloccava con "Completo: restano N posti" PRIMA che la logica nuova
-- (per-slot + margine di create_public_booking) potesse funzionare.
--
-- FIX: sostituito SOLO il blocco capienza. Tutto il resto del trigger
-- (validazioni nome/telefono/data/orario/preavviso/giorni chiusi, ecc.)
-- è identico all'originale.
--   • capacity_mode = 'per_slot' (ristoranti, da default categoria):
--       conta solo lo stesso orario, solo online (source='form'),
--       solo non pagate; consente fino a capacity + overflow_margin.
--   • altrimenti: comportamento storico per-giorno INVARIATO.
--
-- Additivo/idempotente (CREATE OR REPLACE). Eseguire nel SQL Editor.
-- =====================================================================

create or replace function public.bookings_before_ins()
 returns trigger
 language plpgsql
as $function$
declare
  bt public.booking_types%rowtype;
  r jsonb; iso_dow int; minp int; maxp int; adv int; lead_h numeric; today date;
  t_from time; t_to time;
begin
  select * into bt from public.booking_types where id = new.booking_type_id;
  if not found then raise exception 'Tipo di prenotazione inesistente'; end if;
  if bt.client_id <> new.client_id then raise exception 'Tipo di prenotazione non appartiene a questa attività'; end if;

  -- >>> Prenotazione GIÀ PAGATA: va registrata sempre, senza i controlli
  --     di disponibilità (altrimenti si perde un pagamento Stripe).
  if coalesce(new.paid, false) then
    new.customer_phone := public.normalize_phone_it(new.customer_phone);
    if new.consent_given is true and new.consent_at is null then new.consent_at := now(); end if;
    new.updated_at := now();
    return new;
  end if;

  new.customer_phone := public.normalize_phone_it(new.customer_phone);
  if new.source = 'form' and new.customer_phone is null then raise exception 'Numero di telefono non valido'; end if;
  if new.customer_name is null or length(trim(new.customer_name)) = 0 then raise exception 'Il nome è obbligatorio'; end if;

  r    := coalesce(bt.rules, '{}'::jsonb);
  minp := coalesce((r->>'min_party')::int, 1);
  maxp := coalesce((r->>'max_party')::int, 999);
  if new.party_size < minp or new.party_size > maxp then
    raise exception 'Numero persone non valido (min %, max %)', minp, maxp;
  end if;

  if new.consent_given is true and new.consent_at is null then new.consent_at := now(); end if;

  if new.source = 'form' then
    if not bt.active then raise exception 'Tipo di prenotazione non attivo'; end if;
    if new.consent_given is not true then raise exception 'Consenso privacy obbligatorio'; end if;

    today := (now() at time zone 'Europe/Rome')::date;
    if new.booking_date < today then raise exception 'Non è possibile prenotare per una data passata'; end if;

    adv := coalesce((r->>'advance_days')::int, 365);
    if new.booking_date > today + adv then raise exception 'Data troppo lontana (max % giorni)', adv; end if;

    -- chiusura extra per data specifica (festività)
    if (r ? 'closed_dates') and exists (
      select 1 from jsonb_array_elements_text(r->'closed_dates') d where d = to_char(new.booking_date,'YYYY-MM-DD')
    ) then
      raise exception '% non disponibile in questa data', bt.label;
    end if;

    -- giorno chiuso, a meno che la data non sia tra le aperture extra (open_dates)
    iso_dow := extract(isodow from new.booking_date);
    if r ? 'weekdays'
       and not exists (select 1 from jsonb_array_elements_text(r->'weekdays') e where e::int = iso_dow)
       and not ((r ? 'open_dates') and exists (
         select 1 from jsonb_array_elements_text(r->'open_dates') d where d = to_char(new.booking_date,'YYYY-MM-DD')
       )) then
      raise exception '% non disponibile in questo giorno', bt.label;
    end if;

    if new.booking_time is not null then
      if r ? 'windows' then
        if not exists (
          select 1 from jsonb_array_elements(r->'windows') w
          where new.booking_time >= (w->>'from')::time
            and new.booking_time <= (w->>'to')::time
        ) then
          raise exception 'Orario non disponibile per %', bt.label;
        end if;
      else
        -- usa la finestra del FORM (time_from_book/time_to_book) con fallback a time_from/time_to
        t_from := coalesce((r->>'time_from_book')::time, (r->>'time_from')::time);
        t_to   := coalesce((r->>'time_to_book')::time,   (r->>'time_to')::time);
        if t_from is not null and new.booking_time < t_from then
          raise exception 'Orario troppo presto (dalle %)', to_char(t_from,'HH24:MI');
        end if;
        if t_to is not null and new.booking_time > t_to then
          raise exception 'Orario troppo tardi (fino alle %)', to_char(t_to,'HH24:MI');
        end if;
      end if;
    end if;

    lead_h := coalesce((r->>'lead_hours')::numeric, 0);
    if lead_h > 0 and new.booking_time is not null and new.booking_date = today
       and (new.booking_date + new.booking_time) < ((now() at time zone 'Europe/Rome') + make_interval(hours => lead_h::int)) then
      raise exception 'Serve almeno % ore di preavviso', lead_h;
    end if;

    -- ===== CONTROLLO CAPIENZA (MODIFICATO) =====
    if r ? 'capacity' then
      declare
        eff    jsonb := public.scintilla_category_booking_defaults(new.client_id) || r;
        cap    int   := (eff->>'capacity')::int;
        margin int   := coalesce((eff->>'overflow_margin')::int, 0);
        used   int;
      begin
        if (eff->>'capacity_mode') = 'per_slot' then
          -- per-slot: stesso orario, solo online, solo non pagate; margine extra
          select coalesce(sum(party_size),0) into used from public.bookings
          where client_id = new.client_id and booking_type_id = new.booking_type_id
            and booking_date = new.booking_date and booking_time = new.booking_time
            and status in ('in_attesa','confermata')
            and source = 'form' and paid = false;
          if used >= cap or used + new.party_size > cap + margin then
            raise exception 'Completo: contatta la struttura';
          end if;
        else
          -- comportamento storico PER-GIORNO (altri clienti) INVARIATO
          select coalesce(sum(party_size),0) into used from public.bookings
          where client_id = new.client_id and booking_type_id = new.booking_type_id
            and booking_date = new.booking_date and status in ('in_attesa','confermata');
          if used + new.party_size > cap then
            raise exception 'Completo: restano % posti', greatest(cap - used, 0);
          end if;
        end if;
      end;
    end if;
    -- ===== FINE CONTROLLO CAPIENZA =====
  end if;

  new.updated_at := now();
  return new;
end $function$;

notify pgrst, 'reload schema';
