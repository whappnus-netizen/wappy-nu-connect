-- Block 8: auditable AI usage metering (no billing enforcement).
create table if not exists public.ai_usage_events (
  id uuid primary key default gen_random_uuid(),
  organization_id uuid not null references public.organizations(id) on delete cascade,
  conversation_id uuid null references public.conversations(id) on delete set null,
  whatsapp_number_id uuid null references public.whatsapp_numbers(id) on delete set null,
  agent_id uuid null references public.ai_agents(id) on delete set null,
  request_id text not null,
  provider text not null,
  model text not null,
  event_type text not null default 'generation',
  status text not null default 'succeeded',
  input_tokens bigint null check (input_tokens is null or input_tokens >= 0),
  output_tokens bigint null check (output_tokens is null or output_tokens >= 0),
  total_tokens bigint null check (total_tokens is null or total_tokens >= 0),
  modality text not null default 'text',
  latency_ms integer null check (latency_ms is null or latency_ms >= 0),
  estimated_cost_usd numeric(18,10) null check (estimated_cost_usd is null or estimated_cost_usd >= 0),
  pricing_version text null,
  metadata jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now(),
  constraint ai_usage_events_request_id_key unique (request_id)
);
create index if not exists ai_usage_events_org_created_idx
  on public.ai_usage_events (organization_id, created_at desc);
create index if not exists ai_usage_events_model_created_idx
  on public.ai_usage_events (provider, model, created_at desc);
create index if not exists ai_usage_events_conversation_idx
  on public.ai_usage_events (organization_id, conversation_id, created_at desc);
alter table public.ai_usage_events enable row level security;
revoke all on public.ai_usage_events from public, anon, authenticated;
grant select, insert on public.ai_usage_events to service_role;
comment on table public.ai_usage_events is
  'Server-only append-only AI usage telemetry. Token and cost fields remain NULL when the provider does not return authoritative usage or a pricing version is not configured. Does not enforce plan limits.';
