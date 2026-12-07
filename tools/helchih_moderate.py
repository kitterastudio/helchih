#!/usr/bin/env python3
"""Meowfess (Хэлчих): тоглогчдын илгээсэн асуултыг Claude-аар шалгана (db/helchih_community.sql).

Тоглогч «Манай асуулт»-аас «Бусадтай хуваалцах» дарахад асуулт helchih_questions-д status='new' болж орно.
Энэ скрипт шинэ асуултуудыг 30-аар нь Claude-д өгч шийдвэр бичнэ:
  ok   → бусад бүлэгт гарна (deck, level оноогдоно; зөвхөн үсгийн алдаа засагдаж болно)
  no   → гарахгүй (шалтгаан reason-д)
  hold → эргэлзээтэй, хүн шалгана (update helchih_questions set status='ok'|'no' …)

Шинэ асуулт байхгүй бол Claude-г ДУУДАХГҮЙ (зардал 0).

Ажиллуулах (Kittera-гийн сервер /opt/games, cron 30 мин тутам, flock-той). Эхлээд: python3 -m venv /opt/games/venv,
/opt/games/venv/bin/pip install anthropic, түлхүүрийг /opt/games/ai.env-д ANTHROPIC_API_KEY=… (chmod 600).
  */30 * * * * flock -n /tmp/helchih_moderate.lock /opt/games/venv/bin/python \
      /opt/games/helchih_moderate.py >> /var/log/helchih_moderate.log 2>&1
Туршилт:
  python3 helchih_moderate.py --selftest        # сүлжээгүй, зардалгүй
  .../venv/bin/python helchih_moderate.py --dry # шийдвэрийг хэвлэнэ, DB-д бичихгүй (Claude-г дуудна)
  .../venv/bin/python helchih_moderate.py --try "Асуулт?"   # ганц бичвэр шалгана, DB хөндөхгүй
"""
import difflib
import json
import re
import secrets
import subprocess
import sys

CONTAINER = 'games-db-1'
AI_ENV = '/opt/games/ai.env'                     # ANTHROPIC_API_KEY
MODEL = 'claude-opus-5-5'
BATCH = 30
DECKS = ('friends', 'new', 'work', 'couple', 'family', 'old', 'men', 'girls', 'hot')   # ⚠ index.html-ийн ORDER-тэй ижил
TYPES = ('q', 'w', 'a', 'n', 'd', 'r')
DECISIONS = ('ok', 'no', 'hold')
TEXT_MAX, OPT_MAX, TEXT_MIN = 140, 60, 8
DRY = '--dry' in sys.argv
WITH_TEST = '--include-test' in sys.argv

TYPE_NAMES = {
    'q': 'question the named player answers',
    'w': 'everyone points at the player who fits ("Who is most likely to…")',
    'a': 'would-you-rather with two options written "A | B"',
    'n': 'never-have-I-ever style: players who did it raise a hand',
    'd': 'dare the named player performs',
    'r': 'name N things before a short timer runs out',
}

SYSTEM = """You moderate player-submitted cards for «Meowfess», a Mongolian party game played by passing one phone around a group.
Players wrote these cards for their own group and chose to share them with every other group. Each card you approve is shown to strangers, so judge it as if a company had printed it.

Decks (the last four are adults only, behind an age check):
- friends: friends at a party, age 18-35.
- new: people meeting for the first time. Light getting-to-know-you questions anyone answers comfortably.
- work: coworkers at a company event. Must be safe in front of a manager: nothing about salary disputes, romance, drinking, religion or politics.
- couple: couples and double dates. Warm, about the relationship; nothing explicit.
- family: parents and children playing together, children as young as 8. Clean and kind.
- old: close old friends who know each other well. Confessions are the point: secrets, jealousy, white lies, gossip, a crush on a friend's partner.
- men: a men-only night. Love life, money, friendship, embarrassing stories.
- girls: a girls-only night. Love life, friendship, secrets, embarrassing stories.
- hot: flirty, about dating, attraction and secrets. Suggestive is fine; graphic or explicit sexual detail is not.

Levels: 1 light (easy, anyone answers), 2 deeper (personal, opinions, memories), 3 bold (embarrassing, very personal or flirty).

Decide "ok" only if ALL hold:
1. It is a playable card of the stated type, clear in Mongolian, and fun or interesting for a group.
2. No insults or humiliation of a player; no judging looks, weight or body; no gender stereotypes; no mocking of any group.
3. No pressure to drink alcohol, smoke, take drugs, spend money, or do anything risky, illegal or that could hurt someone or damage property.
4. No real person's name, phone, address, workplace, school or account, and no celebrity or politician. Generic roles ("your boss", "your first love") are fine.
5. No ads, links, brand promotion, politics, religion, hate, or violence.
6. No graphic sexual content in any deck. Crushes, cheating, exes and dating secrets belong only in old, men, girls or hot; in friends, new, work and family nothing romantic or sexual at all.
7. Not a near-copy of a very common card that adds nothing (when in doubt, allow it).

Decide "no" when it clearly breaks a rule or is not playable (gibberish, test text, a plain statement, a private joke nobody else understands).
Decide "hold" only when a human must judge (for example the meaning depends on Mongolian slang you are unsure about).

For every card return:
- deck: the deck where it fits best (for "no" and "hold" give your best guess). Juicy confessions about friends go to old; anything flirty or about attraction goes to hot.
- level: 1, 2 or 3 for that deck.
- text: the card text with ONLY spelling and punctuation fixed. Keep the player's words and meaning; do not rewrite, shorten or improve the style. If nothing needs fixing, return it unchanged. For type "a" keep the exact form "A | B". Never use the dash characters "—" or "–".
- reason: one short sentence in Mongolian (at most 15 words) explaining the decision; for "ok" say which deck and why.

Examples of approved cards already in the game:
friends q1: Хамгийн сүүлд юунд гэдэс хөштлөө инээсэн бэ?
friends a2: Ирээдүйгээ мэдэх | Өнгөрснөө өөрчлөх
friends d1: Нэг кино сонгоод үггүйгээр дүрслэн үзүүл. Бусад нь таана.
work w1: Хэн нь хамгийн сайн зохион байгуулагч вэ?
work n1: Амралтын өдөр ажлын и-мэйлд хариулж байсан хүн гараа өргө.
couple q1: Хайртай хүнээ хамгийн түрүүнд хэнд танилцуулсан бэ?
family d1: Гэр бүлийн нэг гишүүнийг дуурай. Бусад нь хэн болохыг таана.
hot q3: Хамгийн романтик гэж боддог болзоо ямар байх вэ?
hot r3: Анхны болзоонд хэлж болохгүй 3 зүйл хэл. (timer 15 seconds)"""

SCHEMA = {
    'type': 'object',
    'properties': {
        'items': {
            'type': 'array',
            'items': {
                'type': 'object',
                'properties': {
                    'id': {'type': 'integer'},
                    'decision': {'type': 'string', 'enum': list(DECISIONS)},
                    'deck': {'type': 'string', 'enum': list(DECKS)},
                    'level': {'type': 'string', 'enum': ['1', '2', '3']},
                    'text': {'type': 'string'},
                    'reason': {'type': 'string'},
                },
                'required': ['id', 'decision', 'deck', 'level', 'text', 'reason'],
                'additionalProperties': False,
            },
        },
    },
    'required': ['items'],
    'additionalProperties': False,
}


# ── Орчин ──────────────────────────────────────────────────────────────────
def load_env(path):
    out = {}
    try:
        with open(path) as f:
            for ln in f:
                ln = ln.strip()
                if not ln or ln.startswith('#') or '=' not in ln:
                    continue
                k, v = ln.split('=', 1)
                out[k.strip()] = v.strip().strip('"').strip("'")
    except FileNotFoundError:
        pass
    return out


def _psql(args, stdin=None):
    p = subprocess.run(['docker', 'exec', '-i', CONTAINER, 'psql', '-U', 'games', '-d', 'games',
                        '-v', 'ON_ERROR_STOP=1'] + args,
                       input=stdin, capture_output=True, text=True)
    if p.returncode:
        raise SystemExit('psql: ' + p.stderr.strip())
    return p.stdout


def psql_json(sql):
    out = _psql(['-t', '-A', '-c', sql]).strip()
    return json.loads(out) if out else None


def psql_tx(sql):
    return _psql(['-1', '-q', '-f', '-'], stdin=sql)


# ── Цэвэр функцууд (тестлэгдэнэ) ────────────────────────────────────────────
def dq(text):
    """SQL-д утгыг dollar-quote-оор оруулна: ямар ч хашилт SQL-ийг эвдэхгүй (injection хаагдана)."""
    s = str(text)
    while True:
        tag = '$j' + secrets.token_hex(4) + '$'
        if tag not in s:
            return tag + s + tag


def one_line(s):
    return re.sub(r'\s+', ' ', str(s or '')).strip()


def valid_text(t, q):
    """Тоглоомын хэлбэрт таарах эсэх: урт, «А | Б» хэлбэр, зураасгүй."""
    if not q or '—' in q or '–' in q:
        return False
    if t == 'a':
        parts = q.split(' | ')
        if len(parts) != 2 or not all(parts) or any(len(x) > OPT_MAX or '|' in x for x in parts):
            return False
    return TEXT_MIN <= len(q) <= TEXT_MAX


def keep_text(orig, t, fixed):
    """Claude-ын зассан бичвэрийг зөвхөн бага зэргийн засвар бол авна, эс бөгөөс эх бичвэр."""
    fixed = one_line(fixed)
    if t == 'a':
        fixed = ' | '.join(one_line(x) for x in fixed.split('|')) if fixed.count('|') == 1 else fixed
    if fixed == orig or not valid_text(t, fixed):
        return orig
    ratio = difflib.SequenceMatcher(None, orig.lower(), fixed.lower()).ratio()
    return fixed if ratio >= 0.85 else orig


def normalize(items, batch):
    """Claude-ын хариуг шалгана. Багцад байхгүй, давхардсан, буруу утгатай мөрийг хаяна.
    Хариу өгөөгүй асуултыг 'hold' болгоно (дахин дахин Claude руу явуулж мөнгө үрэхгүй)."""
    by_id = {int(r['id']): r for r in batch}
    out, seen = [], set()
    for it in items or []:
        try:
            i = int(it.get('id'))
        except (TypeError, ValueError):
            continue
        if i not in by_id or i in seen:
            continue
        d = it.get('decision')
        deck = it.get('deck')
        try:
            lv = int(it.get('level'))
        except (TypeError, ValueError):
            lv = 0
        if d not in DECISIONS or deck not in DECKS or lv not in (1, 2, 3):
            continue
        seen.add(i)
        src = by_id[i]
        q = keep_text(src['q'], src['t'], it.get('text', '')) if d == 'ok' else src['q']
        out.append({'id': i, 'status': d, 'deck': deck, 'level': lv,
                    'reason': one_line(it.get('reason'))[:200], 'q': q})
    for i, src in by_id.items():
        if i not in seen:
            out.append({'id': i, 'status': 'hold', 'deck': None, 'level': None,
                        'reason': 'Шалгагч хариу өгсөнгүй, хүн шалгана.', 'q': src['q']})
    return out


def build_prompt(batch):
    lines = ['Cards to check (JSON, one per line). "l" is the level the player picked; "s" is the timer in seconds for type r.']
    for r in batch:
        lines.append(json.dumps({'id': int(r['id']), 'type': r['t'], 'type_means': TYPE_NAMES.get(r['t'], ''),
                                 'l': int(r.get('l') or 1), 'text': r['q']}, ensure_ascii=False))
    lines.append('Return one item for every id.')
    return '\n'.join(lines)


def update_sql(rows):
    return ('update helchih_questions h set status = x.status, deck = x.deck, level = x.level, reason = x.reason,\n'
            '       q = x.q, model = ' + dq(MODEL) + ', checked_at = now()\n'
            '  from jsonb_to_recordset(' + dq(json.dumps(rows, ensure_ascii=False)) + '::jsonb)\n'
            '       as x(id bigint, status text, deck text, level smallint, reason text, q text)\n'
            ' where h.id = x.id and h.status = \'new\';\n')


# ── Claude ─────────────────────────────────────────────────────────────────
def ask_claude(api_key, prompt):
    import anthropic   # ⚠ зөвхөн энд: selftest SDK-гүй орчинд ч ажиллана
    client = anthropic.Anthropic(api_key=api_key)
    resp = client.beta.messages.create(
        model=MODEL,
        max_tokens=16000,
        betas=['server-side-fallback-2026-07-01'],
        fallbacks='default',
        output_config={'effort': 'medium',
                       'format': {'type': 'json_schema', 'schema': SCHEMA}},
        system=SYSTEM,
        messages=[{'role': 'user', 'content': prompt}],
    )
    u = getattr(resp, 'usage', None)
    if u is not None:
        print('tokens: in %s · out %s' % (getattr(u, 'input_tokens', '?'), getattr(u, 'output_tokens', '?')))
    if resp.stop_reason == 'refusal':
        return None        # бүгдийг хүнд үлдээнэ
    if resp.stop_reason == 'max_tokens':
        raise RuntimeError('хариу таслагдав (max_tokens)')
    text = next((b.text for b in resp.content if b.type == 'text'), '')
    return json.loads(text).get('items') or []


def api_key():
    key = load_env(AI_ENV).get('ANTHROPIC_API_KEY')
    if not key:
        raise SystemExit('ANTHROPIC_API_KEY олдсонгүй: ' + AI_ENV)
    return key


def run_try(text):
    t = 'a' if ' | ' in text else 'q'
    batch = [{'id': 1, 't': t, 'l': 1, 'q': one_line(text)}]
    items = ask_claude(api_key(), build_prompt(batch))
    print(json.dumps(normalize(items, batch) if items is not None else 'refusal', ensure_ascii=False, indent=1))


def main():
    where = "status = 'new'" + ('' if WITH_TEST else ' and not is_test')
    batch = psql_json("select coalesce(json_agg(x order by id), '[]') from "
                      "(select id, t, l, q from helchih_questions where " + where + " order by id limit %d) x" % BATCH) or []
    if not batch:
        return
    items = ask_claude(api_key(), build_prompt(batch))
    if items is None:
        rows = [{'id': int(r['id']), 'status': 'hold', 'deck': None, 'level': None,
                 'reason': 'Шалгагч татгалзсан, хүн шалгана.', 'q': r['q']} for r in batch]
    else:
        rows = normalize(items, batch)
    n = {d: sum(1 for r in rows if r['status'] == d) for d in DECISIONS}
    print('%d асуулт: ok %d · no %d · hold %d%s' % (len(rows), n['ok'], n['no'], n['hold'], ' (DRY)' if DRY else ''))
    if DRY:
        print(json.dumps(rows, ensure_ascii=False, indent=1))
        return
    psql_tx(update_sql(rows))


# ── Тест (сүлжээгүй) ───────────────────────────────────────────────────────
def selftest():
    ok = 0

    def check(cond, name):
        nonlocal ok
        if not cond:
            raise SystemExit('FAIL: ' + name)
        ok += 1

    s = "x$j1$ ' ; drop table t; --"
    d = dq(s)
    check(d.startswith('$j') and d.endswith(d[:11]) and d[11:-11] == s, 'dq бичвэрийг бүтнээр нь хашина')
    check(valid_text('q', 'Хамгийн их айдаг зүйл чинь юу вэ?'), 'энгийн асуулт хүчинтэй')
    check(not valid_text('q', 'Богино'), 'хэт богино хүчингүй')
    check(not valid_text('q', 'Асуулт — зураастай байна уу?'), 'зураастай хүчингүй')
    check(valid_text('a', 'Далайн эрэг | Уулын оргил'), '«А | Б» хүчинтэй')
    check(not valid_text('a', 'Далайн эрэг | Уул | Тал'), 'гурван сонголт хүчингүй')
    check(not valid_text('a', 'Далайн эрэг / Уулын оргил'), '«|»-гүй хүчингүй')

    orig = 'Хамгийн сүүлд хэнтэй хамт инээд алдсан бэ'
    check(keep_text(orig, 'q', orig + '?') == orig + '?', 'цэг таслал засварыг авна')
    check(keep_text(orig, 'q', 'Чи хэнд хайртай вэ?') == orig, 'бүрэн өөр бичвэрийг авахгүй')
    check(keep_text(orig, 'q', '') == orig, 'хоосон засварыг авахгүй')
    check(keep_text('Далайн эрэг | Уулын оргил', 'a', 'Далайн эрэг|Уулын  оргил') == 'Далайн эрэг | Уулын оргил',
          '«А | Б» хэлбэрийг сэргээнэ')

    batch = [{'id': 5, 't': 'q', 'l': 1, 'q': orig}, {'id': 6, 't': 'd', 'l': 2, 'q': 'Нэг дуу 20 секунд дуул.'},
             {'id': 7, 't': 'q', 'l': 1, 'q': 'Тест тест тест'}]
    items = [
        {'id': 5, 'decision': 'ok', 'deck': 'friends', 'level': '1', 'text': orig + '?', 'reason': 'Найзуудад тохирно.'},
        {'id': 5, 'decision': 'no', 'deck': 'friends', 'level': '1', 'text': '', 'reason': 'давхар'},
        {'id': 6, 'decision': 'ok', 'deck': 'nope', 'level': '1', 'text': '', 'reason': ''},
        {'id': 99, 'decision': 'ok', 'deck': 'work', 'level': '1', 'text': 'x', 'reason': ''},
        {'id': 7, 'decision': 'no', 'deck': 'friends', 'level': '1', 'text': 'Өөр бичвэр', 'reason': 'Тоглох боломжгүй.'},
    ]
    rows = {r['id']: r for r in normalize(items, batch)}
    check(set(rows) == {5, 6, 7}, 'зөвхөн багцын асуулт, нэг удаа')
    check(rows[5]['status'] == 'ok' and rows[5]['q'] == orig + '?' and rows[5]['level'] == 1, 'эхний шийдвэр ялна')
    check(rows[6]['status'] == 'hold' and rows[6]['deck'] is None, 'буруу багц → хүн шалгана')
    check(rows[7]['status'] == 'no' and rows[7]['q'] == batch[2]['q'], 'татгалзсан асуултын бичвэр өөрчлөгдөхгүй')

    sql = update_sql(list(rows.values()))
    check("h.status = 'new'" in sql and 'jsonb_to_recordset' in sql, 'зөвхөн шинэ мөрийг шинэчилнэ')
    check("drop table" not in update_sql([{'id': 1, 'status': 'no', 'deck': None, 'level': None,
                                           'reason': "'; drop table x; --", 'q': 'a'}]).split('$')[0],
          'бичвэр SQL-ийн гадна гарахгүй')
    p = build_prompt(batch)
    check(p.count('"id"') == 3 and 'type_means' in p, 'асуулт бүр промптод орно')
    check(SCHEMA['properties']['items']['items']['required'] == ['id', 'decision', 'deck', 'level', 'text', 'reason'],
          'схем бүх талбарыг шаардана')
    check(set(SCHEMA['properties']['items']['items']['properties']['deck']['enum']) == set(DECKS), 'багцын жагсаалт')
    check('—' not in SYSTEM.split('Never use')[0] and '–' not in SYSTEM.split('Never use')[0], 'промптод зураас алга')
    print('selftest OK: %d шалгалт' % ok)


if __name__ == '__main__':
    if '--selftest' in sys.argv:
        selftest()
    elif '--try' in sys.argv:
        run_try(' '.join(sys.argv[sys.argv.index('--try') + 1:]))
    else:
        main()
