#!/usr/bin/env python3
"""Замкнутая симуляция: 45 дней автопилот управляет кампанией через настоящие функции базы.

Мир придуманный (разброс качества зон задан допущением), код настоящий. Сравнивать варианты можно,
прогнозировать выручку нельзя. Нужны numpy и psycopg2, подключение берётся из PG*-переменных.
  python3 tests/sim/closed_loop.py [прогонов] [бюджет в день]
KINDS: autopilot судит только по лидам, «autopilot ReachEffect» умеет только отключать и возвращать (ставок по источникам там нет), «autopilot+клики» видит ещё клики ленда, «+ставка» поднимает ставку до MAX_CPM.
SILENT: доля мусорных зон, которые не кликают вовсе. Остальные мусорные кликают как живые, но не пишут боту.
"""
import math, os, sys, subprocess, numpy as np, psycopg2
from psycopg2.extras import execute_values
N, B = int(sys.argv[1]) if len(sys.argv) > 1 else 8, float(sys.argv[2]) if len(sys.argv) > 2 else 100.
KINDS = os.environ.get('KINDS', 'без оптимизации,handoff,autopilot').split(','); SS = [float(x) for x in os.environ.get('SS', '1,1.5,2.5').split(',')]
SILENT, CR, TOP = float(os.environ.get('SILENT', '.5')), .15, float(os.environ.get('MAX_CPM', '4'))
# цена рынка относительно ставки; сколько бюджетов в день можно выкупить на полной ставке
WORLDS = [('Ставка выше рынка, трафика в 3 раза больше бюджета', .7, 3.), ('Ставка около рынка, трафика ровно на бюджет', 1., 1.), ('Ставка вдвое ниже рынка, бюджет не выкупается', 2., .7)]
Z, D, DB = 200, int(os.environ.get('DAYS', 45)), f"opt_sim_{os.getpid()}"
root = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

def cdf(x): return 0.5*(1+np.vectorize(math.erf)(x/math.sqrt(2)))

def world(rng, S, market, stock):
    """Качество зон и цена трафика. win-rate зоны = доля аукционов, где ставка выше лучшей чужой и не ниже минимума площадки."""
    a = 1/np.arange(1, Z+1)**.9; ln = lambda s: np.exp(rng.normal(-s*s/2, s, Z)); u = rng.random(Z)
    o = ln(.5); m = np.where(u < .35, .1, 1.)*ln(.4); c = np.where((u >= .35) & (u < .5), .1, 1.)*ln(.4); s = ln(.5)
    med = market*np.exp(rng.normal(0, .35, Z)); floor = np.where(rng.random(Z) < .3, market*rng.uniform(.3, .9, Z), 0)
    win = lambda w: np.where(w >= floor, cdf(np.log(np.maximum(w, 1e-9)/med)/.35), 0)
    v = a*win(np.ones(Z)); a = a*stock/v.sum(); v = v/v.sum()          # auctions: стоимость всего доступного за день при 100% ставки = stock бюджетов
    lead = 1.45*o*m/(v*o*m).sum(); q = np.minimum(.248*c/((v*lead*c).sum()/(v*lead).sum()), .9); sale = np.minimum(.0278*s, .9)
    r2 = np.random.default_rng(int(u[0]*1e9)); cr = np.minimum(CR*np.exp(r2.normal(0, .3, Z))*np.where((u < .35) & (r2.random(Z) > SILENT), .1, 1), .6)  # доля кликов ленда, ставших диалогом
    k = (v*lead*q*sale).sum()*100*S                       # средний CAC на старте = 100*S
    return a, win, v, lead/k, q, sale, lead/k*q*sale, cr, r2

def handoff(sp, L, Q, SA, op):                            # правила из исходного handoff
    return ((L == 0) & (sp >= 7)) | ((Q == 0) & (sp >= 11)) | ((SA == 0) & (sp >= 55)) | ((op >= 10) & (L < .09*op))

def simulate(kind, S, market, stock, seed):
    rng = np.random.default_rng(seed); a, win, v, lead, q, sale, eff, cr, r2 = world(rng, S, market, stock); zid = [f"{i//4}:{i}" for i in range(Z)]
    w = np.ones(Z); on = np.ones(Z, bool); sp = np.zeros(Z); L = np.zeros(Z); Q = np.zeros(Z); SA = np.zeros(Z); OP = np.zeros(Z)
    sold = 0; pend = []; paused = None; cur = None; cpm = 1.; clicks, ramp = '+клики' in kind, '+ставка' in kind
    if kind.startswith('autopilot'):
        cn = psycopg2.connect(dbname=DB); cn.autocommit = True; cur = cn.cursor()
        cur.execute("TRUNCATE opt.zone_spend, opt.click, opt.event, opt.qual_log, opt.zone_state, opt.decision, opt.run, opt.outbox, opt.target_log, opt.zone_net, opt.campaign_cfg CASCADE")
        cur.execute("INSERT INTO opt.campaign_cfg(campaign_id,initial_msg,initial_qual,coeff_scale,net_editable) VALUES ('1',0.69,2.78,1,true)")
        re = 'ReachEffect' in kind; net = 'reacheffect' if re else 'youtarget'
        if re: cur.execute("UPDATE opt.campaign_cfg SET network='reacheffect', net_ads='{1}', canary_coeff=true")
        if ramp: cur.execute("UPDATE opt.campaign_cfg SET max_cpm=%s, day_limit=%s, bid_since=current_date", (TOP, B))
    n = 0
    for d in range(D):
        if paused is not None: break
        bids = a*B*on*np.exp(rng.normal(0, .25, Z)); f = win(w*cpm); pace = min(1, B/max((bids*f*w*cpm).sum(), 1e-9)); bids = bids*pace; y = bids*f; x = y*w*cpm
        nl = rng.poisson(y*lead); nq = rng.binomial(nl, q); ns = rng.binomial(nq, sale); no = nl + rng.poisson(y*lead.mean()*5)
        sp += x; L += nl; OP += no; sold += (y*eff).sum(); pend.append((nq, ns))
        if len(pend) > 2: Q += pend[-3][0]
        if len(pend) > 5: SA += pend[-6][1]
        if kind == 'handoff': on &= ~handoff(sp, L, Q, SA, OP)
        if not cur: continue
        # сутки прошли: сдвигаем прошлое на день назад
        cur.execute("""UPDATE opt.zone_spend SET stat_date=stat_date-1; UPDATE opt.click SET clicked_at=clicked_at-interval '1 day';
          UPDATE opt.event SET happened_at=happened_at-interval '1 day', received_at=received_at-interval '1 day';
          UPDATE opt.zone_state SET since=since-interval '1 day', stats_from=CASE WHEN stats_from>'2001-01-01' THEN stats_from-1 ELSE stats_from END;
          UPDATE opt.decision SET created_at=created_at-interval '1 day', applied_at=applied_at-interval '1 day', claimed_at=claimed_at-interval '1 day';
          UPDATE opt.run SET day=day-1; DELETE FROM opt.outbox;
          UPDATE opt.campaign_cfg SET last_day_done=last_day_done-1, last_calibration=last_calibration-1, quality_through=quality_through-1, spend_loaded_at=now(), events_loaded_at=now()""" + ("; UPDATE opt.zone_visit SET stat_date=stat_date-1, loaded_at=loaded_at-interval '1 day'" if clicks else '') + ('; UPDATE opt.campaign_cfg SET bid_since=bid_since-1, ramp_hold=ramp_hold-1' if ramp else ''))
        execute_values(cur, "INSERT INTO opt.zone_spend(campaign_id,zone_id,stat_date,impressions,spend) VALUES %s", [('1', zid[i], int(y[i]/1.5*1000), round(float(x[i]), 6)) for i in range(Z) if x[i] > 0], template="(%s,%s,current_date-1,%s,%s)")
        if HAS_BIDS: execute_values(cur, "UPDATE opt.zone_spend s SET bids=v.b FROM (VALUES %s) v(z,b) WHERE s.zone_id=v.z AND s.stat_date=current_date-1", [(zid[i], int(bids[i]/1.5*1000)) for i in range(Z) if x[i] > 0])
        if clicks:
            nc = nl + r2.poisson(y*lead*(1/cr-1)); vis = r2.binomial((y/1.5*1000).astype(int), .64)
            execute_values(cur, "INSERT INTO opt.zone_visit(campaign_id,zone_id,stat_date,visits,lp_clicks) VALUES %s", [('1', zid[i], int(max(vis[i], nc[i])), int(nc[i])) for i in range(Z) if x[i] > 0], template="(%s,%s,current_date-1,%s,%s)")
        ck, ev = [], []
        for i in np.nonzero(nl)[0]:
            for j in range(nl[i]):
                n += 1; ck.append((f"s{n}", '1', zid[i])); ev.append((f"s{n}", 'message', 0))
                if j < nq[i]: ev.append((f"s{n}", 'qualified', 0))
                if j < ns[i]: ev.append((f"s{n}", 'sale', int(rng.choice([1, 3, 5]))))
        if ck: execute_values(cur, "INSERT INTO opt.click(subid,campaign_id,zone_id,clicked_at) VALUES %s", ck, template="(%s,%s,%s,current_date-interval '12 hours')")
        if ev: execute_values(cur, "INSERT INTO opt.event(subid,type,happened_at,received_at) VALUES %s", ev, template="(%s,%s,now(),now()+%s*interval '1 day')")
        if d in (3, 10, 20): cur.execute("ANALYZE")
        cur.execute("SELECT opt.set_quality_through('1',current_date-2), opt.daily_run('1')")
        while True:                                       # применение: сеть отвечает честно
            cur.execute("SELECT decision_id, array_agg(body ORDER BY seq), min(method||' '||path) FROM opt.claim_calls(100,%s) GROUP BY 1 ORDER BY 1", (net,)); r = cur.fetchall()
            if not r: break
            for did, bodies, call in r:
                if re:                                    # чёрный список один, поэтому контрольное чтение видит его целиком
                    b = bodies[0]
                    if 'value' in b: cpm = float(b['value'])/1.5; ver = {'data': [{'id': 1, 'isactive': True, 'bid_amount': b['value']}]}
                    elif 'active' in b: paused = d+1; ver = {'is_paused': True, 'is_active': False}
                    else:
                        z = b['items'][0] if 'items' in b else call.split('/')[-1].replace('%3A', ':'); on[int(z.split(':')[1])] = 'items' not in b
                        ver = {'id': 9, 'is_active': True, 'ad_type': 11, 'campaign_ids': [1], 'items': [zid[i] for i in range(Z) if not on[i]]}
                    cur.execute("SELECT opt.finish_decision(%s, '{200}', %s)", (did, psycopg2.extras.Json(ver))); assert cur.fetchone()[0] == 'applied'; continue
                zone = bodies[0].get('zone_id')
                if 'cost' in bodies[0]: cpm = float(bodies[0]['cost'])/1.5; ver = {'cost': bodies[0]['cost']}
                elif zone is None: paused = d+1; ver = {'is_running': False}
                else:
                    i = int(zone.split(':')[1])
                    for b in bodies:
                        if 'coeff' in b: w[i] = b['coeff']
                        else: on[i] = b['enabled']
                    ver = {'items': [{'zone_id': zone, 'enabled': bool(on[i]), 'coeff': float(w[i])}]}
                cur.execute("SELECT opt.finish_decision(%s, %s, %s)", (did, [204]*len(bodies), psycopg2.extras.Json(ver))); assert cur.fetchone()[0] == 'applied'
    good = eff >= .01
    keep = np.where(on, np.minimum(win(w*cpm)/np.maximum(win(np.ones(Z)), 1e-9), 1), 0)
    lost = lambda k: (v*good*(1-k)).sum()/max((v*good).sum(), 1e-9)
    return sp.sum(), sold, L.sum(), lost(on), lost(keep), paused, cpm*1.5

env = {**os.environ, 'PGDATABASE': 'postgres'}
subprocess.run(['psql', '-qc', f'CREATE DATABASE {DB}'], env=env, check=True)
try:
    subprocess.run(['sh', f'{root}/db/migrate.sh'], env={**env, 'PGDATABASE': DB}, check=True, stdout=subprocess.DEVNULL)
    HAS_BIDS = 'NOBIDS' not in os.environ and b'1' in subprocess.run(['psql','-qAtX','-d',DB,'-c',"SELECT 1 FROM information_schema.columns WHERE table_schema='opt' AND table_name='zone_spend' AND column_name='bids'"], capture_output=True).stdout
    subprocess.run(['psql', '-qd', DB, '-c', 'ALTER TABLE opt.zone_spend DROP CONSTRAINT zone_spend_pkey; CREATE INDEX ON opt.zone_spend(campaign_id,zone_id,stat_date); ALTER TABLE opt.zone_visit DROP CONSTRAINT zone_visit_pkey; CREATE INDEX ON opt.zone_visit(campaign_id,zone_id,stat_date)'], check=True)
    print(f"{N} прогонов, {D} дней, ${B:.0f} в день, {Z} зон")
    for name, market, stock in [w for i, w in enumerate(WORLDS) if str(i) in os.environ.get('WORLDS', '012')]:
        for S in SS:
            print(f"\n{name}. CAC на старте около ${100*S:.0f}")
            for kind in KINDS:
                r = [simulate(kind, S, market, stock, 100+i) for i in range(N)]; sp, so, le, gl, th = [np.array([x[k] for x in r], float) for k in range(5)]; ps = [x[5] for x in r if x[5]]; cp = np.mean([x[6] for x in r])
                print(f"  {kind:24} расход ${sp.mean():6.0f}  лид ${sp.sum()/le.sum():.2f}  продаж {so.mean():5.1f} ± {so.std()/max(N-1,1)**.5:.1f}  CAC ${sp.sum()/max(so.sum(),1):4.0f}  хороших зон отключено {gl.mean()*100:3.0f}%, потеряно объёма {th.mean()*100:3.0f}%" + (f"  ставка ${cp:.2f}" if '+ставка' in kind else '') + (f"  остановлено {len(ps)} из {N}, день {int(np.median(ps))}" if ps else ''), flush=True)
finally:
    subprocess.run(['psql', '-qc', f'DROP DATABASE {DB} WITH (FORCE)'], env=env)
