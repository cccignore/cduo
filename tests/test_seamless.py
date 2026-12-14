"""换号更顺的四项改进（A 不傻等、B 撞额度自动换、C 安静时提前换、D 给重启计时），全部用假数据。

运行：python3 tests/test_seamless.py
"""
import os, sys, json, time, pathlib, shutil, tempfile, importlib.util, importlib.machinery
SRC = sys.argv[1] if len(sys.argv) > 1 else str(pathlib.Path(__file__).resolve().parent.parent / "cduo")
T = pathlib.Path(tempfile.mkdtemp(prefix="cduo-test-"))
H = T/"home"; AS = T/"appsupport"; PR = T/"projects"
for d in (H, AS, PR): d.mkdir(parents=True)
os.environ.update(CDUO_HOME=str(H), CDUO_APP_SUPPORT=str(AS), CDUO_FAKE_DESKTOP="1", CDUO_DRY_PING="1", CDUO_NO_NOTIFY="1",
                  CDUO_RESUME_CHECK_WAIT="0")
ld = importlib.machinery.SourceFileLoader("cduo", SRC); spec = importlib.util.spec_from_loader("cduo", ld)
m = importlib.util.module_from_spec(spec); ld.exec_module(m)

FAILS = []
def ok(c, msg):
    print(("PASS " if c else "FAIL ") + msg)
    if not c: FAILS.append(msg)

ACC = {"A": "aaaaaaaa-0000-0000-0000-000000000001", "B": "bbbbbbbb-0000-0000-0000-000000000002"}
ORG = "cccccccc-0000-0000-0000-000000000003"
OTHER_ORG = "dddddddd-0000-0000-0000-000000000004"
cfg = dict(m.DEFAULT_CONFIG); cfg["projects_dirs"] = [str(PR)]
cfg["accounts"] = [{"name": n, "account_uuid": u, "org_uuid": ORG, "cli_dir": str(H/"cli"/n)} for n, u in ACC.items()]
cfg["prewarm_enabled"] = False
m.save_config(cfg)
for n in ACC:
    d = H/"desktop"/n; d.mkdir(parents=True); (d/"oauth.json").write_text("{}")
iso = lambda t: time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime(t)) + ".000Z"
U = lambda text, t: {"type": "user", "uuid": f"u{t}", "timestamp": iso(t), "message": {"role": "user", "content": text}}
A = lambda text, t: {"type": "assistant", "uuid": f"a{t}", "timestamp": iso(t), "message": {"role": "assistant", "content": [{"type": "text", "text": text}]}}
TU = lambda tid, t: {"type": "assistant", "uuid": f"t{t}", "timestamp": iso(t),
                     "message": {"role": "assistant", "content": [{"type": "tool_use", "id": tid, "name": "Bash", "input": {}}]}}
TR = lambda tid, t: {"type": "user", "uuid": f"r{t}", "timestamp": iso(t),
                     "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": tid, "content": "ok"}]}}

def session(name, entries, user=None, edge=None, mtime=None, archived=False, folders=((ACC["A"], ORG),), activity=None):
    """写一个会话：会话文件（可以放进几个 账号/组织 文件夹）+ 会话记录。时间都是秒。"""
    cli = f"{abs(hash(name)) % 10**8:08d}-1111-2222-3333-444444444444"
    sid = f"local_{name}"
    ptr = {"sessionId": sid, "cliSessionId": cli, "title": name, "isArchived": archived,
           "lastActivityAt": (activity or time.time()) * 1000}
    if user is not None: ptr["latestUserFrameAt"] = user * 1000
    if edge is not None: ptr["lastTurnEdgeAt"] = edge * 1000
    for acc, org in folders:
        f = AS/"claude-code-sessions"/acc/org; f.mkdir(parents=True, exist_ok=True)
        (f/f"{sid}.json").write_text(json.dumps(ptr))
    p = PR/"-proj"; p.mkdir(exist_ok=True)
    path = p/f"{cli}.jsonl"
    with open(path, "w") as fh:
        for e in entries: fh.write(json.dumps(e) + "\n")
    if mtime is None and entries:   # 记录文件的修改时间就是最后一条记录写入的时间
        mtime = max(m.parse_iso(e["timestamp"]) for e in entries)
    if mtime is not None: os.utime(path, (mtime, mtime))
    return sid, path

def clear_sessions():
    shutil.rmtree(AS/"claude-code-sessions", ignore_errors=True); shutil.rmtree(PR/"-proj", ignore_errors=True)

NOW = time.time()

# ───── A1. 认出哪些会话这一轮还没结束 ─────
session("mid-turn", [U("改一下", NOW-20), A("好的", NOW-5)], user=NOW-20, edge=NOW-20.02)
session("mid-tool", [U("跑测试", NOW-30), TU("t1", NOW-10)], user=NOW-30, edge=NOW-30.02)
session("ended", [U("hi", NOW-60), A("完成", NOW-40)], user=NOW-60, edge=NOW-39)
session("stale-crash", [U("hi", NOW-3600), A("…", NOW-3590)], user=NOW-3600, edge=NOW-3600, mtime=NOW-3590)
session("no-fields", [U("hi", NOW-10), A("…", NOW-2)])
session("auto-turn", [U("hi", NOW-600), A("…", NOW-500), A("后台任务完成了，我来看看", NOW-2)], user=NOW-600, edge=NOW-30)
session("archived", [U("hi", NOW-10)], user=NOW-10, edge=NOW-10, archived=True)
# 一轮结束后几秒，Stop hook 的输出（元信息）和用量统计还会写进记录：不算还在跑
HOOK = dict(U("hook output", NOW-34), isMeta=True)
session("ended-hook", [U("hi", NOW-60), A("完成", NOW-40), HOOK, {"type": "system", "subtype": "stop_hook_summary", "timestamp": iso(NOW-34)}],
        user=NOW-60, edge=NOW-39.5)
# 旧副本（同步到别的组织文件夹）停在「开始」，最新那份已经结束：按最新那份算
session("stale-copy", [U("hi", NOW-50), A("完成", NOW-30)], user=NOW-50, edge=NOW-50, folders=((ACC["B"], OTHER_ORG),), activity=NOW-50)
session("stale-copy", [U("hi", NOW-50), A("完成", NOW-30)], user=NOW-50, edge=NOW-29, folders=((ACC["A"], ORG),), activity=NOW-29)
r = {x["title"]: x for x in m.running_sessions(cfg)}
ok(set(r) == {"mid-turn", "mid-tool", "auto-turn"}, f"running = unfinished turns with recent writes: {sorted(r)}")
ok(r.get("mid-tool", {}).get("tool") is True and r.get("mid-turn", {}).get("tool") is False, "tool in progress is flagged")

# A2. 工具调用：拿到结果就不算；你新发一条消息，以前没结果的调用也不算
_, p = session("tools", [U("a", NOW-50), TU("x", NOW-40), TR("x", NOW-30)])
ok(m._tool_pending(str(p)) is False, "tool_use with result → not pending")
_, p = session("tools2", [U("a", NOW-50), TU("y", NOW-40), U("[Request interrupted by user]", NOW-30), A("好", NOW-20)])
ok(m._tool_pending(str(p)) is False, "a new prompt clears abandoned tool calls")
_, p = session("tools3", [U("a", NOW-50), TU("z1", NOW-40), TU("z2", NOW-39), TR("z1", NOW-30)])
ok(m._tool_pending(str(p)) is True, "parallel tools: one still running → pending")
clear_sessions()

# ───── A3. 换号前的等待 ─────
m.SWITCH_WAIT = 0.2; m.TOOL_WAIT = 0.2
m.user_idle_seconds = lambda: 7200.0
real_wait_idle = m.wait_idle
def scripted(calm_seq):
    """wait_idle 按顺序返回 calm_seq 里的值，用完就一直返回最后一个；返回 False 时原因是 busy。"""
    seq = list(calm_seq)
    def w(cfg_, quiet=12, max_wait=900, user_idle=0):
        v = seq.pop(0) if len(seq) > 1 else seq[0]
        m.wait_idle.last_reason = "" if v else "busy"
        return v
    w.last_reason = ""
    return w
BUSY = [{"session": "local_x", "cli": "c1", "title": "大重构", "tool": False}]
TOOL = [{"session": "local_y", "cli": "c2", "title": "跑测试", "tool": True}]
seen_busy = []
on_busy = lambda titles, until, tool: seen_busy.append((titles, until is not None, tool))

m.menubar_can_resume = lambda: True
m.wait_idle = scripted([True]); m.running_sessions = lambda c: []
ok(m.wait_before_switch(cfg, on_busy=on_busy) == [], "quiet right away → nothing to resume")

m.wait_idle = scripted([False]); m.running_sessions = lambda c: BUSY; seen_busy.clear()
t0 = time.time(); got = m.wait_before_switch(cfg, on_busy=on_busy)
ok(got == BUSY, f"still busy after the short wait → interrupt and resume: {got}")
ok(seen_busy and seen_busy[0][0] == ["大重构"] and seen_busy[0][1], f"menubar told which task and the deadline: {seen_busy}")

# 模型长时间思考、不写记录：光看写入会以为安静了，要看这一轮有没有结束
m.wait_idle = scripted([True]); m.running_sessions = lambda c: BUSY
ok(m.wait_before_switch(cfg) == BUSY, "no writes but turn unfinished → still counted as busy")

# 工具执行到一半：多等一会儿，等到了就不打断
m.wait_idle = scripted([False, False, True]); runs = iter([TOOL, TOOL, TOOL, []])
m.running_sessions = lambda c: next(runs, []); seen_busy.clear()
ok(m.wait_before_switch(cfg, on_busy=on_busy) == [], "tool finished during the extra wait → no interrupt")
ok(any(t for _, _, t in seen_busy), f"menubar told a tool is running: {seen_busy}")

m.wait_idle = scripted([False]); m.running_sessions = lambda c: TOOL
ok(m.wait_before_switch(cfg) == TOOL, "tool still running after the extra wait → interrupt anyway")

# 没有辅助功能授权（续不上）：不打断，照旧等，等不到就放弃
m.menubar_can_resume = lambda: False
m.wait_idle = scripted([False]); m.running_sessions = lambda c: BUSY
ok(m.wait_before_switch(cfg, max_wait=0.3) is None, "can't resume → never interrupt, give up after max_wait")
m.wait_idle = scripted([False, True]); m.running_sessions = lambda c: []
ok(m.wait_before_switch(cfg, max_wait=5) == [], "can't resume → old behaviour: wait until it stops")
# 但你手动点的换号不能一直等下去：到点照样打断，任务停在那里，切过去后自己发「继续」
m.wait_idle = scripted([False]); m.running_sessions = lambda c: BUSY; seen_busy.clear()
ok(m.wait_before_switch(cfg, max_wait=900, manual=True, on_busy=on_busy) == BUSY and seen_busy[0][1],
   f"can't resume, manual switch → still interrupted on time, with a deadline shown: {seen_busy}")
m.menubar_can_resume = lambda: True
cfg["auto_resume"] = False
m.wait_idle = scripted([False]); m.running_sessions = lambda c: BUSY
ok(m.wait_before_switch(cfg, max_wait=0.3) is None, "auto_resume off → never interrupt")
cfg["auto_resume"] = True
ok(m.wait_before_switch(cfg, interrupt=False, max_wait=0.3) is None, "interrupt=False → never interrupt")

ok(m.wait_before_switch(cfg, interrupt=False, max_wait=0.3, manual=True) is None, "interrupt=False → never, even when manual")

# 点了「立即切换」：不再等，马上返回还在跑的任务，标记用掉就删
def now_clicked(cfg_, quiet=12, max_wait=900, user_idle=0):
    m.wait_idle.last_reason = "now" if m.SWITCH_NOW.exists() else "busy"
    return False
now_clicked.last_reason = ""
m.menubar_can_resume = lambda: False
m.wait_idle = now_clicked; m.running_sessions = lambda c: BUSY; m.SWITCH_NOW.touch()
t0 = time.time(); got = m.wait_before_switch(cfg, max_wait=900)
ok(got == BUSY and time.time() - t0 < 2 and not m.SWITCH_NOW.exists(), f"switch-now ends the wait right away: {got}")
m.menubar_can_resume = lambda: True
m.wait_idle = real_wait_idle; m.SWITCH_NOW.touch()
t0 = time.time(); r = m.wait_idle(cfg, max_wait=30)
ok(r is False and m.wait_idle.last_reason == "now" and time.time() - t0 < 2, "the real idle wait notices switch-now")
m.SWITCH_NOW.unlink()

# 认不出是哪个会话在写：不敢打断
m.wait_idle = scripted([False]); m.running_sessions = lambda c: []
ok(m.wait_before_switch(cfg, max_wait=0.3) is None, "busy but no identifiable session → don't interrupt")

# 自动换号：打断前还要等你没碰键盘鼠标
m.wait_idle = scripted([False]); m.running_sessions = lambda c: BUSY; m.user_idle_seconds = lambda: 1.0
ok(m.wait_before_switch(cfg, user_idle=8, max_wait=0.3) is None and m.wait_idle.last_reason == "user",
   "you are typing → don't restart under you")
m.user_idle_seconds = lambda: 7200.0
m.wait_idle = real_wait_idle

# ───── A4/D. 换号：打断的任务排进续上队列，每一步计时 ─────
m.desktop_pids = lambda: [4242]
for fn in ("save_profile", "restore_profile", "pin_org_for", "backup_desktop"):
    setattr(m, fn, lambda *a, **k: None)
m.sync_sessions = lambda *a, **k: {}
cur = {"name": "A"}
m.current_desktop_profile = lambda c, s: cur["name"]
notes = []
m.notify = lambda msg, title="Cduo", kind="info", target=None: notes.append((title, msg))
m.wait_before_switch = lambda *a, **k: [dict(b) for b in BUSY]
st = m.load_state(); st["last_switch"] = {"at": time.time()}; m.save_state(st)
m.do_switch(cfg, "B", after_turn=True)
items = m.load_resume_q()["items"]
ok([(i["session"], i["kind"]) for i in items] == [("local_x", "busy")], f"interrupted task queued for resume: {items}")
ok(items and items[0]["message"] == m.RESUME_TEXT["busy"], "resume message says the turn was cut for a switch")
ok(any("1 个任务在跑" in msg for _, msg in notes) and any("续上 1 个" in msg for _, msg in notes),
   f"notifications say tasks will be resumed: {notes}")
tm = (m.load_state().get("last_switch") or {}).get("timing") or {}
ok({"wait", "quit", "files", "sync"} <= set(tm), f"timing recorded per step: {tm}")
ok("switch timing:" in (H/"logs"/"cduo.log").read_text(), "timing line in the log")

# 没有辅助功能授权：手动换号照样到点打断，但不排续上队列（发不出去），通知里说清要自己发「继续」
kw = {}
m.wait_before_switch = lambda *a, **k: kw.update(k) or [dict(b) for b in BUSY]
m.menubar_can_resume = lambda: False; notes.clear()
m.RESUME_Q.unlink(missing_ok=True); cur["name"] = "B"
m.do_switch(cfg, "A", after_turn=True)
ok(kw.get("manual") is True, f"a switch from the panel counts as manual: {kw}")
ok(not m.load_resume_q()["items"], "can't resume → nothing queued")
ok(any("「大重构」" in msg and "继续" in msg for _, msg in notes) and not any("自动续上" in msg for _, msg in notes),
   f"notifications name the cut task and say to send 继续: {notes}")
m.menubar_can_resume = lambda: True; cur["name"] = "A"
st = m.load_state(); st["desktop_current"] = "B"; m.save_state(st)      # 回到这一段之前的样子，后面的用例接着用

# 安静时提前换：等不到安静就悄悄放弃，不弹「切换取消」
cur["name"] = "B"; notes.clear()
m.wait_before_switch = lambda *a, **k: None
m.do_switch(cfg, "A", after_turn=True, quiet=True)
ok(cur["name"] == "B" and m.load_state().get("desktop_current") == "B" and not notes, f"quiet switch gives up silently: {notes}")
ok(m.load_state().get("switching") is None, "progress marker cleared after giving up")

# D. 主窗口出现的时间从桌面版自己的日志里读
m.FAKE_DESKTOP = False
m.DESKTOP_LOG = T/"main.log"; m.DESKTOP_LOG.write_text("2026-12-05 10:00:00 [info] old line\n")
pos = m._desktop_log_size()
with open(m.DESKTOP_LOG, "a") as fh:
    fh.write("2026-12-05 10:00:09 [info] [startup-perf] main window shown 8412 ms after launch\n")
ok(m.desktop_window_seconds(pos, timeout=2) == 8.412, "window time parsed from the desktop log")
ok(m.desktop_window_seconds(m._desktop_log_size(), timeout=1) is None, "no new line → None")
m._helper_pids = lambda: []
t0 = time.time(); m._wait_app_flushed(); el = time.time() - t0
ok(el < 1.0, f"flush wait returns once files are stable ({el:.2f}s, used to be a fixed 1s)")

# 退出 Claude：先发 SIGTERM（Claude 不会弹「确定要退出吗」），退不掉才用菜单退出
import signal, types
calls, alive, obey = [], {"up": True}, {"term": True}
m.desktop_pids = lambda: [4242] if alive["up"] else []
_kill, _run = m.os.kill, m.subprocess.run
def fake_kill(pid, sig):
    calls.append(("kill", pid, sig))
    if obey["term"]: alive["up"] = False
def fake_run(argv, **kw):
    calls.append(("run", argv[0]))
    if argv[0] == "osascript": alive["up"] = False
    return types.SimpleNamespace(returncode=0, stdout="", stderr="")
m.os.kill, m.subprocess.run = fake_kill, fake_run
try:
    m.quit_desktop()
    ok(calls == [("kill", 4242, signal.SIGTERM)], f"SIGTERM first, no menu quit and so no confirm dialog: {calls}")
    calls.clear(); alive["up"] = True; obey["term"] = False
    m.quit_desktop(term_wait=0.3)
    ok(calls == [("kill", 4242, signal.SIGTERM), ("run", "osascript")], f"SIGTERM ignored → falls back to menu quit: {calls}")
finally:
    m.os.kill, m.subprocess.run = _kill, _run
m.desktop_pids = lambda: [4242]
m.FAKE_DESKTOP = True

# ───── 菜单栏心跳里带着辅助功能授权状态 ─────
hb = H/".menubar_alive"     # 上面把 menubar_can_resume 换成了假的，这里另载一份没动过的
ld2 =importlib.machinery.SourceFileLoader("cduo2", SRC); m2 = importlib.util.module_from_spec(importlib.util.spec_from_loader("cduo2", ld2)); ld2.exec_module(m2)
for content, want in (("ax=1", True), ("ax=0", False), ("", False)):
    hb.write_text(content)
    ok(m2.menubar_can_resume() is want, f"heartbeat {content!r} → can resume {want}")
hb.write_text("ax=1"); os.utime(hb, (time.time()-300, time.time()-300))
ok(m2.menubar_can_resume() is False, "stale heartbeat → menubar not running")

# ───── B/C. 后台调度 ─────
usage = {}
def fake_fetch(cfg_, a):
    u = dict(usage[a["name"]]); u.setdefault("fetched", time.time()); u.setdefault("ok", True); u.setdefault("no5h", False); u.setdefault("error", None)
    return u
m.fetch_account_usage = fake_fetch
m.desktop_org_hint = lambda: None
switched = []
def spy_switch(c, target, **kw):
    switched.append((target, kw)); cur["name"] = target
m.do_switch = spy_switch
m.interrupted_now = lambda c, s: []
claude_last = {"t": time.time() - 2*3600}
m.last_transcript_write = lambda c: claude_last["t"]
def run(mode="notify", a=None, b=None, idle=7200.0, last=2*3600, **conf):
    switched.clear(); notes.clear(); cur["name"] = "A"
    c = dict(cfg, auto_switch=mode, **conf); m.save_config(c)
    usage.update(A=a, B=b); m.user_idle_seconds = lambda: idle; claude_last["t"] = time.time() - last
    st = m.load_state(); st["desktop_current"] = "A"; st["last_switch"] = {"at": time.time()-3600}; st["switching"] = None
    st["last_notified"] = None; st["notified"] = {}; m.save_state(st)
    m.tick(c)
    return switched[-1] if switched else None

R = lambda util, h=3: {"util": util, "resets_at": time.time() + h*3600}
# B. 撞上额度
s = run("notify", R(100), R(10))
ok(s and s[0] == "B" and s[1]["user_idle"] == m.LIMIT_USER_IDLE and not s[1]["quiet"], f"notify mode: limit → auto switch: {s}")
s = run("notify", R(100), R(10), auto_switch_on_limit=False)
ok(s is None and any("快用完" in t for t, _ in notes), f"toggle off → only the suggestion: {s} {notes}")
ok(run("off", R(100), R(10)) is None, "display-only mode never switches")

# C. 安静时提前换
s = run("notify", R(60), R(20))
ok(s and s[0] == "B" and s[1]["quiet"] and s[1]["user_idle"] == m.QUIET_AWAY, f"A has 40% left, B 80%, you away, Claude idle → quiet switch: {s}")
ok(run("idle", R(60), R(20)) is not None, "also in auto mode")
ok(run("notify", R(60), R(20), idle=60) is None, "you are at the computer → no")
ok(run("notify", R(60), R(20), last=120) is None, "Claude worked 2 min ago → no")
ok(run("notify", R(60), R(60)) is None, "target has only 40% left → no")
ok(run("notify", R(50), R(10)) is None, "current still has 50% → no")
ok(run("notify", R(60), dict(R(20), weekly_util=85)) is None, "target's weekly quota is tight → no")
ok(run("notify", R(60), R(20), quiet_switch=False) is None, "toggle off → no")
ok(run("off", R(60), R(20)) is None, "display-only mode → no")
s = run("notify", R(70), R(55))
ok(s and s[0] == "B", f"target with exactly 45% left qualifies: {s}")

# ───── 设置项 ─────
import io, contextlib
for key in ("auto_switch_on_limit", "quiet_switch"):
    ns = type("NS", (), {})(); ns.key, ns.value = key, "off"
    with contextlib.redirect_stdout(io.StringIO()):
        m.cmd_config(ns, m.load_config())
    ok(m.load_config().get(key) is False, f"cduo config {key} off")

shutil.rmtree(T, ignore_errors=True)
print(f"\n{'全部通过' if not FAILS else f'{len(FAILS)} 项失败'}")
sys.exit(1 if FAILS else 0)
