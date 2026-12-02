-- Monthly AI message quotas: one inbound customer message plus one AI reply = 2 units.
-- Limits are enforced per organization and subscription billing period.
update public.subscription_plans
set limits = jsonb_set(limits, '{ai_messages_monthly}', '500'::jsonb, true),
    updated_at = now()
where code = 'start-monthly';

update public.subscription_plans
set limits = jsonb_set(limits, '{ai_messages_monthly}', '1500'::jsonb, true),
    updated_at = now()
where code = 'pro-monthly';

update public.subscription_plans
set limits = jsonb_set(limits, '{ai_messages_monthly}', '4000'::jsonb, true),
    updated_at = now()
where code = 'premium-monthly';

create unique index if not exists ai_credit_ledger_ai_message_idempotency_idx
  on public.ai_credit_ledger (organization_id, (metadata->>'message_id'))
  where reason = 'ai_message';

create or replace function public.consume_ai_messages(
  p_organization_id uuid,
  p_conversation_id uuid,
  p_message_id text
) returns jsonb
language plpgsql
security definer
set search_path = public
as $function$
declare
  v_org_status text;
  v_sub_status text;
  v_subscription_id uuid;
  v_period_start timestamptz;
  v_period_end timestamptz;
  v_plan_limits jsonb;
  v_limit bigint;
  v_used bigint;
  v_remaining bigint;
begin
  if p_organization_id is null or p_conversation_id is null
     or p_message_id is null or length(trim(p_message_id)) = 0 then
    return jsonb_build_object('allowed', false, 'remaining', 0, 'reason', 'MISSING_CONTEXT');
  end if;

  perform pg_advisory_xact_lock(hashtextextended(p_organization_id::text || ':ai_messages', 0));

  select o.status, s.status, s.id, s.current_period_start, s.current_period_end, p.limits
    into v_org_status, v_sub_status, v_subscription_id, v_period_start, v_period_end, v_plan_limits
  from public.organizations o
  left join lateral (
    select *
    from public.organization_subscriptions
    where organization_id = o.id
    order by created_at desc
    limit 1
  ) s on true
  left join public.subscription_plans p on p.id = s.plan_id
  where o.id = p_organization_id;

  if v_org_status is null then
    return jsonb_build_object('allowed', false, 'remaining', 0, 'reason', 'ORGANIZATION_NOT_FOUND');
  end if;

  if v_org_status in ('suspended', 'blocked', 'cancelled') then
    return jsonb_build_object('allowed', false, 'remaining', 0, 'reason', 'ACCOUNT_SUSPENDED');
  end if;

  if v_sub_status is null or v_sub_status not in ('trialing', 'active')
     or (v_period_end is not null and v_period_end <= now()) then
    return jsonb_build_object('allowed', false, 'remaining', 0, 'reason', 'SUBSCRIPTION_REQUIRED');
  end if;

  v_limit := coalesce(nullif(v_plan_limits->>'ai_messages_monthly', '')::bigint, 0);
  if v_limit <= 0 then
    return jsonb_build_object('allowed', false, 'remaining', 0, 'reason', 'PLAN_HAS_NO_AI_MESSAGES');
  end if;

  -- A repeated delivery/retry for the same inbound WhatsApp message never charges twice.
  if exists (
    select 1
    from public.ai_credit_ledger
    where organization_id = p_organization_id
      and reason = 'ai_message'
      and metadata->>'message_id' = p_message_id
      and created_at >= coalesce(v_period_start, date_trunc('month', now()))
      and (v_period_end is null or created_at < v_period_end)
  ) then
    select coalesce(sum(-units), 0) into v_used
    from public.ai_credit_ledger
    where organization_id = p_organization_id
      and reason = 'ai_message'
      and created_at >= coalesce(v_period_start, date_trunc('month', now()))
      and (v_period_end is null or created_at < v_period_end);
    return jsonb_build_object(
      'allowed', true, 'already_counted', true, 'limit', v_limit,
      'used', v_used, 'remaining', greatest(v_limit - v_used, 0)
    );
  end if;

  select coalesce(sum(-units), 0) into v_used
  from public.ai_credit_ledger
  where organization_id = p_organization_id
    and reason = 'ai_message'
    and created_at >= coalesce(v_period_start, date_trunc('month', now()))
    and (v_period_end is null or created_at < v_period_end);

  -- Reserve both sides of one AI exchange atomically: inbound + one generated reply.
  if v_used + 2 > v_limit then
    return jsonb_build_object(
      'allowed', false, 'remaining', greatest(v_limit - v_used, 0),
      'reason', 'AI_MESSAGES_EXHAUSTED', 'limit', v_limit, 'used', v_used
    );
  end if;

  insert into public.ai_credit_ledger(organization_id, units, reason, metadata)
  values (
    p_organization_id, -2, 'ai_message',
    jsonb_build_object(
      'message_id', p_message_id,
      'conversation_id', p_conversation_id,
      'customer_messages', 1,
      'ai_replies_reserved', 1
    )
  );

  v_used := v_used + 2;
  v_remaining := greatest(v_limit - v_used, 0);

  insert into public.ai_credit_accounts(organization_id, balance, monthly_limit, updated_at)
  values (p_organization_id, v_remaining, v_limit, now())
  on conflict (organization_id) do update
    set balance = excluded.balance,
        monthly_limit = excluded.monthly_limit,
        updated_at = now();

  return jsonb_build_object('allowed', true, 'limit', v_limit, 'used', v_used, 'remaining', v_remaining);
end
$function$;

revoke all on function public.consume_ai_messages(uuid, uuid, text) from public, anon, authenticated;
grant execute on function public.consume_ai_messages(uuid, uuid, text) to service_role;

comment on function public.consume_ai_messages(uuid, uuid, text) is
  'Service-only monthly AI message quota. Atomically reserves one inbound customer message and one AI reply per unique WhatsApp message ID.';


create or replace function public.get_ai_message_usage(p_organization_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $function$
declare
  v_subscription record;
  v_limit bigint;
  v_used bigint;
  v_start timestamptz;
  v_end timestamptz;
begin
  if auth.uid() is null or not public.is_member(p_organization_id) then
    raise exception 'NOT_AUTHORIZED' using errcode = '42501';
  end if;

  select s.current_period_start, s.current_period_end, p.limits
    into v_subscription
  from public.organization_subscriptions s
  join public.subscription_plans p on p.id = s.plan_id
  where s.organization_id = p_organization_id
  order by s.created_at desc
  limit 1;

  v_start := coalesce(v_subscription.current_period_start, date_trunc('month', now()));
  v_end := v_subscription.current_period_end;
  v_limit := coalesce(nullif(v_subscription.limits->>'ai_messages_monthly', '')::bigint, 0);

  select coalesce(sum(-units), 0) into v_used
  from public.ai_credit_ledger
  where organization_id = p_organization_id
    and reason = 'ai_message'
    and created_at >= v_start
    and (v_end is null or created_at < v_end);

  return jsonb_build_object(
    'limit', v_limit,
    'used', v_used,
    'remaining', greatest(v_limit - v_used, 0),
    'period_start', v_start,
    'period_end', v_end,
    'exhausted', v_limit <= v_used
  );
end
$function$;

revoke all on function public.get_ai_message_usage(uuid) from public, anon;
grant execute on function public.get_ai_message_usage(uuid) to authenticated, service_role;
