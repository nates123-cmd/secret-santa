-- Mark gifts as bought, so two people don't buy the same thing. Everyone in the group sees the mark
-- except the person the gift is for: the server never sends you marks about yourself.
-- A mark does not say who made it, not even in the table. In a sealed group "Nate bought something for
-- Ben" would give away the draw to anyone reading the database. Undo works through a secret kept on the
-- phone that made the mark; only its hash is stored here.
-- (santa_claim already means "join as this name", hence "bought".)

create table if not exists public.santa_bought (
  id uuid primary key default gen_random_uuid(),
  group_id uuid not null references public.santa_groups(id) on delete cascade,
  about uuid not null references public.santa_members(id) on delete cascade,
  item text not null,        -- the wishlist line or idea, as it read when it was marked
  undo_hash text not null    -- sha256 of the marking phone's undo secret
);
-- one mark per item per person, ignoring case and spacing
create unique index if not exists santa_bought_once on public.santa_bought
  (about, md5(lower(regexp_replace(trim(item), '\s+', ' ', 'g'))));

alter table public.santa_bought enable row level security;
revoke all on public.santa_bought from anon, authenticated;

create or replace function public.santa_bought_for(p_code text, p_member uuid, p_token text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare gid uuid := public.santa_member_ok(p_code, p_member, p_token);
begin
  if gid is null then raise exception 'not allowed'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('about', b.about, 'item', b.item) order by b.item)
    from public.santa_bought b where b.group_id = gid and b.about <> p_member), '[]'::jsonb);
end $$;

create or replace function public.santa_mark_bought(p_code text, p_member uuid, p_token text, p_about uuid, p_item text, p_undo text)
returns void language plpgsql security definer set search_path = public as $$
declare gid uuid := public.santa_member_ok(p_code, p_member, p_token);
  h text := encode(extensions.digest(p_undo, 'sha256'), 'hex');
  it text := left(trim(coalesce(p_item, '')), 4000);
begin
  if gid is null then raise exception 'not allowed'; end if;
  if p_about = p_member then raise exception 'not allowed'; end if;
  if not exists (select 1 from public.santa_members where id = p_about and group_id = gid) then raise exception 'unknown person'; end if;
  if it = '' then raise exception 'empty item'; end if;
  if length(coalesce(p_undo, '')) < 32 then raise exception 'bad token'; end if;
  insert into public.santa_bought (group_id, about, item, undo_hash) values (gid, p_about, it, h)
  on conflict do nothing;
  -- a retry from the same phone is fine; anyone else was second
  if not found and not exists (select 1 from public.santa_bought b where b.about = p_about and b.undo_hash = h
      and lower(regexp_replace(trim(b.item), '\s+', ' ', 'g')) = lower(regexp_replace(it, '\s+', ' ', 'g'))) then
    raise exception 'already bought'; end if;
end $$;

create or replace function public.santa_unmark_bought(p_code text, p_member uuid, p_token text, p_about uuid, p_undo text)
returns void language plpgsql security definer set search_path = public as $$
declare gid uuid := public.santa_member_ok(p_code, p_member, p_token);
begin
  if gid is null or p_about = p_member then raise exception 'not allowed'; end if;
  delete from public.santa_bought where group_id = gid and about = p_about
    and undo_hash = encode(extensions.digest(p_undo, 'sha256'), 'hex');
  if not found then raise exception 'not marked by you'; end if;
end $$;

revoke all on function public.santa_bought_for(text,uuid,text), public.santa_mark_bought(text,uuid,text,uuid,text,text),
  public.santa_unmark_bought(text,uuid,text,uuid,text) from public;
grant execute on function public.santa_bought_for(text,uuid,text), public.santa_mark_bought(text,uuid,text,uuid,text,text),
  public.santa_unmark_bought(text,uuid,text,uuid,text) to anon, authenticated;
