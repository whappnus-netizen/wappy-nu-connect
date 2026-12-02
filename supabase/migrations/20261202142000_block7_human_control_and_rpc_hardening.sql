-- Block 7: enforce human ownership of conversation operations and least-privilege RPC access.
-- Service-role backend operations remain available; authenticated clients must use human roles.

create or replace function public.whappnus_guard_conversation_operations()
returns trigger
language plpgsql
security invoker
set search_path = ''
as $$
begin
  -- Trusted server-side workers use the service role (auth.uid() is NULL).
  -- They still must not implement autonomous operational changes in application code.
  if auth.uid() is null then
    return new;
  end if;

  if (
    new.ai_enabled is distinct from old.ai_enabled
    or new.status is distinct from old.status
    or new.assigned_to is distinct from old.assigned_to
  ) and not public.has_org_role(
    old.organization_id,
    array['OWNER'::public.app_role, 'ADMIN'::public.app_role, 'SUPERVISOR'::public.app_role]
  ) then
    raise exception using
      errcode = '42501',
      message = 'Apenas OWNER, ADMIN ou SUPERVISOR podem alterar o estado operacional, o controlo da IA ou a atribuição de uma conversa.';
  end if;

  if new.organization_id is distinct from old.organization_id then
    raise exception using
      errcode = '42501',
      message = 'Uma conversa não pode ser transferida entre organizações.';
  end if;

  return new;
end;
$$;

drop trigger if exists trg_whappnus_guard_conversation_operations on public.conversations;
create trigger trg_whappnus_guard_conversation_operations
before update on public.conversations
for each row execute function public.whappnus_guard_conversation_operations();

revoke all on function public.whappnus_guard_conversation_operations() from public, anon, authenticated;
grant execute on function public.whappnus_guard_conversation_operations() to service_role;

-- Conversation assignment is a human operational action, not a general member write.
drop policy if exists "members write conversation_assignments" on public.conversation_assignments;
drop policy if exists "members update conversation_assignments" on public.conversation_assignments;

create policy "supervisors write conversation_assignments"
on public.conversation_assignments
for insert
to authenticated
with check (
  public.has_org_role(
    organization_id,
    array['OWNER'::public.app_role, 'ADMIN'::public.app_role, 'SUPERVISOR'::public.app_role]
  )
);

create policy "supervisors update conversation_assignments"
on public.conversation_assignments
for update
to authenticated
using (
  public.has_org_role(
    organization_id,
    array['OWNER'::public.app_role, 'ADMIN'::public.app_role, 'SUPERVISOR'::public.app_role]
  )
)
with check (
  public.has_org_role(
    organization_id,
    array['OWNER'::public.app_role, 'ADMIN'::public.app_role, 'SUPERVISOR'::public.app_role]
  )
);

-- These are trigger functions, not client-callable RPC endpoints.
-- Trigger execution continues to work; direct PostgREST invocation is removed.
revoke execute on function public.notify_kursinha_sale_activation() from public, anon, authenticated;
grant execute on function public.notify_kursinha_sale_activation() to service_role;

revoke execute on function public.touch_support_ticket_from_message() from public, anon, authenticated;
grant execute on function public.touch_support_ticket_from_message() to service_role;
