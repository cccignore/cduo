"""token 用量统计和「记录」的测试：去重、增量读取、按换号记录算到哪个号、8 天前的并成小时合计、
按 API 价估算花费、从旧日志找回记录。全部用假数据，不碰真实的会话记录。

运行：python3 tests/test_usage.py
"""
import os, sys, json, time, pathlib, tempfile, io, contextlib
import datetime as dt, importlib.util, importlib.machinery

SRC = sys.argv[1] if len(sys.argv) > 1 else str(pathlib.Path(__file__).resolve().parent.parent / "cduo")
T = pathlib.Path(tempfile.mkdtemp(prefix="cduo-usage-"))
H = T/"home"; AS = T/"appsupport"; PR = T/"projects"
for d in (H, AS, PR): d.mkdir(parents=True)
os.environ.update(CDUO_HOME=str(H), CDUO_APP_SUPPORT=str(AS), CDUO_FAKE_DESKTOP="1", CDUO_DRY_PING="1", CDUO_NO_NOTIFY="1")
ld = importlib.machinery.SourceFileLoader("cduo", SRC); spec = importlib.util.spec_from_loader("cduo", ld)
m = importlib.util.module_from_spec(spec); ld.exec_module(m)

FAILS = []
def ok(c, msg):
    print(("PASS " if c else "FAIL ") + msg)
    if not c: FAILS.append(msg)

def iso(ts):
    return dt.datetime.fromtimestamp(ts, dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3] + "Z"

def reply(mid, ts, model="claude-opus-5-5", inp=10, out=100, cw=1000, cw1h=0, cr=5000, req=None, speed=None):
    u = {"input_tokens": inp, "output_tokens": out, "cache_creation_input_tokens": cw, "cache_read_input_tokens": cr,
         "cache_creation": {"ephemeral_1h_input_tokens": cw1h, "ephemeral_5m_input_tokens": cw - cw1h}}
    if speed: u["speed"] = speed
    return json.dumps({"type": "assistant", "timestamp": iso(ts), "requestId": req or f"req-{mid}",
                       "message": {"id": mid, "model": model, "usage": u, "content": [{"type": "text", "text": "hi"}]}}) + "\n"

def user_line(ts):
    return json.dumps({"type": "user", "timestamp": iso(ts), "message": {"role": "user", "content": "usage please"}}) + "\n"

NOW = time.time()
TODAY0 = dt.datetime.combine(dt.date.today(), dt.time()).timestamp()
cfg = json.loads(json.dumps(m.DEFAULT_CONFIG))
cfg["projects_dirs"] = [str(PR)]
cfg["claude_bin"] = "/usr/bin/true"
cfg["accounts"] = [{"name": n, "label": n.upper(), "cli_dir": str(H/"cli"/n)} for n in ("a", "b")]
m.save_config(cfg)

# ───── 1. 价格 ─────
ok(m.model_price("claude-opus-5-5") == (4, 20, 0.20) and m.model_price("claude-opus-5") == (5, 25, 0.50),
   "longest model id wins: opus-5-5 is not priced as opus-5")
ok(m.model_price("claude-opus-5-5[1m]") == (4, 20, 0.20), "suffixes after the id still match")
ok(m.model_price("gpt-9") is None and m.usage_cost("gpt-9", 1, 1, 1, 1, 1) == 0, "unknown models cost 0")
c = m.usage_cost("claude-opus-5-5", 1_000_000, 1_000_000, 1_000_000, 1_000_000, 1_000_000)
ok(abs(c - (4 + 20 + 4 * 1.25 + 4 * 2 + 0.20)) < 1e-9, f"input, output, 5m/1h cache writes and cache reads all priced: {c}")
ok(abs(m.usage_cost("claude-opus-5-5", 1_000_000, 0, 0, 0, 0, fast=True) - 8) < 1e-9, "fast mode costs double")
ok(m.fmt_tokens(16_900_000) == "16.9M" and m.fmt_tokens(2_600_000_000) == "2.6B" and m.fmt_tokens(950) == "950",
   "token counts read like 16.9M / 2.6B")

# ───── 2. 从旧日志找回记录 ─────
(H/"logs").mkdir(parents=True, exist_ok=True)
t0 = NOW - 3 * 86400
def L(ts, msg): return f"{dt.datetime.fromtimestamp(ts):%Y-%m-%d %H:%M:%S} {msg}\n"
(H/"logs"/"cduo.log.1").write_text(L(t0, "switch a -> b {'folders': 4}"))
(H/"logs"/"cduo.log").write_text(
    L(t0 + 3600, "ping a (现在让 a 开始计时（与上一个号错开 2h30m）) -> ok ")
    + L(t0 + 4000, "ping b (现在让 b 开始计时) -> FAIL 401")
    + L(t0 + 7000, "auto-switch to a (limit: 当前号用完了, app running)")
    + L(t0 + 7100, "switch b -> a {'folders': 4} (quiet)")
    + L(t0 + 7200, "switch a -> b {'folders': 4}")
    + L(t0 + 9000, "resumed: 大重构")
    + L(t0 + 9100, "resume manual: 飞书 CLI (the message showed up in '别的会话')")
    + L(t0 + 9200, "[dry] ping a (x)"))
hist = m.load_history()
kinds = [(e["k"], e.get("to") or e.get("name") or e.get("title")) for e in hist]
ok(kinds == [("switch", "b"), ("ping", "a"), ("ping", "b"), ("switch", "a"), ("switch", "b"), ("resume", "大重构"),
             ("resume", "飞书 CLI")], f"history is seeded from both log files, in order: {kinds}")
sw = [e for e in hist if e["k"] == "switch"]
ok(sw[1]["why"] == "limit" and sw[2]["why"] == "manual", "an auto-switch line gives the next switch its reason")
ok(hist[2]["ok"] is False and hist[6]["state"] == "manual", "failed pings and manual resumes keep their outcome")
(H/"logs"/"cduo.log").write_text(L(NOW, "switch b -> a {'folders': 4}"))
ok(len(m.load_history()) == len(hist), "seeding happens once: later log lines are not re-imported")

view = m.history_view(cfg)
ok(view[0]["kind"] == "resume" and view[0]["ok"] is False and "手动" in view[0]["detail"], f"newest first: {view[0]}")
ping_a = next(v for v in view if v["text"] == "A 开始计时")
ok(ping_a["detail"] == "提前计时，与上一个号错开 2 小时 30 分", f"ping gap reads in Chinese: {ping_a['detail']}")
ok(any(v["text"] == "B 预热失败" and not v["ok"] for v in view), "failed pings say so")
ok(any(v["text"] == "B → A" and v["detail"] == "额度用完，自动换号" for v in view), "switch shows labels and the reason")

# ───── 3. 记一条 ─────
m.record("ping", name="b", ok=True, why="手动")
ok(m.history_view(cfg, 1)[0] == {"t": m.history_view(cfg, 1)[0]["t"], "kind": "ping", "text": "B 开始计时",
                                  "detail": "手动预热", "ok": True, "name": "B"}, "record() appends an event that shows up first")
ok(m.history_view(cfg, days=1)[-1]["t"] >= m.now() - 86400 and len(m.history_view(cfg, days=1)) < len(m.history_view(cfg)),
   "days= keeps only recent records")
m.do_ping(cfg, cfg["accounts"][0], "现在让 a 开始计时")
ok(m.load_history()[-1].get("name") == "a", "pings are recorded")

# ───── 4. 统计：去重、分段写的同一条回复、子任务、终端会话、残行、合成消息 ─────
m.HISTORY.write_text("")                       # 重新来：只留下面这条换号
T_SW = NOW - 2 * 3600
m.record("switch", **{"from": "a", "to": "b", "why": "manual"})
lines = m.HISTORY.read_text().splitlines()
e = json.loads(lines[-1]); e["t"] = T_SW
m.HISTORY.write_text(json.dumps(e) + "\n")

DESK, TERM = "11111111-1111-1111-1111-111111111111", "22222222-2222-2222-2222-222222222222"
f = AS/"claude-code-sessions"/"acc"/"org"; f.mkdir(parents=True)
(f/"local_x.json").write_text(json.dumps({"sessionId": "local_x", "cliSessionId": DESK, "lastActivityAt": NOW}))
proj = PR/"-Users-me-proj"; proj.mkdir()
t_a, t_b = T_SW - 600, T_SW + 600                # 换号前后各一条
main = proj/f"{DESK}.jsonl"
main.write_text(user_line(t_a) + reply("m1", t_a, out=40) + reply("m1", t_a, out=100)   # 同一条回复分两行写
                + reply("m2", t_b) + reply("syn", t_b, model="<synthetic>"))
(proj/DESK/"subagents").mkdir(parents=True)
(proj/DESK/"subagents"/"agent-1.jsonl").write_text(reply("m3", t_b, model="claude-haiku-5-5"))
(proj/f"{TERM}.jsonl").write_text(reply("m1", t_a, out=100) + reply("m4", t_b))   # 抄过来的 m1 + 终端里的 m4
(proj/"half.jsonl").write_text(reply("m5", t_b).rstrip("\n"))                    # 还没写完的一行
(H/"cli"/"a"/"projects"/"p").mkdir(parents=True)
(H/"cli"/"a"/"projects"/"p"/"s.jsonl").write_text(reply("m6", t_b, model="claude-haiku-5-5"))   # a 专用目录

c = m.scan_usage(cfg)
rec = c["recent"]
ok(set(k.split(":")[0] for k in rec) == {"m1", "m2", "m3", "m4", "m6"}, f"each reply counted once, synthetic and half lines skipped: {sorted(rec)}")
ok(rec["m1:req-m1"][4] == 100, "a reply written in two lines keeps the larger output count")
acct = {k.split(":")[0]: r[2] for k, r in rec.items()}
ok(acct == {"m1": "a", "m2": "b", "m3": "b", "m4": "", "m6": "a"},
   f"desktop replies follow the switch history, terminal ones are 'other', a's CLI dir is a's: {acct}")
mt = m.USAGE_CACHE.stat().st_mtime_ns
time.sleep(0.01)
m.scan_usage(cfg)
ok(m.USAGE_CACHE.stat().st_mtime_ns == mt, "a scan with nothing new doesn't rewrite the cache")
with open(proj/"half.jsonl", "a") as fh: fh.write("\n" + reply("m7", t_b))
c = m.scan_usage(cfg)
ok("m5:req-m5" in c["recent"] and "m7:req-m7" in c["recent"], "a finished line and appended lines are picked up next time")

s = m.usage_summary(cfg, c)
row = [10, 100, 1000, 0, 5000]
per = sum(row)
ok(s["all"]["tokens"] == per * 7, f"totals: 7 replies × {per} tokens = {s['all']['tokens']}")
cost_opus = m.usage_cost("claude-opus-5-5", *row)
cost_haiku = m.usage_cost("claude-haiku-5-5", *row)
ok(abs(s["all"]["cost"] - round(cost_opus * 5 + cost_haiku * 2, 2)) < 0.011, f"cost adds up per model: {s['all']['cost']}")
a = {x["name"]: x for x in s["accounts"]}
ok(a["a"]["d7"] == per * 2 and a["b"]["d7"] == per * 2 and a[""]["d7"] == per * 3 and a[""]["label"] == "其他（终端等）",
   f"per-account 7-day tokens: { {k: v['d7'] for k, v in a.items()} }")
ok(s["parts30"] == [10 * 7, 100 * 7, 1000 * 7, 5000 * 7], f"token mix: {s['parts30']}")
ok(s["models"][0]["model"] == "claude-opus-5-5" and s["models"][0]["tokens"] == per * 5, "models sorted by tokens")
ok(len(s["last24"]) == 24 and sum(s["last24"]) == per * 7, "last 24 hours by hour")

# 当前窗口：b 的 5 小时窗口从换号前开始，只算窗口里的
st = m.load_state()
st["accounts"]["b"] = {"ok": True, "util": 10, "resets_at": NOW + 4.5 * 3600, "fetched": NOW}
m.save_state(st)
s = m.usage_summary(cfg, c)
ok({x["name"]: x["window"] for x in s["accounts"]}["b"] == 0, "replies before b's window started don't count in it")
st["accounts"]["b"]["resets_at"] = NOW + 2 * 3600
m.save_state(st)
s = m.usage_summary(cfg, c)
ok({x["name"]: x["window"] for x in s["accounts"]}["b"] == per * 2, "tokens in b's current 5-hour window")

# ───── 5. 8 天前的并成小时合计；之后再出现的旧记录不再算 ─────
old_t = NOW - 10 * 86400
(proj/"old.jsonl").write_text(reply("o1", old_t) + reply("o2", old_t + 60))
m.USAGE_CACHE.unlink()                          # 第一次统计会把全部记录读一遍，包括很旧的
before = m.usage_summary(cfg, m.scan_usage(cfg))
c = json.loads(m.USAGE_CACHE.read_text())
ok(not any(k.startswith("o1") for k in c["recent"]) and sum(h[6] for h in c["hours"].values()) == 2,
   "replies older than 8 days are folded into hourly totals")
ok(before["all"]["tokens"] == per * 9 and before["d7"]["tokens"] == per * 7, "folded hours still count in all-time, not in 7 days")
(proj/"copy.jsonl").write_text(reply("o1", old_t))          # 新文件里抄了一条旧回复
after = m.usage_summary(cfg, m.scan_usage(cfg))
ok(after["all"]["tokens"] == before["all"]["tokens"], "an old reply copied into a new file is not counted again")
day = dt.date.fromtimestamp(old_t).isoformat()
ok(any(d == day and t == per * 2 for d, t, _ in after["daily"]), "folded replies keep their day in the heatmap")

# 文件被删掉：数据还在，只是不再跟踪它
(proj/"old.jsonl").unlink()
c = m.scan_usage(cfg)
ok(not any(p.endswith("old.jsonl") for p in c["files"]) and m.usage_summary(cfg, c)["all"]["tokens"] == per * 9,
   "deleted files are dropped from tracking, their tokens stay")

# 缓存坏了：重新统计
m.USAGE_CACHE.write_text("{broken")
ok(m.usage_summary(cfg, m.scan_usage(cfg))["d7"]["tokens"] == per * 7, "a corrupt cache is rebuilt")

# ───── 6. 命令行 ─────
out = io.StringIO()
with contextlib.redirect_stdout(out):
    m.cmd_usage(type("A", (), {"json": True})(), cfg)
j = json.loads(out.getvalue())
ok(set(j) == {"usage", "history"} and j["usage"]["d7"]["tokens"] == per * 7 and j["history"][0]["kind"] == "switch",
   "cduo usage --json gives usage and history")
out = io.StringIO()
with contextlib.redirect_stdout(out):
    m.cmd_usage(type("A", (), {"json": False})(), cfg)
ok("近 7 天" in out.getvalue() and "A → B" in out.getvalue(), "cduo usage prints a readable summary")

import shutil
shutil.rmtree(T, ignore_errors=True)
print(f"\n{'全部通过' if not FAILS else f'{len(FAILS)} 项失败'}")
sys.exit(1 if FAILS else 0)
