-- BL-124: count genre spelling variants together without rewriting titles.
create or replace function public.taste_match(p_user uuid) returns json
language plpgsql stable security definer set search_path = public as $$
declare
  me uuid := auth.uid();
  d1 text[]; d2 text[]; w1 text[]; w2 text[]; n1 int; n2 int;
  common int; both_want int;
  t numeric; g numeric; w numeric; top text[];
  score numeric := 0; weight numeric := 0;
  r numeric; rated int;
begin
  if me is null or p_user = me then return json_build_object('status', 'disabled'); end if;
  -- Someone without a page for me gets the same answer whatever their
  -- switches say, so the call cannot be used to read anyone's settings.
  if friend_profile(p_user) is null then return json_build_object('status', 'not_enough'); end if;
  if not coalesce((select share_matches from profiles where id = p_user), false)
     or not coalesce((select share_matches from profiles where id = me), false) then
    return json_build_object('status', 'disabled');
  end if;
  select count(*), coalesce(array_agg(title_key(x.source, x.source_id, x.id)) filter (where x.status = 'done'), '{}'),
         coalesce(array_agg(title_key(x.source, x.source_id, x.id)) filter (where x.status = 'queue'), '{}')
    into n1, d1, w1 from visible_titles_for(me, p_user) x where not x.hidden and not on_common_board(x.workspace_id, me, p_user);
  select count(*), coalesce(array_agg(title_key(x.source, x.source_id, x.id)) filter (where x.status = 'done'), '{}'),
         coalesce(array_agg(title_key(x.source, x.source_id, x.id)) filter (where x.status = 'queue'), '{}')
    into n2, d2, w2 from visible_titles_for(p_user, me) x where not x.hidden and not on_common_board(x.workspace_id, me, p_user);
  if n1 < 5 or n2 < 5 then return json_build_object('status', 'not_enough'); end if;

  common := cardinality(array(select unnest(d1) intersect select unnest(d2)));
  both_want := cardinality(array(select unnest(w1) intersect select unnest(w2)));

  -- T: cosine of the finished sets.
  if cardinality(d1) > 0 and cardinality(d2) > 0 then
    t := common / sqrt(cardinality(d1)::numeric * cardinality(d2));
  end if;

  -- R: how close the ratings are on shared finished titles both rated
  -- (1 for the same marks, 0 for 1 against 10). With three or more such
  -- titles it takes 20% of the finished part (spec 1.9).
  select 1 - avg(abs(a.rating - b.rating))::numeric / 9, count(*)
    into r, rated
  from visible_titles_for(me, p_user) a
  join visible_titles_for(p_user, me) b on title_key(b.source, b.source_id, b.id) = title_key(a.source, a.source_id, a.id)
  where a.status = 'done' and b.status = 'done' and a.rating is not null and b.rating is not null
    and not a.hidden and not b.hidden
    and not on_common_board(a.workspace_id, me, p_user) and not on_common_board(b.workspace_id, me, p_user);
  if t is not null and rated >= 3 then t := 0.8 * t + 0.2 * r; end if;

  -- G: one case-insensitive count per genre and title.
  with a as (
    select gg, count(*)::numeric c from visible_titles_for(me, p_user) x
    cross join lateral (
      select distinct lower(regexp_replace(label, '^[[:space:]]+|[[:space:]]+$', '', 'g')) gg
      from jsonb_array_elements_text(x.genres) as genres(label)
    ) normalized
    where gg <> '' and not x.hidden and not on_common_board(x.workspace_id, me, p_user) and x.status in ('done', 'in_progress')
    group by gg
  ), b as (
    select gg, count(*)::numeric c from visible_titles_for(p_user, me) x
    cross join lateral (
      select distinct lower(regexp_replace(label, '^[[:space:]]+|[[:space:]]+$', '', 'g')) gg
      from jsonb_array_elements_text(x.genres) as genres(label)
    ) normalized
    where gg <> '' and not x.hidden and not on_common_board(x.workspace_id, me, p_user) and x.status in ('done', 'in_progress')
    group by gg
  ),
  na as (select sqrt(sum(c * c)) n from a), nb as (select sqrt(sum(c * c)) n from b)
  select coalesce((select sum(a.c * b.c) from a join b using (gg)), 0) / nullif((select n from na) * (select n from nb), 0),
         (select array_agg(gg order by m desc, gg) from (select a.gg, least(a.c, b.c) m from a join b using (gg) order by m desc, a.gg limit 3) z)
    into g, top;

  -- W: how much of each one's "want" the other already wants or finished,
  -- so identical shelves give 1 (the spec's normalisation could not).
  if cardinality(w1) + cardinality(w2) > 0 then
    w := (cardinality(array(select unnest(w1) intersect select unnest(w2 || d2)))
        + cardinality(array(select unnest(w2) intersect select unnest(w1 || d1))))::numeric
       / (cardinality(w1) + cardinality(w2));
  end if;

  -- A part neither side has data for (nobody finished anything, no genres,
  -- nobody wants anything) is left out and the weights re-balanced.
  if t is not null then score := score + 0.6 * t; weight := weight + 0.6; end if;
  if g is not null then score := score + 0.3 * g; weight := weight + 0.3; end if;
  if w is not null then score := score + 0.1 * w; weight := weight + 0.1; end if;

  return json_build_object('status', 'ok',
    'percent', case when weight = 0 then 0 else round(100 * score / weight)::int end,
    'common', common, 'both_want', both_want, 'genres', coalesce(to_json(top), '[]'::json));
end $$;
