-- Durable inbound WhatsApp events from the QR/Baileys engine.
-- Only the service role can access this queue. Payloads may contain customer data.
create table if not exists public.whatsapp_inbound_outbox (
  id uuid primary key default gen_random_uuid(),
  organization_id uuid not null,
  whatsapp_number_id uuid not null,
  wa_message_id text not null,
  conversation_key text not null,
  idempotency_key text not null unique,
  payload jsonb not null,
  status text not null default 'pending'
    check (status in ('pending','processing','delivered','dead_letter')),
  attempts integer not null default 0 check (attempts >= 0),
  available_at timestamptz not null default now(),
  locked_at timestamptz,
  delivered_at timestamptz,
  last_error text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (organization_id, whatsapp_number_id, wa_message_id)
);

create index if not exists whatsapp_inbound_outbox_due_idx
  on public.whatsapp_inbound_outbox (available_at, created_at)
  where status in ('pending','processing');
create index if not exists whatsapp_inbound_outbox_conversation_idx
  on public.whatsapp_inbound_outbox (organization_id, whatsapp_number_id, conversation_key, created_at)
  where status in ('pending','processing');

alter table public.whatsapp_inbound_outbox enable row level security;
revoke all on public.whatsapp_inbound_outbox from public, anon, authenticated;
grant select, insert, update on public.whatsapp_inbound_outbox to service_role;

create or replace function public.claim_whatsapp_inbound_outbox(
  _batch_size integer default 10,
  _lease_seconds integer default 60
)
returns setof public.whatsapp_inbound_outbox
language plpgsql
security definer
set search_path = public
as $$
begin
  return query
  with candidates as (
    select q.id
    from public.whatsapp_inbound_outbox q
    where (
      (q.status = 'pending' and q.available_at <= now())
      or
      (q.status = 'processing' and q.locked_at < now() - make_interval(secs => greatest(10, least(_lease_seconds, 600))))
    )
    and not exists (
      select 1
      from public.whatsapp_inbound_outbox older
      where older.organization_id = q.organization_id
        and older.whatsapp_number_id = q.whatsapp_number_id
        and older.conversation_key = q.conversation_key
        and older.status in ('pending','processing')
        and (older.created_at, older.id) < (q.created_at, q.id)
    )
    order by q.created_at, q.id
    for update skip locked
    limit greatest(1, least(_batch_size, 50))
  )
  update public.whatsapp_inbound_outbox q
     set status = 'processing',
         attempts = q.attempts + 1,
         locked_at = now(),
         updated_at = now()
    from candidates c
   where q.id = c.id
  returning q.*;
end;
$$;

create or replace function public.ack_whatsapp_inbound_outbox(_id uuid)
returns boolean
language plpgsql
security definer
set search_path = public
as $$
declare affected integer;
begin
  update public.whatsapp_inbound_outbox
     set status = 'delivered',
         delivered_at = now(),
         locked_at = null,
         last_error = null,
         updated_at = now()
   where id = _id and status = 'processing';
  get diagnostics affected = row_count;
  return affected = 1;
end;
$$;

create or replace function public.fail_whatsapp_inbound_outbox(
  _id uuid,
  _retry_after_seconds integer,
  _error text,
  _permanent boolean default false
)
returns boolean
language plpgsql
security definer
set search_path = public
as $$
declare affected integer;
begin
  update public.whatsapp_inbound_outbox
     set status = case when _permanent then 'dead_letter' else 'pending' end,
         available_at = case when _permanent then available_at
                             else now() + make_interval(secs => greatest(1, least(_retry_after_seconds, 3600))) end,
         locked_at = null,
         last_error = left(coalesce(_error, 'delivery_failed'), 1000),
         updated_at = now()
   where id = _id and status = 'processing';
  get diagnostics affected = row_count;
  return affected = 1;
end;
$$;

revoke all on function public.claim_whatsapp_inbound_outbox(integer, integer) from public, anon, authenticated;
revoke all on function public.ack_whatsapp_inbound_outbox(uuid) from public, anon, authenticated;
revoke all on function public.fail_whatsapp_inbound_outbox(uuid, integer, text, boolean) from public, anon, authenticated;
grant execute on function public.claim_whatsapp_inbound_outbox(integer, integer) to service_role;
grant execute on function public.ack_whatsapp_inbound_outbox(uuid) to service_role;
grant execute on function public.fail_whatsapp_inbound_outbox(uuid, integer, text, boolean) to service_role;
