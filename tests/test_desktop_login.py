"""桌面版登录过期的处理：换号后桌面版又成了别的号就记下来、换号时跳过它；登录时开空白浏览器资料，旧资料自动清掉。
全部用假数据，不碰真实账号、浏览器和桌面版。

运行：python3 tests/test_desktop_login.py
"""
import os, sys, json, time, pathlib, tempfile, io, contextlib, plistlib
import importlib.util, importlib.machinery

SRC = sys.argv[1] if len(sys.argv) > 1 else str(pathlib.Path(__file__).resolve().parent.parent / "cduo")
T = pathlib.Path(tempfile.mkdtemp(prefix="cduo-dl-"))
H = T/"home"; AS = T/"appsupport"; PR = T/"projects"
for d in (H, AS, PR): d.mkdir(parents=True)
for k in ("CLAUDE_CODE_ENTRYPOINT", "__CFBundleIdentifier", "CLAUDE_CODE_ORGANIZATION_UUID"):
    os.environ.pop(k, None)
os.environ.update(CDUO_HOME=str(H), CDUO_APP_SUPPORT=str(AS), CDUO_FAKE_DESKTOP="1", CDUO_DRY_PING="1",
                  CDUO_NO_NOTIFY="1", CDUO_RESUME_CHECK_WAIT="0")
ld = importlib.machinery.SourceFileLoader("cduo", SRC); spec = importlib.util.spec_from_loader("cduo", ld)
m = importlib.util.module_from_spec(spec); ld.exec_module(m)

FAILS = []
def ok(c, msg):
    print(("PASS " if c else "FAIL ") + msg)
    if not c: FAILS.append(msg)

def capture(fn, *a, **k):
    out, exited = io.StringIO(), False
    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
        try:
            fn(*a, **k)
        except SystemExit:
            exited = True
    return exited, out.getvalue()

ORG = "cccccccc-0000-0000-0000-000000000003"
ORG2 = "dddddddd-0000-0000-0000-000000000004"
UUID = {"A": "aaaaaaaa-0000-0000-0000-000000000001", "B": "bbbbbbbb-0000-0000-0000-000000000002",
        "C": "cccccccc-0000-0000-0000-000000000003"}
cfg = json.loads(json.dumps(m.DEFAULT_CONFIG))
cfg["projects_dirs"] = [str(PR)]
cfg["accounts"] = [{"name": n, "label": n, "email": f"{n.lower()}@school.edu", "account_uuid": u, "org_uuid": ORG,
                    "cli_dir": str(m.CLIROOT / n), "owned": True} for n, u in UUID.items()]
# 同一个账号的另一个组织：切过去时组织提示可能还没更新，不能当成没切过去
cfg["accounts"].append({"name": "C2", "label": "C2", "email": "c@school.edu", "account_uuid": UUID["C"],
                        "org_uuid": ORG2, "cli_dir": str(m.CLIROOT / "C2"), "owned": True})
m.save_config(cfg)
for n in ("A", "B", "C", "C2"):
    (H/"desktop"/n).mkdir(parents=True); (H/"desktop"/n/"oauth.json").write_text("{}")
    os.utime(H/"desktop"/n/"oauth.json", (time.time() - 3600, time.time() - 3600))

def U(util, resets_in=3600):
    return {"ok": True, "no5h": False, "util": util, "fetched": time.time(), "error": None,
            "resets_at": time.time() + resets_in}

def desktop_on(uid):
    (AS/"config.json").write_text(json.dumps({"lastKnownAccountUuid": uid}))

sent = []
m.notify = lambda msg, title="Cduo", kind="info", target=None: sent.append((kind, target, msg))
m.desktop_logged_in = lambda: True

# ───── 1. 换号后桌面版又成了别的号：判定目标号的桌面版登录过期 ─────
st = m.load_state()
st["accounts"] = {n: U(20) for n in UUID}
st["last_switch"] = {"at": time.time() - 120, "from": "C", "to": "A"}
desktop_on(UUID["C"])                    # 切到 A，结果 Claude 里是 C（浏览器里的 SSO 把 C 带了进来）
m.check_after_switch(st, True, cfg)
ok("A" in (st.get("desktop_dead") or {}), "切到 A 后桌面版是 C：记下 A 的桌面版登录过期")
ok(sent and sent[-1][0] == "desktop_login" and sent[-1][1] == "A", "发一条点了能重新登录 A 的通知")
ok("退出登录" not in sent[-1][2], "通知里不再让人点「退出登录」（那样解决不了来回跳）")
ok(st.get("post_switch_warned") == st["last_switch"]["at"], "同一次换号只提醒一次")
n0 = len(sent); m.check_after_switch(st, True, cfg)
ok(len(sent) == n0, "再跑一轮不重复提醒")
ok("desktop_dead" in m.TICK_OWNED, "desktop_dead 由 tick 写回")

# 切到同账号的另一个组织：账号 uuid 一致，不算没切过去
st2 = m.load_state()
st2["last_switch"] = {"at": time.time() - 120, "from": "C", "to": "C2"}
desktop_on(UUID["C"])
m.check_after_switch(st2, True, cfg)
ok(not (st2.get("desktop_dead") or {}), "切到同一账号的另一个组织：不误判")

# 切过去确实登上了：不误判
st3 = m.load_state()
st3["last_switch"] = {"at": time.time() - 120, "from": "C", "to": "B"}
desktop_on(UUID["B"])
m.check_after_switch(st3, True, cfg)
ok(not (st3.get("desktop_dead") or {}), "切到 B、桌面版就是 B：不误判")

# 换号刚过去不到一分钟、或者 App 没开：先不判断
st4 = m.load_state()
st4["last_switch"] = {"at": time.time() - 20, "from": "C", "to": "A"}
desktop_on(UUID["C"])
m.check_after_switch(st4, True, cfg)
ok(not (st4.get("desktop_dead") or {}), "换号不到一分钟：先不判断")

# ───── 2. 过期的号：换号、推荐都跳过它；重新登录后恢复 ─────
ok(m.desktop_login_dead("A", st) and not m.can_switch_to("A", st), "A 标记为过期，不能直接切")
ok(m.can_switch_to("B", st), "B 照常可切")
st["desktop_current"] = "C"
st["accounts"]["A"] = U(5, 600); st["accounts"]["B"] = U(30, 3000); st["accounts"]["C"] = U(99)
ok(m.pick_target(cfg, st, exclude="C") == "B", "自动选号跳过过期的 A（A 余量更多、刷新更早也不选）")
m.save_state(st)
ex, out = capture(m.do_switch, cfg, "A")
ok(ex and "login-desktop A" in out, "手动切到过期的 A：提示先重新登录桌面版")
rec = m.recommend(cfg, st)
ok(rec.get("target") != "A" or rec.get("action") == "need_login", "推荐不会让你一键切到过期的 A")
os.utime(H/"desktop"/"A"/"oauth.json", None)         # 重新登录桌面版后快照更新
ok(not m.desktop_login_dead("A", st) and m.can_switch_to("A", st), "重新保存 A 的登录后：自动恢复可切")

# ───── 3. 登录时开一个全新的浏览器资料 ─────
app = T/"Apps"/"ego lite.app"
(app/"Contents").mkdir(parents=True)
with open(app/"Contents"/"Info.plist", "wb") as f:
    plistlib.dump({"CFBundleIdentifier": "com.citrolabs.ego.lite"}, f)
m.default_browser_path = lambda: str(app)
calls = []
real_run = m.subprocess.run
m.subprocess.run = lambda args, **k: (calls.append(args), type("R", (), {"returncode": 0})())[1]
name = m.open_clean_sso_window(cfg["accounts"][0])
m.subprocess.run = real_run
ok(name == "ego lite", "默认浏览器是 ego lite：开空白资料窗口")
a0 = calls[-1] if calls else []
ok(a0[:3] == ["open", "-na", str(app)] and any(x.startswith("--profile-directory=Cduo Login ") for x in a0),
   "用一个新的 Cduo Login 资料目录打开")
ok((H/"sso-login.html").exists() and "a@school.edu" in (H/"sso-login.html").read_text(), "窗口里提示该用哪个邮箱登录")

safari = T/"Apps"/"Safari.app"
(safari/"Contents").mkdir(parents=True)
with open(safari/"Contents"/"Info.plist", "wb") as f:
    plistlib.dump({"CFBundleIdentifier": "com.apple.Safari"}, f)
m.default_browser_path = lambda: str(safari)
ok(m.open_clean_sso_window(cfg["accounts"][0]) is None, "Safari 做不到：返回 None，回到换默认浏览器的提示")

# ───── 4. 旧的临时资料：浏览器没在跑时清掉 ─────
fakehome = T/"fakehome"
dd = fakehome/"Library/Application Support/Citro Labs/ego lite"
for p in ("Default", "Profile 1", "Cduo Login 100", "Cduo Login 200"):
    (dd/p).mkdir(parents=True)
(dd/"Local State").write_text(json.dumps({"browser": {"x": 1}, "profile": {
    "info_cache": {"Default": {"name": "主"}, "Profile 1": {"name": "2"}, "Cduo Login 100": {}, "Cduo Login 200": {}},
    "profiles_order": ["Default", "Profile 1", "Cduo Login 100", "Cduo Login 200"],
    "last_active_profiles": ["Cduo Login 200"], "last_used": "Cduo Login 200"}}))
real_home = m.pathlib.Path.home
m.pathlib.Path.home = classmethod(lambda cls: fakehome)
try:
    os.symlink(f"host-{os.getpid()}", dd/"SingletonLock")      # 浏览器在跑：不动
    m.cleanup_sso_profiles()
    ok((dd/"Cduo Login 100").exists(), "浏览器在跑：不删资料")
    os.unlink(dd/"SingletonLock")
    os.symlink("host-999999", dd/"SingletonLock")               # 留下的锁指向已经退出的进程
    m.cleanup_sso_profiles()
finally:
    m.pathlib.Path.home = real_home
ls = json.loads((dd/"Local State").read_text())
ok(not (dd/"Cduo Login 100").exists() and not (dd/"Cduo Login 200").exists(), "浏览器没在跑：删掉临时资料目录")
ok((dd/"Default").exists() and (dd/"Profile 1").exists(), "自己的资料一个不动")
ok(set(ls["profile"]["info_cache"]) == {"Default", "Profile 1"} and ls["profile"]["profiles_order"] == ["Default", "Profile 1"],
   "Local State 里只去掉临时资料的记录")
ok(ls["profile"]["last_used"] == "Default" and ls["profile"]["last_active_profiles"] == [] and ls["browser"] == {"x": 1},
   "最后使用的资料改回 Default，其他设置原样保留")

print()
print("全部通过" if not FAILS else f"{len(FAILS)} 项失败：" + "；".join(FAILS))
sys.exit(1 if FAILS else 0)
