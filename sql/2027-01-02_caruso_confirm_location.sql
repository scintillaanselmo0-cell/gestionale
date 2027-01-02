-- =====================================================================
-- SCINTILLA · Nota SEDE nell'email di conferma appuntamento (config per-cliente)
-- Data: 2027-01-02
--
-- Aggiunge clients.confirm_location (jsonb): se presente, l'edge function
-- stripe-webhook-pay la mostra nell'email di conferma appuntamento.
-- Multi-tenant: vale solo per i clienti che lo impostano (qui: Caruso).
-- =====================================================================

alter table public.clients add column if not exists confirm_location jsonb;

-- Caruso Saloon (hair spa): sede Aversa, NON Frattamaggiore
update public.clients
set confirm_location = jsonb_build_object(
  'title',    'Ci troviamo ad Aversa',
  'address',  'Via Michelangelo 85, Aversa (CE)',
  'note',     'L''hair spa è esclusivamente in questa sede: non presentarti alla sede di Frattamaggiore, dove il servizio non è disponibile.',
  'maps_url', 'https://www.google.com/maps/search/?api=1&query=Caruso%20Saloon%20Via%20Michelangelo%2085%20Aversa'
)
where id = '85241f55-1bc5-4c99-ac75-5adde56b3b6a';   -- Caruso Saloon

-- VERIFICA:
-- select name, confirm_location from public.clients where id = '85241f55-1bc5-4c99-ac75-5adde56b3b6a';
