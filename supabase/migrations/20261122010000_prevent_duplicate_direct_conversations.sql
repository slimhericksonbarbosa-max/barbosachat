-- Harden duplicate direct-chat creation in the non-exposed private schema.
-- Keep the existing group invitation flow intact and do not create a public
-- SECURITY DEFINER endpoint. The public RPC remains the SECURITY INVOKER wrapper.

create or replace function private.create_conversation(
  p_member_ids uuid[],
  p_title text default null,
  p_is_group boolean default false
)
returns uuid
language plpgsql
security definer
set search_path = ''
as $function$
declare
  caller_id uuid := (select auth.uid());
  new_conversation_id uuid;
  normalized_member_ids uuid[];
  invitee_ids uuid[];
  member_count integer;
  group_chat boolean;
  first_member uuid;
  second_member uuid;
begin
  if caller_id is null then
    raise exception 'Authentication required';
  end if;

  select array_agg(x order by x)
    into normalized_member_ids
  from (
    select distinct member_id as x
    from unnest(coalesce(p_member_ids, '{}'::uuid[]) || array[caller_id]) as member_id
    where member_id is not null
  ) s;

  member_count := coalesce(cardinality(normalized_member_ids), 0);
  if member_count < 2 then
    raise exception 'A conversation needs at least two users';
  end if;

  group_chat := coalesce(p_is_group, false) or member_count > 2;

  if not group_chat and member_count = 2 then
    first_member := normalized_member_ids[1];
    second_member := normalized_member_ids[2];

    -- Sorted UUIDs give both users the same lock key, serializing concurrent
    -- attempts to create the same one-to-one conversation.
    perform pg_catalog.pg_advisory_xact_lock(
      pg_catalog.hashtextextended(first_member::text || ':' || second_member::text, 0)
    );

    select c.id
      into new_conversation_id
    from public.conversations c
    where c.is_group = false
      and (
        select count(*)
        from public.conversation_members cm
        where cm.conversation_id = c.id
      ) = 2
      and exists (
        select 1
        from public.conversation_members cm
        where cm.conversation_id = c.id and cm.user_id = first_member
      )
      and exists (
        select 1
        from public.conversation_members cm
        where cm.conversation_id = c.id and cm.user_id = second_member
      )
    order by c.created_at
    limit 1;

    if new_conversation_id is not null then
      return new_conversation_id;
    end if;
  end if;

  insert into public.conversations(created_by, is_group, title)
  values (
    caller_id,
    group_chat,
    case
      when group_chat then coalesce(nullif(pg_catalog.btrim(coalesce(p_title, '')), ''), 'Grupo Barbosachat')
      else nullif(pg_catalog.btrim(coalesce(p_title, '')), '')
    end
  )
  returning id into new_conversation_id;

  if group_chat then
    insert into public.conversation_members(conversation_id, user_id)
    values (new_conversation_id, caller_id);

    select array_agg(member_id order by member_id)
      into invitee_ids
    from unnest(normalized_member_ids) member_id
    where member_id <> caller_id;

    insert into public.conversation_invites(conversation_id, inviter_id, invitee_id)
    select new_conversation_id, caller_id, member_id
    from unnest(coalesce(invitee_ids, '{}'::uuid[])) member_id
    on conflict do nothing;
  else
    insert into public.conversation_members(conversation_id, user_id)
    select new_conversation_id, member_id
    from unnest(normalized_member_ids) member_id;
  end if;

  return new_conversation_id;
end;
$function$;

revoke all on function private.create_conversation(uuid[], text, boolean) from public, anon;
grant execute on function private.create_conversation(uuid[], text, boolean) to authenticated;

-- Explicitly retain the safe public wrapper and its restricted grants.
revoke all on function public.create_conversation(uuid[], text, boolean) from public, anon;
grant execute on function public.create_conversation(uuid[], text, boolean) to authenticated;
