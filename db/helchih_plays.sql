-- ═════════════════════════════════════════════════════════════════════════
-- ХЭЛЧИХ: ХЭДЭН БҮЛЭГ ТОГЛОСНЫГ ТООЛОХ (2026-12-07, CEO: «Тийм, гарга»)
--
-- Сайт (helchih.kittera.com) тоглолт эхлэх, дуусах бүрд нэг мөр бичнэ.
-- Хувийн мэдээлэл ОРОХГҮЙ: тоглогчийн нэр, асуулт, хариулт илгээгдэхгүй. Зөвхөн тоо, сонгосон багц,
-- тоглолтын санамсаргүй дугаар (game), төхөөрөмжийн санамсаргүй дугаар (device, localStorage).
--
-- ХИЛ: ⛔ хүснэгт anon-д ХААЛТТАЙ, зөвхөн ФУНКЦ нээлттэй (security definer). ⛔ хатуу устгал хаалттай.
--      Хязгаар: нэг IP-ээс цагт 240 мөр. Динамик SQL байхгүй.
-- Тоолох жишээ:
--   select count(distinct game) groups, count(distinct device) devices
--     from helchih_plays where kind = 'start' and not is_test;
--
-- ГАРААР ажиллуулна. Идемпотент.
-- Kittera-гийн сервер (2026-12-07-нөөс):
--   ssh -i ~/.ssh/kittera root@api.kittera.com 'cd /opt/games && docker compose exec -T db psql -U games -d games -v ON_ERROR_STOP=1' < db/helchih_plays.sql
-- ═════════════════════════════════════════════════════════════════════════

begin;

create table if not exists helchih_plays (
  id          bigserial primary key,
  created_at  timestamptz not null default now(),
  kind        text not null,                 -- start | end
  game        text not null,                 -- тоглолт бүрийн санамсаргүй дугаар
  device      text not null default '',      -- төхөөрөмжийн санамсаргүй дугаар
  decks       text[] not null default '{}',
  players     integer not null default 0,
  len         integer not null default 0,
  cards       integer not null default 0,
  ok          integer not null default 0,
  no          integer not null default 0,
  is_test     boolean not null default false,
  ip_hash     text not null default '',
  constraint helchih_plays_kind_chk check (kind in ('start','end')),
  constraint helchih_plays_game_chk check (game ~ '^[a-z0-9]{6,24}$'),
  constraint helchih_plays_dev_chk  check (device ~ '^[a-z0-9]{0,24}$'),
  constraint helchih_plays_num_chk  check (players between 0 and 16 and len between 0 and 500 and cards between 0 and 2000 and ok between 0 and 2000 and no between 0 and 2000)
);
-- Асуултын түвшин (easy · ramp · deep), 2026-12-07.
alter table helchih_plays add column if not exists mode text not null default '';
create index if not exists helchih_plays_created_idx on helchih_plays (created_at desc);
create index if not exists helchih_plays_ip_idx on helchih_plays (ip_hash, created_at desc);
-- Хаанаас ирсэн (src: зөвхөн ангилал) ба түгжээтэй багц дарсан/кодоор нээсэн (kind lock | unlock), 2026-12-07.
-- lock/unlock мөрийн game = хуудас нээсэн санамсаргүй дугаар (тоглолт биш). Тоглолт тоолохдоо kind = 'start'-аар шүү.
alter table helchih_plays add column if not exists src text not null default '';
alter table helchih_plays drop constraint if exists helchih_plays_kind_chk;
alter table helchih_plays add constraint helchih_plays_kind_chk check (kind in ('start','end','lock','unlock'));

-- PostgREST: POST /rpc/log_helchih_play   (Prefer: params=single-object)
create or replace function public.log_helchih_play(payload json)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  p       jsonb;
  v_kind  text;
  v_game  text;
  v_dev   text;
  v_decks text[];
  v_hdr   jsonb;
  v_ip    text;
  v_hash  text := '';
  v_mode  text;
  v_src   text;
  n_int   integer;
begin
  begin
    p := payload::jsonb;
  exception when others then
    p := null;
  end;
  if p is null or jsonb_typeof(p) <> 'object' then
    return jsonb_build_object('ok', false);
  end if;
  v_kind := coalesce(p->>'kind', '');
  v_game := lower(coalesce(p->>'game', ''));
  v_dev  := lower(coalesce(p->>'device', ''));
  if v_kind not in ('start','end','lock','unlock','share') or v_game !~ '^[a-z0-9]{6,24}$' then
    return jsonb_build_object('ok', false);
  end if;
  if v_dev !~ '^[a-z0-9]{0,24}$' then v_dev := ''; end if;
  v_mode := coalesce(p->>'mode', '');
  if v_mode not in ('easy','ramp','deep') then v_mode := ''; end if;
  -- Сайтын SRC-тэй ИЖИЛ жагсаалт (index.html).
  v_src := coalesce(p->>'src', '');
  if v_src not in ('direct','facebook','messenger','instagram','tiktok','youtube','google','kittera','share','other') then v_src := ''; end if;
  v_decks := '{}';
  if jsonb_typeof(p->'decks') = 'array' then
    select coalesce(array_agg(distinct d), '{}') into v_decks
      from jsonb_array_elements_text(p->'decks') d
     where d in ('friends','new','work','couple','family','old','men','girls','hot','custom');
  end if;

  begin
    v_hdr := coalesce(nullif(current_setting('request.headers', true), '')::jsonb, '{}'::jsonb);
  exception when others then
    v_hdr := '{}'::jsonb;
  end;
  v_ip := btrim(split_part(coalesce(v_hdr->>'x-forwarded-for', v_hdr->>'x-real-ip', ''), ',', 1));
  if v_ip <> '' then v_hash := left(md5('helchih:' || v_ip), 12); end if;
  if v_hash <> '' and (select count(*) from helchih_plays where ip_hash = v_hash and created_at > now() - interval '1 hour') >= 240 then
    return jsonb_build_object('ok', false);
  end if;

  insert into helchih_plays (kind, game, device, decks, players, len, cards, ok, no, is_test, ip_hash, mode, src)
  values (
    v_kind, v_game, v_dev, v_decks,
    least(greatest(coalesce((p->>'players')::numeric::integer, 0), 0), 16),
    least(greatest(coalesce((p->>'len')::numeric::integer, 0), 0), 500),
    least(greatest(coalesce((p->>'cards')::numeric::integer, 0), 0), 2000),
    least(greatest(coalesce((p->>'ok')::numeric::integer, 0), 0), 2000),
    least(greatest(coalesce((p->>'no')::numeric::integer, 0), 0), 2000),
    coalesce((p->>'test')::boolean, false),
    v_hash,
    v_mode,
    v_src
  );
  return jsonb_build_object('ok', true);
exception when others then
  return jsonb_build_object('ok', false);
end;
$$;

revoke all on function public.log_helchih_play(json) from public;
grant execute on function public.log_helchih_play(json) to anon, authenticated;
revoke all on helchih_plays from anon;
revoke insert, update, delete, truncate on helchih_plays from authenticated;
grant select on helchih_plays to authenticated;
revoke all on sequence helchih_plays_id_seq from anon, authenticated;

commit;

notify pgrst, 'reload schema';

-- ── Хуваалцах (2026-12-09, CEO: «үнэгүй маркетинг») ──────────────────────
-- kind 'share' = тоглоом дуусаад дүнгийн зургийг хадгалсан эсвэл илгээсэн (тоглолт бүрд нэг удаа, game = тоглолтын дугаар).
-- src 'share' = хуваалцсан зураг дээрх холбоосоор (?s=share) орж ирсэн. Функцийн жагсаалт (дээрх log_helchih_play) аль хэдийн шинэчлэгдсэн.
alter table helchih_plays drop constraint if exists helchih_plays_kind_chk;
alter table helchih_plays add constraint helchih_plays_kind_chk check (kind in ('start','end','lock','unlock','share'));
