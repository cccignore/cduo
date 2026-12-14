"""侧边栏会话同步的测试：一个号上归档、取消归档、改名、删除，换到别的号也一样；重复同步不来回改。
全部用假数据，不碰真实的桌面版文件。

运行：python3 tests/test_sync.py
"""
import os, sys, json, pathlib, tempfile, importlib.util, importlib.machinery

SRC = sys.argv[1] if len(sys.argv) > 1 else str(pathlib.Path(__file__).resolve().parent.parent / "cduo")
T = pathlib.Path(tempfile.mkdtemp(prefix="cduo-sync-"))
H = T/"home"; AS = T/"appsupport"
for d in (H, AS): d.mkdir(parents=True)
os.environ.update(CDUO_HOME=str(H), CDUO_APP_SUPPORT=str(AS), CDUO_FAKE_DESKTOP="1", CDUO_DRY_PING="1", CDUO_NO_NOTIFY="1")
ld = importlib.machinery.SourceFileLoader("cduo", SRC); spec = importlib.util.spec_from_loader("cduo", ld)
m = importlib.util.module_from_spec(spec); ld.exec_module(m)
m.ensure_org_folders = lambda *a, **k: 0

FAILS = []
def ok(c, msg):
    print(("PASS " if c else "FAIL ") + msg)
    if not c: FAILS.append(msg)

ORG = "02812373-0000-0000-0000-000000000000"
A, B, C = (m.SESSIONS_ROOT / f"{x * 8}-0000-0000-0000-000000000000" / ORG for x in "abc")
for f in (A, B, C): f.mkdir(parents=True)

def put(folder, uid, **kw):
    d = {"sessionId": f"local_{uid}", "cliSessionId": f"cli-{uid}", "title": "t", "lastActivityAt": 1000, "isArchived": False}
    d.update(kw)
    (folder / f"local_{uid}.json").write_text(json.dumps(d))

def get(folder, uid):
    p = folder / f"local_{uid}.json"
    return json.loads(p.read_text()) if p.exists() else None

def idx(folder):
    p = folder / "archived-sessions.idx"
    return set(json.loads(p.read_text()).get("archived") or []) if p.exists() else set()

# 1. 在 A 上归档（最近活动时间没变）：B、C 也归档，归档索引跟着改
for f in (A, B, C): put(f, "s1")
put(A, "s1", isArchived=True, archiveSetAtMs=5000)
s = m.sync_sessions()
ok(get(B, "s1")["isArchived"] and get(C, "s1")["isArchived"] and get(B, "s1")["archiveSetAtMs"] == 5000,
   f"archived on one account → archived on the others: {s}")
ok("local_s1" in idx(B) and "local_s1" in idx(C), "the archive index follows")

# 2. 之后在 B 上取消归档：取消归档也同步回去
put(B, "s1", isArchived=False, archiveSetAtMs=6000)
m.sync_sessions()
ok(not get(A, "s1")["isArchived"] and not get(C, "s1")["isArchived"] and "local_s1" not in idx(A),
   "unarchived later on another account → unarchived everywhere")

# 3. B 上有新的对话，A 上后来归档了：B 的内容 + A 的归档，两边都对
for f in (A, B, C): put(f, "s2")
put(B, "s2", lastActivityAt=2000, completedTurns=5)
put(A, "s2", isArchived=True, archiveSetAtMs=7000)
m.sync_sessions()
ok(all(get(f, "s2")["isArchived"] and get(f, "s2")["lastActivityAt"] == 2000 and get(f, "s2").get("completedTurns") == 5
       for f in (A, B, C)), "newer content and a newer archive from different accounts are both kept")

# 4. 改名
for f in (A, B, C): put(f, "s3")
put(C, "s3", title="新名字", titleSetAtMs=8000)
m.sync_sessions()
ok(get(A, "s3")["title"] == "新名字" and get(B, "s3")["title"] == "新名字", "renamed on one account → renamed everywhere")

# 5. 在 A 上删掉：A 只剩 deleted_ 标记，B、C 的记录也删掉（先备份），留同样的标记
for f in (B, C): put(f, "s4", isArchived=True)
(A / "deleted_s4").write_text("1797005389342")
for f in (B, C):
    ix = json.loads((f / "archived-sessions.idx").read_text()); ix["archived"].append("local_s4")
    (f / "archived-sessions.idx").write_text(json.dumps(ix))
s = m.sync_sessions()
ok(get(B, "s4") is None and get(C, "s4") is None and s["removed"] == 2, f"deleted on one account → removed from the others: {s}")
ok((B / "deleted_s4").read_text() == "1797005389342" and "local_s4" not in idx(B), "a delete marker is left and the index cleaned")
ok(any(p.name == "local_s4.json" for p in m.BACKUP.rglob("local_s4.json")), "the removed record is backed up first")

# 6. 少了的照样补上，带着最新的归档状态
put(A, "s5", isArchived=True, archiveSetAtMs=9000)
put(B, "s5")
m.sync_sessions()
ok(get(C, "s5") and get(C, "s5")["isArchived"], "a missing record is copied with the latest archive state")

# 7. 每个号自己的设置不被覆盖，重复同步什么都不改（不会来回写）
put(A, "s6", remoteMcpServersConfig={"x": 1}); put(B, "s6", remoteMcpServersConfig={"y": 2}); put(C, "s6")
m.sync_sessions()
s = m.sync_sessions()
ok(s["copied"] == 0 and s["updated"] == 0 and s["removed"] == 0, f"a second sync changes nothing: {s}")
ok(get(A, "s6")["remoteMcpServersConfig"] == {"x": 1} and get(B, "s6")["remoteMcpServersConfig"] == {"y": 2}
   and "remoteMcpServersConfig" not in get(C, "s6"), "per-account settings stay per account")

# 8. App 开着时（missing_only）只补缺，不改已有的记录
for f in (A, B): put(f, "s7")
put(A, "s7", isArchived=True, archiveSetAtMs=9500)
(B / "deleted_s8").write_text("1"); put(A, "s8")
s = m.sync_sessions(missing_only=True)
ok(get(C, "s7") and get(C, "s7")["isArchived"] and not get(B, "s7")["isArchived"] and get(A, "s8"),
   f"while the app runs: only missing records are added, nothing else touched: {s}")

print()
if FAILS:
    print(f"{len(FAILS)} 项失败")
    sys.exit(1)
print("全部通过")
