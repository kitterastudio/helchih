-- ═════════════════════════════════════════════════════════════════════════
-- ХЭЛЧИХ: ТОГЛОГЧИД ӨӨРСДӨӨ ТОГЛООМЫГ ХӨГЖҮҮЛНЭ (2026-12-07, CEO: «Тийм, хий»)
--
-- 1) ҮНЭЛГЭЭ. Тоглогч картыг «Муу / Гоё» гэж үнэлэхэд нэг мөр (карт × төхөөрөмж, дахин дарвал солигдоно).
--    Олон бүлэг муу гэсэн карт БҮХ хүнд нуугдана, олон бүлэг гоё гэсэн нь түрүүлж гарна.
--    ⛔ Дүрэм ГАНЦ газар: helchih_card_scores харагдацын hide / good багана. Апп дүрэм бодохгүй, зөвхөн уншина.
-- 2) АСУУЛТ ИЛГЭЭХ. «Манай асуулт»-аас «Бусадтай хуваалцах» дарахад helchih_questions-д status='new'.
--    Шалгагдаагүй асуулт ХЭЗЭЭ Ч гарахгүй: зөвхөн status='ok' нь helchih_community()-оор гарна.
--    Шалгагч = tools/helchih_moderate.py (Claude) эсвэл хүн гараар (update … set status='ok').
--
-- ХИЛ: ⛔ хүснэгт anon-д ХААЛТТАЙ, зөвхөн 4 ФУНКЦ нээлттэй (security definer). ⛔ хатуу устгал хаалттай.
--      Хувийн мэдээлэл: нэр, утас илгээгдэхгүй; төхөөрөмжийн санамсаргүй дугаар ба IP-ийн хэш л.
--      Хязгаар: үнэлгээ төхөөрөмжөөс цагт 300, IP-ээс 600; асуулт төхөөрөмжөөс өдөрт 20, IP-ээс 40, нийт цагт 300.
--
-- ГАРААР ажиллуулна. Идемпотент.
-- Kittera-гийн сервер (2026-12-07-нөөс):
--   ssh -i ~/.ssh/kittera root@api.kittera.com 'cd /opt/games && docker compose exec -T db psql -U games -d games -v ON_ERROR_STOP=1' < db/helchih_community.sql
-- Шалгах:
--   select status, count(*) from helchih_questions where not is_test group by 1;
--   select * from helchih_card_scores where hide or good;
-- ═════════════════════════════════════════════════════════════════════════

begin;

-- ── 1. Үнэлгээ ────────────────────────────────────────────────────────────
create table if not exists helchih_votes (
  card        text not null,                -- <багцын 2 үсэг>-<хэш> (бэлэн карт) эсвэл cm-<id> (хүмүүсийн нэмсэн)
  device      text not null,
  v           smallint not null,            -- -1 муу · 1 гоё · 0 болиулсан
  is_test     boolean not null default false,
  ip_hash     text not null default '',
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now(),
  primary key (card, device),
  constraint helchih_votes_card_chk check (card ~ '^[a-z]{2}-[0-9a-z]{1,9}$'),
  constraint helchih_votes_dev_chk  check (device ~ '^[a-z0-9]{6,24}$'),
  constraint helchih_votes_v_chk    check (v in (-1, 0, 1))
);
-- Багц нэмэгдэхэд шалгуурыг шинэчилнэ (хүснэгт аль хэдийн байвал create table өөрчлөхгүй).
alter table helchih_votes drop constraint if exists helchih_votes_card_chk;
alter table helchih_votes add constraint helchih_votes_card_chk check (card ~ '^[a-z]{2}-[0-9a-z]{1,9}$');
create index if not exists helchih_votes_dev_idx on helchih_votes (device, updated_at desc);
create index if not exists helchih_votes_ip_idx  on helchih_votes (ip_hash, updated_at desc);

-- ⛔ Нуух/тодруулах дүрэм ЭНД Л. Хоёр өөр IP шаардана: нэг хүн олон төхөөрөмжийн дугаар үүсгээд картыг нууж чадахгүй.
create or replace view helchih_card_scores as
select card, up, down, up_ips, down_ips,
       (down >= 3 and down_ips >= 2 and down > 2 * up) as hide,
       (up >= 3 and up_ips >= 2 and up >= 3 * down)    as good
  from (
    select card,
           count(*) filter (where v = 1)  as up,
           count(*) filter (where v = -1) as down,
           count(distinct ip_hash) filter (where v = 1  and ip_hash <> '') as up_ips,
           count(distinct ip_hash) filter (where v = -1 and ip_hash <> '') as down_ips
      from helchih_votes
     where not is_test and v <> 0
     group by card
  ) s;

-- ── 2. Хүмүүсийн илгээсэн асуулт ──────────────────────────────────────────
create table if not exists helchih_questions (
  id          bigserial primary key,
  created_at  timestamptz not null default now(),
  t           text not null,                -- q w a n d r (картын төрөл)
  l           smallint not null default 1,  -- илгээгчийн сонгосон түвшин
  q           text not null,                -- «Аль нь вэ?» бол «А | Б»
  sec         smallint not null default 0,  -- «Хурдан нэрлэ»-ийн секунд
  norm        text not null,                -- давхардал шалгах хэлбэр
  device      text not null default '',
  ip_hash     text not null default '',
  is_test     boolean not null default false,
  status      text not null default 'new',  -- new · ok · no · hold (хүн шалгана) · hidden (гараар нуусан)
  deck        text,                         -- шалгагчийн оноосон багц
  level       smallint,                     -- шалгагчийн оноосон түвшин
  reason      text not null default '',     -- татгалзсан/барьсан шалтгаан
  model       text not null default '',
  checked_at  timestamptz,
  constraint helchih_q_t_chk      check (t in ('q','w','a','n','d','r')),
  constraint helchih_q_l_chk      check (l between 1 and 3),
  constraint helchih_q_len_chk    check (char_length(q) between 8 and 140),
  constraint helchih_q_status_chk check (status in ('new','ok','no','hold','hidden')),
  constraint helchih_q_deck_chk   check (deck is null or deck in ('friends','new','work','couple','family','old','men','girls','hot')),
  constraint helchih_q_level_chk  check (level is null or level between 1 and 3),
  constraint helchih_q_ok_chk     check (status <> 'ok' or (deck is not null and level is not null))
);
alter table helchih_questions drop constraint if exists helchih_q_deck_chk;
alter table helchih_questions add constraint helchih_q_deck_chk check (deck is null or deck in ('friends','new','work','couple','family','old','men','girls','hot'));
create unique index if not exists helchih_q_norm_uniq on helchih_questions (t, norm);
create index if not exists helchih_q_status_idx on helchih_questions (status, id);
create index if not exists helchih_q_dev_idx on helchih_questions (device, created_at desc);
create index if not exists helchih_q_ip_idx on helchih_questions (ip_hash, created_at desc);

-- IP-ийн хэш: helchih_plays-тэй ИЖИЛ томъёо (md5('helchih:' || ip) эхний 12).
create or replace function public.helchih_ip_hash()
returns text
language plpgsql
stable
set search_path = public, pg_temp
as $$
declare
  v_hdr jsonb;
  v_ip  text;
begin
  begin
    v_hdr := coalesce(nullif(current_setting('request.headers', true), '')::jsonb, '{}'::jsonb);
  exception when others then
    v_hdr := '{}'::jsonb;
  end;
  v_ip := btrim(split_part(coalesce(v_hdr->>'x-forwarded-for', v_hdr->>'x-real-ip', ''), ',', 1));
  return case when v_ip = '' then '' else left(md5('helchih:' || v_ip), 12) end;
end;
$$;

-- PostgREST: POST /rpc/rate_helchih_card   {card, device, v, test}
create or replace function public.rate_helchih_card(payload json)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  p      jsonb;
  v_card text;
  v_dev  text;
  v_v    integer;
  v_hash text;
begin
  begin p := payload::jsonb; exception when others then p := null; end;
  if p is null or jsonb_typeof(p) <> 'object' then return jsonb_build_object('ok', false); end if;
  v_card := lower(coalesce(p->>'card', ''));
  v_dev  := lower(coalesce(p->>'device', ''));
  v_v    := case p->>'v' when '1' then 1 when '-1' then -1 when '0' then 0 end;
  if v_v is null or v_card !~ '^[a-z]{2}-[0-9a-z]{1,9}$' or v_dev !~ '^[a-z0-9]{6,24}$' then
    return jsonb_build_object('ok', false);
  end if;
  v_hash := helchih_ip_hash();
  if (select count(*) from helchih_votes where device = v_dev and updated_at > now() - interval '1 hour') >= 300
     or (v_hash <> '' and (select count(*) from helchih_votes where ip_hash = v_hash and updated_at > now() - interval '1 hour') >= 600) then
    return jsonb_build_object('ok', false);
  end if;
  insert into helchih_votes (card, device, v, is_test, ip_hash)
  values (v_card, v_dev, v_v, coalesce((p->>'test')::boolean, false), v_hash)
  on conflict (card, device) do update
     set v = excluded.v, ip_hash = excluded.ip_hash, updated_at = now();
  return jsonb_build_object('ok', true);
exception when others then
  return jsonb_build_object('ok', false);
end;
$$;

-- PostgREST: POST /rpc/helchih_scores   {}  →  {"hide":[…], "good":[…]}
create or replace function public.helchih_scores(payload json default '{}')
returns jsonb
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select jsonb_build_object(
    'hide', coalesce((select jsonb_agg(card) from (select card from helchih_card_scores where hide limit 2000) h), '[]'::jsonb),
    'good', coalesce((select jsonb_agg(card) from (select card from helchih_card_scores where good limit 2000) g), '[]'::jsonb)
  );
$$;

-- PostgREST: POST /rpc/submit_helchih_question   {t, l, q, device, test}
create or replace function public.submit_helchih_question(payload json)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  p      jsonb;
  v_t    text;
  v_l    integer;
  v_q    text;
  v_a    text;
  v_b    text;
  v_dev  text;
  v_hash text;
  v_norm text;
begin
  begin p := payload::jsonb; exception when others then p := null; end;
  if p is null or jsonb_typeof(p) <> 'object' then return jsonb_build_object('ok', false, 'why', 'bad'); end if;
  v_t   := coalesce(p->>'t', '');
  v_l   := case p->>'l' when '1' then 1 when '2' then 2 when '3' then 3 else 1 end;
  v_dev := lower(coalesce(p->>'device', ''));
  v_q   := btrim(regexp_replace(coalesce(p->>'q', ''), '\s+', ' ', 'g'));
  if v_t not in ('q','w','a','n','d','r') or v_dev !~ '^[a-z0-9]{6,24}$' then
    return jsonb_build_object('ok', false, 'why', 'bad');
  end if;
  if v_t = 'a' then
    v_a := btrim(split_part(v_q, ' | ', 1));
    v_b := btrim(substr(v_q, char_length(v_a) + 4));
    if position(' | ' in v_q) = 0 or v_a = '' or v_b = '' or position('|' in v_b) > 0 or char_length(v_a) > 60 or char_length(v_b) > 60 then
      return jsonb_build_object('ok', false, 'why', 'bad');
    end if;
    v_q := v_a || ' | ' || v_b;
  end if;
  if char_length(v_q) < 8 or char_length(v_q) > 140 then return jsonb_build_object('ok', false, 'why', 'len'); end if;
  -- Монгол бичвэр байх ёстой; холбоос, имэйл, утасны дугаар хориотой (хувийн мэдээлэл, зар).
  if v_q !~ '[А-Яа-яЁёӨөҮү]{3}' then return jsonb_build_object('ok', false, 'why', 'lang'); end if;
  if v_q ~* '(https?:|www\.|\.(com|mn|net|org|io)\M|@|[0-9][0-9 -]{6,}[0-9])' then
    return jsonb_build_object('ok', false, 'why', 'link');
  end if;

  v_hash := helchih_ip_hash();
  if (select count(*) from helchih_questions where device = v_dev and created_at > now() - interval '1 day') >= 20
     or (v_hash <> '' and (select count(*) from helchih_questions where ip_hash = v_hash and created_at > now() - interval '1 day') >= 40)
     or (select count(*) from helchih_questions where created_at > now() - interval '1 hour') >= 300 then
    return jsonb_build_object('ok', false, 'why', 'limit');
  end if;

  v_norm := lower(regexp_replace(v_q, '[[:space:][:punct:]«»“”„…–—]', '', 'g'));
  insert into helchih_questions (t, l, q, sec, norm, device, ip_hash, is_test)
  values (v_t, v_l, v_q, case when v_t = 'r' then 15 else 0 end, v_norm, v_dev, v_hash,
          coalesce((p->>'test')::boolean, false))
  on conflict (t, norm) do nothing;
  -- Давхардсан ч «хүлээн авлаа» гэнэ: өөр хүний асуултыг байгаа эсэхийг тандахгүй.
  return jsonb_build_object('ok', true);
exception when others then
  return jsonb_build_object('ok', false, 'why', 'err');
end;
$$;

-- PostgREST: POST /rpc/helchih_community   {}  →  [{id, t, l, q, s, d}, …] (зөвхөн шалгагдсан, олон муу үнэлгээгүй)
create or replace function public.helchih_community(payload json default '{}')
returns jsonb
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', id, 't', t, 'l', level, 'q', q, 's', sec, 'd', deck) order by id desc), '[]'::jsonb)
    from (
      select q.id, q.t, q.level, q.q, q.sec, q.deck
        from helchih_questions q
        left join helchih_card_scores s on s.card = 'cm-' || q.id
       where q.status = 'ok' and not q.is_test and not coalesce(s.hide, false)
       order by q.id desc
       limit 500
    ) x;
$$;

revoke all on function public.helchih_ip_hash() from public;
revoke all on function public.rate_helchih_card(json) from public;
revoke all on function public.helchih_scores(json) from public;
revoke all on function public.submit_helchih_question(json) from public;
revoke all on function public.helchih_community(json) from public;
grant execute on function public.rate_helchih_card(json) to anon, authenticated;
grant execute on function public.helchih_scores(json) to anon, authenticated;
grant execute on function public.submit_helchih_question(json) to anon, authenticated;
grant execute on function public.helchih_community(json) to anon, authenticated;

revoke all on helchih_votes, helchih_questions, helchih_card_scores from anon;
revoke insert, update, delete, truncate on helchih_votes, helchih_questions, helchih_card_scores from authenticated;
grant select on helchih_votes, helchih_questions, helchih_card_scores to authenticated;
revoke all on sequence helchih_questions_id_seq from anon, authenticated;

commit;

notify pgrst, 'reload schema';
