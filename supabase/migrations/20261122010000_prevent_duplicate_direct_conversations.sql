-- Prevent duplicate one-to-one conversations, including concurrent requests.
-- Apply this migration in Supabase SQL Editor after the base schema.

create or replace function public.create_conversation(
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
  existing_conversation_id uuid;
  lock_key text;
  is_direct boolean;
begin
  if caller_id is null then
    raise exception 'Authentication required';
  end if;

  select array_agg(distinct member_id order by member_id)
    into normalized_member_ids
  from unnest(coalesce(p_member_ids, '{}'::uuid[]) || array[caller_id]) as member_id
  where member_id is not null;

  is_direct := not coalesce(p_is_group, false)
    and coalesce(cardinality(normalized_member_ids), 0) = 2;

  if not coalesce(p_is_group, false) and not is_direct then
    raise exception 'A direct conversation must contain exactly two distinct users';
  end if;

  if is_direct then
    -- Stable lock for the pair: serialize attempts to create the same direct chat.
    lock_key := normalized_member_ids[1]::text || ':' || normalized_member_ids[2]::text;
    perform pg_advisory_xact_lock(hashtextextended(lock_key, 0));

    select c.id
      into existing_conversation_id
    from public.conversations c
    join public.conversation_members cm
      on cm.conversation_id = c.id
    where c.is_group = false
      and cm.user_id = any(normalized_member_ids)
    group by c.id
    having count(distinct cm.user_id) = 2
       and array_agg(distinct cm.user_id order by cm.user_id) = normalized_member_ids
       -- Never reuse a group chat that happens to contain this pair.
       and (select count(*) from public.conversation_members all_cm
            where all_cm.conversation_id = c.id) = 2
    order by c.created_at
    limit 1;

    if existing_conversation_id is not null then
      return existing_conversation_id;
    end if;
  end if;

  insert into public.conversations (created_by, is_group, title)
  values (
    caller_id,
    coalesce(p_is_group, false) or coalesce(cardinality(normalized_member_ids), 0) > 2,
    nullif(trim(coalesce(p_title, '')), '')
  )
  returning id into new_conversation_id;

  insert into public.conversation_members (conversation_id, user_id)
  select new_conversation_id, member_id
  from unnest(normalized_member_ids) as member_id;

  return new_conversation_id;
end;
$function$;

revoke all on function public.create_conversation(uuid[], text, boolean) from public;
grant execute on function public.create_conversation(uuid[], text, boolean) to authenticated;
