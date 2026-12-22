#!/usr/bin/env python3
"""Замкнутая симуляция: 45 дней автопилот управляет кампанией через настоящие функции базы.

Мир придуманный (разброс качества зон задан допущением), код настоящий. Сравнивать варианты можно,
прогнозировать выручку нельзя. Нужны numpy и psycopg2, подключение берётся из PG*-переменных.
  python3 tests/sim/closed_loop.py [прогонов] [бюджет в день]
"""
import os, sys, subprocess, numpy as np, psycopg2
from psycopg2.extras import execute_values
N, B = int(sys.argv[1]) if len(sys.argv) > 1 else 8, float(sys.argv[2]) if len(sys.argv) > 2 else 100.
Z, D, DB = 200, 45, f"opt_sim_{os.getpid()}"
root = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

def world(rng, S):
    v = 1/np.arange(1, Z+1)**.9; v /= v.sum(); ln = lambda s: np.exp(rng.normal(-s*s/2, s, Z)); u = rng.random(Z)
    o = ln(.5); m = np.where(u < .35, .1, 1.)*ln(.4); c = np.where((u >= .35) & (u < .5), .1, 1.)*ln(.4); s = ln(.5)
    lead = 1.45*o*m/(v*o*m).sum(); q = np.minimum(.248*c/((v*lead*c).sum()/(v*lead).sum()), .9); sale = np.minimum(.0278*s, .9)
    k = (v*lead*q*sale).sum()*100*S                       # средний CAC на старте = 100*S
    return v, lead/k, q, sale, lead/k*q*sale              # доля объёма, лидов на $1 базовой цены, доли, продаж на $1

def handoff(sp, L, Q, SA, op):                            # правила из исходного handoff
    return ((L == 0) & (sp >= 7)) | ((Q == 0) & (sp >= 11)) | ((SA == 0) & (sp >= 55)) | ((op >= 10) & (L < .09*op))

def simulate(kind, S, seed):
    rng = np.random.default_rng(seed); v, lead, q, sale, eff = world(rng, S); zid = [f"{i//4}:{i}" for i in range(Z)]
    w = np.ones(Z); on = np.ones(Z, bool); sp = np.zeros(Z); L = np.zeros(Z); Q = np.zeros(Z); SA = np.zeros(Z); OP = np.zeros(Z)
    sold = 0; pend = []; paused = None; cur = None
    if kind == 'autopilot':
        cn = psycopg2.connect(dbname=DB); cn.autocommit = True; cur = cn.cursor()
        cur.execute("TRUNCATE opt.zone_spend, opt.click, opt.event, opt.qual_log, opt.zone_state, opt.decision, opt.run, opt.outbox, opt.target_log, opt.zone_net, opt.campaign_cfg")
        cur.execute("INSERT INTO opt.campaign_cfg(campaign_id,initial_msg,initial_qual,coeff_scale,net_editable) VALUES ('1',0.69,2.78,1,true)")
    n = 0
    for d in range(D):
        if paused is not None: break
        y = v*on*w; y = y/max((y*w).sum(), 1e-9)*B; y = np.minimum(y, 3*v*B*w)*on; x = y*w
        nl = rng.poisson(y*lead); nq = rng.binomial(nl, q); ns = rng.binomial(nq, sale); no = nl + rng.poisson(y*lead.mean()*5)
        sp += x; L += nl; OP += no; sold += ns.sum(); pend.append((nq, ns))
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
          UPDATE opt.campaign_cfg SET last_day_done=last_day_done-1, last_calibration=last_calibration-1, quality_through=quality_through-1, spend_loaded_at=now(), events_loaded_at=now()""")
        execute_values(cur, "INSERT INTO opt.zone_spend(campaign_id,zone_id,stat_date,impressions,spend) VALUES %s", [('1', zid[i], int(y[i]/1.5*1000), round(float(x[i]), 6)) for i in range(Z) if x[i] > 0], template="(%s,%s,current_date-1,%s,%s)")
        ck, ev = [], []
        for i in np.nonzero(nl)[0]:
            for j in range(nl[i]):
                n += 1; ck.append((f"s{n}", '1', zid[i])); ev.append((f"s{n}", 'message', 0))
                if j < nq[i]: ev.append((f"s{n}", 'qualified', 0))
                if j < ns[i]: ev.append((f"s{n}", 'sale', int(rng.choice([1, 3, 5]))))
        if ck: execute_values(cur, "INSERT INTO opt.click(subid,campaign_id,zone_id,clicked_at) VALUES %s", ck, template="(%s,%s,%s,current_date-interval '12 hours')")
        if ev: execute_values(cur, "INSERT INTO opt.event(subid,type,happened_at,received_at) VALUES %s", ev, template="(%s,%s,now(),now()+%s*interval '1 day')")
        cur.execute("SELECT opt.set_quality_through('1',current_date-2), opt.daily_run('1')")
        while True:                                       # применение: сеть отвечает честно
            cur.execute("SELECT decision_id, array_agg(body ORDER BY seq) FROM opt.claim_calls() GROUP BY 1 ORDER BY 1"); r = cur.fetchall()
            if not r: break
            for did, bodies in r:
                zone = bodies[0].get('zone_id')
                if zone is None: paused = d+1; ver = {'is_running': False}
                else:
                    i = int(zone.split(':')[1])
                    for b in bodies:
                        if 'coeff' in b: w[i] = b['coeff']
                        else: on[i] = b['enabled']
                    ver = {'items': [{'zone_id': zone, 'enabled': bool(on[i]), 'coeff': float(w[i])}]}
                cur.execute("SELECT opt.finish_decision(%s, %s, %s)", (did, [204]*len(bodies), psycopg2.extras.Json(ver))); assert cur.fetchone()[0] == 'applied'
    good = eff >= .01
    return sp.sum(), sold, L.sum(), (v*(~on & good)).sum()/max((v*good).sum(), 1e-9), paused

env = {**os.environ, 'PGDATABASE': 'postgres'}
subprocess.run(['psql', '-qc', f'CREATE DATABASE {DB}'], env=env, check=True)
try:
    subprocess.run(['sh', f'{root}/db/migrate.sh'], env={**env, 'PGDATABASE': DB}, check=True, stdout=subprocess.DEVNULL)
    subprocess.run(['psql', '-qd', DB, '-c', 'ALTER TABLE opt.zone_spend DROP CONSTRAINT zone_spend_pkey; CREATE INDEX ON opt.zone_spend(campaign_id,zone_id,stat_date)'], check=True)
    print(f"{N} прогонов, {D} дней, ${B:.0f} в день, {Z} зон")
    for S in (1., 1.5, 2.5):
        print(f"\nCAC на старте около ${100*S:.0f}")
        for kind in ('без оптимизации', 'handoff', 'autopilot'):
            r = [simulate(kind, S, 100+i) for i in range(N)]; sp, so, le, gl = [np.array([x[k] for x in r], float) for k in range(4)]; ps = [x[4] for x in r if x[4]]
            print(f"  {kind:16} расход ${sp.mean():6.0f}  лид ${sp.sum()/le.sum():.2f}  продаж {so.mean():5.1f}  CAC ${sp.sum()/max(so.sum(),1):4.0f}  потеряно хороших зон {gl.mean()*100:3.0f}%" + (f"  остановлено {len(ps)} из {N}, день {int(np.median(ps))}" if ps else ''), flush=True)
finally:
    subprocess.run(['psql', '-qc', f'DROP DATABASE {DB} WITH (FORCE)'], env=env)
