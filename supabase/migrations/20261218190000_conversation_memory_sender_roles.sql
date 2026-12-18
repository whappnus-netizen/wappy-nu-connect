-- Durable, tenant-isolated conversation memory and explicit message authorship.
alter table public.messages
  add column if not exists sender_role text;

update public.messages
set sender_role = case
  when direction = 'inbound' then 'cliente'
  when coalesce(is_ai, false) then 'ia'
  else 'humano_dono'
end
where sender_role is null;

alter table public.messages
  alter column sender_role set default 'cliente';

alter table public.messages
  drop constraint if exists messages_sender_role_check;

alter table public.messages
  add constraint messages_sender_role_check
  check (sender_role in ('cliente','ia','humano_dono'));

create or replace function public.set_whappnus_message_sender_role()
returns trigger
language plpgsql
set search_path = public
as $$
begin
  if new.direction = 'inbound' then
    new.sender_role := 'cliente';
  elsif coalesce(new.is_ai, false) then
    new.sender_role := 'ia';
  else
    new.sender_role := 'humano_dono';
  end if;
  return new;
end;
$$;

drop trigger if exists trg_set_whappnus_message_sender_role on public.messages;
create trigger trg_set_whappnus_message_sender_role
before insert or update of direction, is_ai, sent_by on public.messages
for each row execute function public.set_whappnus_message_sender_role();

create table if not exists public.conversation_ai_state (
  conversation_id uuid primary key references public.conversations(id) on delete cascade,
  organization_id uuid not null references public.organizations(id) on delete cascade,
  whatsapp_number_id uuid not null references public.whatsapp_numbers(id) on delete cascade,
  contact_id uuid references public.contacts(id) on delete set null,
  state jsonb not null default jsonb_build_object(
    'ja_se_apresentou', false,
    'nome_cliente', null,
    'interesse_principal', null,
    'necessidades_e_dores', '[]'::jsonb,
    'objecoes_levantadas', '[]'::jsonb,
    'informacoes_ja_fornecidas', '[]'::jsonb,
    'perguntas_ja_feitas_pela_ia', '[]'::jsonb,
    'etapa_do_funil', 'saudacao',
    'ultima_acao_do_cliente', null
  ),
  summary text not null default '',
  last_message_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create index if not exists conversation_ai_state_tenant_idx
  on public.conversation_ai_state(organization_id, whatsapp_number_id, contact_id);


-- Seed existing conversations so legacy outbound messages count as prior contact.
insert into public.conversation_ai_state (
  conversation_id, organization_id, whatsapp_number_id, contact_id, state, summary, last_message_at
)
select
  c.id, c.organization_id, c.whatsapp_number_id, c.contact_id,
  jsonb_set(
    jsonb_build_object(
      'ja_se_apresentou', false,
      'nome_cliente', null,
      'interesse_principal', null,
      'necessidades_e_dores', '[]'::jsonb,
      'objecoes_levantadas', '[]'::jsonb,
      'informacoes_ja_fornecidas', '[]'::jsonb,
      'perguntas_ja_feitas_pela_ia', '[]'::jsonb,
      'etapa_do_funil', 'saudacao',
      'ultima_acao_do_cliente', null
    ),
    '{ja_se_apresentou}',
    to_jsonb(exists (
      select 1 from public.messages outbound
      where outbound.conversation_id = c.id
        and outbound.organization_id = c.organization_id
        and outbound.direction = 'outbound'
    )),
    true
  ),
  coalesce((
    select right(string_agg(
      case recent.sender_role when 'cliente' then 'Cliente: ' when 'humano_dono' then 'Equipa humana: ' else 'Atendente IA: ' end || left(coalesce(recent.body,''), 240),
      E'\n' order by recent.created_at asc, recent.id asc
    ), 6000)
    from (
      select m.direction, m.sender_role, m.body, m.created_at, m.id
      from public.messages m
      where m.conversation_id = c.id and m.organization_id = c.organization_id
      order by m.created_at desc, m.id desc
      limit 50
    ) recent
  ), ''),
  c.last_message_at
from public.conversations c
where exists (
  select 1 from public.messages m
  where m.conversation_id = c.id and m.organization_id = c.organization_id
)
on conflict (conversation_id) do nothing;

create or replace function public.sync_whappnus_conversation_memory_from_message()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  role_label text;
begin
  if new.conversation_id is null or new.organization_id is null or new.whatsapp_number_id is null
     or new.status not in ('sent','delivered','read') then
    return new;
  end if;

  role_label := case new.sender_role
    when 'cliente' then 'Cliente: '
    when 'humano_dono' then 'Equipa humana: '
    else 'Atendente IA: '
  end;

  insert into public.conversation_ai_state as current_memory (
    conversation_id, organization_id, whatsapp_number_id, contact_id,
    state, summary, last_message_at, updated_at
  )
  values (
    new.conversation_id, new.organization_id, new.whatsapp_number_id, new.contact_id,
    jsonb_build_object(
      'ja_se_apresentou', new.sender_role <> 'cliente',
      'nome_cliente', null,
      'interesse_principal', null,
      'necessidades_e_dores', '[]'::jsonb,
      'objecoes_levantadas', '[]'::jsonb,
      'informacoes_ja_fornecidas', '[]'::jsonb,
      'perguntas_ja_feitas_pela_ia', '[]'::jsonb,
      'etapa_do_funil', 'saudacao',
      'ultima_acao_do_cliente', case when new.sender_role = 'cliente' then left(coalesce(new.body,''),300) else null end
    ),
    left(role_label || left(coalesce(new.body,''), 300), 6000),
    coalesce(new.sent_at, new.created_at, now()),
    now()
  )
  on conflict (conversation_id) do update
  set state = case
        when new.sender_role <> 'cliente'
          then jsonb_set(current_memory.state, '{ja_se_apresentou}', 'true'::jsonb, true)
        else jsonb_set(current_memory.state, '{ultima_acao_do_cliente}', to_jsonb(left(coalesce(new.body,''),300)), true)
      end,
      summary = right(
        concat_ws(E'\n', nullif(current_memory.summary,''), role_label || left(coalesce(new.body,''),300)),
        6000
      ),
      last_message_at = greatest(
        coalesce(current_memory.last_message_at, to_timestamp(0)),
        coalesce(new.sent_at, new.created_at, now())
      ),
      updated_at = now();

  return new;
end;
$$;

drop trigger if exists trg_sync_whappnus_conversation_memory on public.messages;
create trigger trg_sync_whappnus_conversation_memory
after insert or update of status on public.messages
for each row execute function public.sync_whappnus_conversation_memory_from_message();

revoke all on function public.sync_whappnus_conversation_memory_from_message() from public, anon, authenticated;
grant execute on function public.sync_whappnus_conversation_memory_from_message() to service_role;

alter table public.conversation_ai_state enable row level security;
revoke all on public.conversation_ai_state from public, anon, authenticated;
grant select, insert, update, delete on public.conversation_ai_state to service_role;

-- Persist messages sent manually from the connected WhatsApp device (Baileys/QR).
-- AI echoes are harmless: the unique WhatsApp message ID makes this idempotent.
create or replace function public.ingest_provider_outbound_message(
  _whatsapp_number_id uuid,
  _to_wa_id text,
  _wa_message_id text,
  _message_type text,
  _body text,
  _sent_at timestamptz default now()
)
returns json
language plpgsql
security definer
set search_path = public
as $$
declare
  num public.whatsapp_numbers;
  phone text;
  contact_row public.contacts;
  conv public.conversations;
  msg_id uuid;
begin
  select * into num
  from public.whatsapp_numbers
  where id = _whatsapp_number_id and deleted_at is null;

  if num.id is null then
    return json_build_object('ok', false, 'reason', 'unknown_number');
  end if;

  if _wa_message_id is null or length(_wa_message_id) < 3 then
    return json_build_object('ok', false, 'reason', 'invalid_message_id');
  end if;

  perform pg_advisory_xact_lock(hashtextextended('wa-message:' || _wa_message_id, 0));

  select id into msg_id
  from public.messages
  where organization_id = num.organization_id
    and whatsapp_number_id = num.id
    and wa_message_id = _wa_message_id
  limit 1;

  if msg_id is not null then
    return json_build_object('ok', true, 'duplicate', true);
  end if;

  phone := '+' || regexp_replace(coalesce(_to_wa_id, ''), '[^0-9]', '', 'g');
  if phone !~ '^\+[1-9][0-9]{6,15}$' then
    return json_build_object('ok', false, 'reason', 'invalid_phone');
  end if;

  select * into contact_row
  from public.contacts
  where organization_id = num.organization_id
    and phone_e164 = phone
    and (whatsapp_number_id = num.id or whatsapp_number_id is null)
  limit 1;

  if contact_row.id is null then
    return json_build_object('ok', true, 'duplicate', false, 'reason', 'contact_not_found');
  end if;

  select * into conv
  from public.conversations
  where organization_id = num.organization_id
    and whatsapp_number_id = num.id
    and contact_id = contact_row.id
  order by last_message_at desc nulls last
  limit 1;

  if conv.id is null then
    return json_build_object('ok', true, 'duplicate', false, 'reason', 'conversation_not_found');
  end if;

  insert into public.messages (
    organization_id, conversation_id, contact_id, whatsapp_number_id,
    direction, message_type, body, wa_message_id, status, sent_at, created_at,
    sent_by, is_ai, sender_role
  ) values (
    num.organization_id, conv.id, contact_row.id, num.id,
    'outbound',
    case when _message_type in ('text','image','audio','video','document','template','system')
      then _message_type else 'text' end,
    coalesce(_body, ''), _wa_message_id, 'sent', coalesce(_sent_at, now()),
    coalesce(_sent_at, now()), null, false, 'humano_dono'
  )
  on conflict (wa_message_id) do nothing
  returning id into msg_id;

  update public.conversations
  set last_message_at = greatest(coalesce(last_message_at, to_timestamp(0)), coalesce(_sent_at, now()))
  where id = conv.id and organization_id = num.organization_id;

  return json_build_object('ok', true, 'duplicate', msg_id is null, 'conversation_id', conv.id);
end;
$$;

revoke all on function public.ingest_provider_outbound_message(uuid,text,text,text,text,timestamptz) from public, anon, authenticated;
grant execute on function public.ingest_provider_outbound_message(uuid,text,text,text,text,timestamptz) to service_role;
