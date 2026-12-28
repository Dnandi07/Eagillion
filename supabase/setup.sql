-- Eagillion leaderboard. Paste this whole file into the Supabase SQL Editor and press Run.
-- It contains no passwords or secret keys, and it is safe to run more than once.

create schema if not exists extensions;
create extension if not exists http with schema extensions;
create extension if not exists pg_cron;

-- "game" is private: the website cannot reach anything in it directly.
create schema if not exists game;
revoke all on schema game from public, anon, authenticated;

create table if not exists game.settings (id int primary key default 1 check (id = 1), hash text, rotation jsonb, updated_at timestamptz);
create table if not exists game.questions (pos int primary key, q text unique not null, open boolean not null);
create table if not exists game.answers (q text not null, ord int not null, name text not null, tier int not null, key text not null);
create index if not exists answers_q on game.answers (q);

create table if not exists public.players (
  id uuid primary key references auth.users (id) on delete cascade,
  username text check (username ~ '^[A-Za-z0-9][A-Za-z0-9 _.-]{1,14}[A-Za-z0-9]$'),
  renamed_at timestamptz,
  banned boolean not null default false,          -- tick this in the Table Editor to hide a cheater
  created_at timestamptz not null default now()
);
create unique index if not exists players_username on public.players (lower(username));

create table if not exists public.flights (
  player uuid not null references public.players (id) on delete cascade,
  day int not null,                               -- days since 1970-01-01, Eastern Time
  prompt int not null default 0,                  -- how many prompts are answered
  prompt_started timestamptz,
  score int not null default 0 check (score between 0 and 700),
  started_at timestamptz not null default now(),
  finished_at timestamptz,
  flagged boolean not null default false,         -- suspiciously fast flights stay off the board
  primary key (player, day)                       -- one official flight per player per day
);
create index if not exists flights_day on public.flights (day);

create table if not exists public.flight_answers (
  player uuid not null, day int not null, prompt int not null,
  question text not null, typed text not null, matched text, points int not null, seconds numeric not null,
  primary key (player, day, prompt),
  foreign key (player, day) references public.flights (player, day) on delete cascade
);

-- Row Level Security: players may read their own rows and write nothing. Every change goes through the functions below.
alter table public.players enable row level security;
alter table public.flights enable row level security;
alter table public.flight_answers enable row level security;
alter table game.settings enable row level security;
alter table game.questions enable row level security;
alter table game.answers enable row level security;
revoke all on public.players, public.flights, public.flight_answers from public, anon, authenticated;
grant select on public.players, public.flights, public.flight_answers to authenticated;
drop policy if exists "own player" on public.players;
drop policy if exists "own flights" on public.flights;
drop policy if exists "own answers" on public.flight_answers;
create policy "own player" on public.players for select to authenticated using (id = (select auth.uid()));
create policy "own flights" on public.flights for select to authenticated using (player = (select auth.uid()));
create policy "own answers" on public.flight_answers for select to authenticated using (player = (select auth.uid()));

-- Today in Eastern Time, as a day number.
create or replace function game.today() returns int language sql stable set search_path = '' as $$
  select (now() at time zone 'America/New_York')::date - date '1970-01-01'
$$;

-- Same clean-up as norm() in index.html: case, accents, punctuation, plurals.
create or replace function game.norm(s text) returns text language sql immutable set search_path = '' as $$
  with a as (select trim(regexp_replace(replace(regexp_replace(lower(normalize(s, NFD)), '[\u0300-\u036f''\u2019.]', '', 'g'), '&', ' and '), '[^a-z0-9]+', ' ', 'g')) t),
  b as (select regexp_replace(regexp_replace(regexp_replace(t, '^the ', ''), '^saint ', 'st '), '(.) (hall|dorm|university)$', '\1') t from a)
  select coalesce(string_agg(case when length(w) > 3 and w ~ '[^s]s$' then left(w, -1) else w end, ' ' order by i), '')
  from b, regexp_split_to_table(b.t, ' ') with ordinality x(w, i)
$$;

-- Same rules as find() in index.html.
create or replace function game.find(p_q text, p_text text) returns table (name text, tier int) language plpgsql stable set search_path = '' as $$
declare k text := game.norm(p_text);
begin
  if k = '' then return; end if;
  return query select a.name, a.tier from game.answers a where a.q = p_q and a.key = k order by a.ord limit 1;
  if found or not (select open from game.questions where q = p_q) then return; end if;
  return query select a.name, a.tier from game.answers a
    where a.q = p_q and length(a.key) > 2 and position(' ' || a.key || ' ' in ' ' || k || ' ') > 0
    order by length(a.key) desc, a.ord limit 1;
end $$;

-- The question a given day asks at a given prompt (0-6).
create or replace function game.question(p_day int, p_prompt int) returns text language sql stable set search_path = '' as $$
  select q from game.questions where pos = (p_day * 7 + p_prompt) % (
    select (r ->> 'count')::int from game.settings, jsonb_array_elements(rotation) r
    where (r ->> 'from')::int <= p_day order by (r ->> 'from')::int desc limit 1)
$$;

-- Loads the question list. A broken file is refused and the old list stays.
create or replace function game.load(p jsonb) returns text language plpgsql set search_path = '' as $$
declare h text := md5(p::text); n int := jsonb_array_length(p -> 'questions');
begin
  if h = (select hash from game.settings) then return 'already up to date'; end if;
  if n < 7 or not exists (select 1 from jsonb_array_elements(p -> 'rotation') r where (r ->> 'from')::int = 0)
     or exists (select 1 from jsonb_array_elements(p -> 'rotation') r where (r ->> 'count')::int not between 7 and n)
  then raise exception 'question list looks wrong'; end if;
  delete from game.answers; delete from game.questions;
  insert into game.questions select i - 1, x ->> 'q', coalesce((x ->> 'open')::boolean, false)
    from jsonb_array_elements(p -> 'questions') with ordinality t(x, i);
  insert into game.answers
    select x ->> 'q', o, m[1], case when m[1] = x ->> 'secret' then 6 else least(5, e.tier) end, game.norm(alias)
    from jsonb_array_elements(p -> 'questions') x,
      jsonb_array_elements_text(x -> 'answers') with ordinality a(line, o),
      lateral (select string_to_array(regexp_replace(line, ':\d+$', ''), '|') m, substring(line from ':(\d+)$')::int tier) e,
      unnest(e.m) alias
    where e.tier > 0;
  insert into game.settings values (1, h, p -> 'rotation', now())
    on conflict (id) do update set hash = excluded.hash, rotation = excluded.rotation, updated_at = now();
  return n || ' questions loaded';
end $$;

-- Copies the live site's question list, so new answers need no work here.
create or replace function game.sync() returns text language plpgsql set search_path = extensions, pg_temp as $$
declare r record;
begin
  perform extensions.http_set_curlopt('CURLOPT_TIMEOUT_MSEC', '8000');
  select status, content into r from extensions.http_get('https://dnandi07.github.io/Eagillion/questions.json?t=' || floor(extract(epoch from now()) / 60));
  if r.status <> 200 then return 'site answered ' || r.status; end if;
  return game.load(r.content::jsonb);
end $$;

create or replace function game.state(p_player uuid, p_day int) returns json language sql stable set search_path = '' as $$
  select json_build_object('prompt', prompt, 'score', score, 'finished', finished_at is not null, 'flagged', flagged)
  from public.flights where player = p_player and day = p_day
$$;

-- ---------- What the website may call ----------

create or replace function public.start_flight(p_day int) returns json language plpgsql security definer set search_path = '' as $$
declare me uuid := auth.uid();
begin
  if me is null then raise exception 'sign in first'; end if;
  if p_day is distinct from game.today() then raise exception 'wrong day'; end if;
  insert into public.players (id) values (me) on conflict do nothing;
  insert into public.flights (player, day, prompt_started) values (me, p_day, now()) on conflict do nothing;
  return game.state(me, p_day);
end $$;

create or replace function public.begin_prompt(p_day int, p_prompt int) returns json language plpgsql security definer set search_path = '' as $$
declare me uuid := auth.uid();
begin
  update public.flights set prompt_started = now()
    where player = me and day = p_day and prompt = p_prompt and prompt_started is null and finished_at is null;
  return game.state(me, p_day);
end $$;

-- The browser sends only what was typed. The clock, the match, the points and the total are all worked out here.
create or replace function public.submit_answer(p_day int, p_prompt int, p_text text) returns json language plpgsql security definer set search_path = '' as $$
declare
  me uuid := auth.uid(); f public.flights; qn text; hit record; secs numeric; pts int := 0; t text := left(coalesce(p_text, ''), 80);
begin
  select * into f from public.flights where player = me and day = p_day for update;
  if not found then raise exception 'no flight today'; end if;
  if f.finished_at is not null or p_prompt < f.prompt then return game.state(me, p_day); end if;   -- repeats change nothing
  if p_prompt is distinct from f.prompt or f.prompt_started is null then raise exception 'out of order'; end if;
  if p_day < game.today() and now() - f.started_at > interval '15 minutes' then raise exception 'that day is over'; end if;
  secs := extract(epoch from now() - f.prompt_started);
  qn := game.question(p_day, p_prompt);
  if secs <= 31 then                                -- 25 seconds plus a little for slow connections
    select * into hit from game.find(qn, t);
    if found then pts := (array[10, 15, 30, 60, 85, 100])[hit.tier]; end if;
  end if;
  insert into public.flight_answers values (me, p_day, p_prompt, qn, t, case when pts > 0 then hit.name end, pts, round(secs, 1));
  update public.flights set prompt = prompt + 1, prompt_started = null, score = score + pts,
    finished_at = case when p_prompt = 6 then now() end,
    flagged = p_prompt = 6 and now() - started_at < interval '10 seconds'
      and (select count(*) from public.flight_answers a where a.player = me and a.day = p_day and a.points > 0) >= 4
    where player = me and day = p_day;
  return game.state(me, p_day);
end $$;

create or replace function public.claim_username(p_name text) returns json language plpgsql security definer set search_path = '' as $$
declare
  me uuid := auth.uid(); n text := trim(regexp_replace(coalesce(p_name, ''), '\s+', ' ', 'g')); old public.players;
  flat text := regexp_replace(translate(lower(n), '013457', 'oieast'), '[^a-z]', '', 'g');
begin
  if me is null then raise exception 'sign in first'; end if;
  if n !~ '^[A-Za-z0-9][A-Za-z0-9 _.-]{1,14}[A-Za-z0-9]$' then
    return json_build_object('error', 'Use 3 to 16 letters or numbers. Spaces, dots and dashes are fine in the middle.'); end if;
  if regexp_replace(flat, 'grape|drape|hancock|spicy|dickens', '', 'g') ~ 'fuck|shit|cunt|bitch|nigg|fag|retard|rape|nazi|hitler|whore|slut|penis|dick|cock|pussy|kike|spic|chink|tranny'
     or flat in ('admin', 'eagillion', 'moderator') then
    return json_build_object('error', 'Please pick a different username.'); end if;
  insert into public.players (id) values (me) on conflict do nothing;
  select * into old from public.players where id = me for update;
  if old.username = n then return json_build_object('username', n); end if;
  if old.renamed_at > now() - interval '24 hours' then
    return json_build_object('error', 'You can change your username once a day.'); end if;
  update public.players set username = n, renamed_at = case when old.username is not null then now() end where id = me;
  return json_build_object('username', n);
exception when unique_violation then
  return json_build_object('error', 'That username is taken. Try another.');
end $$;

-- Daily is one flight. Weekly (Monday to Sunday) and all-time add up every official flight.
create or replace function public.leaderboard(p_period text) returns json language sql stable security definer set search_path = '' as $$
  with b as (
    select f.player, p.username, sum(f.score)::int feet, count(*)::int flights, max(f.finished_at) last,
      rank() over (order by sum(f.score) desc)::int rank
    from public.flights f join public.players p on p.id = f.player
    where f.finished_at is not null and not f.flagged and not p.banned and p.username is not null
      and f.day between case p_period when 'daily' then game.today() when 'weekly' then game.today() - (game.today() + 3) % 7 else 0 end and game.today()
    group by f.player, p.username)
  select json_build_object(
    'top', coalesce((select json_agg(json_build_object('rank', rank, 'username', username, 'feet', feet, 'flights', flights, 'me', coalesce(player = auth.uid(), false)) order by rank, last)
      from (select * from b order by rank, last limit 10) t), '[]'::json),
    'me', (select json_build_object('rank', rank, 'username', username, 'feet', feet, 'flights', flights, 'me', true) from b where player = auth.uid()),
    'players', (select count(*) from b),
    'username', (select username from public.players where id = auth.uid()))
$$;

revoke all on all functions in schema game from public, anon, authenticated;
revoke all on function public.start_flight(int), public.begin_prompt(int, int), public.submit_answer(int, int, text), public.claim_username(text), public.leaderboard(text) from public, anon, authenticated;
grant execute on function public.start_flight(int), public.begin_prompt(int, int), public.submit_answer(int, int, text), public.claim_username(text) to authenticated;
grant execute on function public.leaderboard(text) to anon, authenticated;

-- Check the site for new answers every 5 minutes, and tidy the log of those checks daily.
select cron.schedule('eagillion-sync', '*/5 * * * *', 'select game.sync()');
select cron.schedule('eagillion-tidy', '17 8 * * *', $$delete from cron.job_run_details where end_time < now() - interval '3 days'$$);

-- The last line of the results should say "15 questions loaded" (or "already up to date").
select game.sync() as result;
