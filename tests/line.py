"""Who waits for a test VM, with the real service, tools and launcher and stand-in VMs.

    python3 -IB tests/line.py SOURCE [--case NAME]

It runs in Windows, or in WSL with the launcher for Linux as well.
"""
import argparse
import concurrent.futures
import json
from pathlib import Path
import shutil
import subprocess
import sys
import time

sys.path.insert(0, str(Path(__file__).parent))
import lab  # noqa: E402


def soon(test, seconds=15):
    """Wait for an event and say how long it took."""
    begun = time.monotonic()
    while not test():
        assert time.monotonic() - begun < seconds, "It did not happen."
        time.sleep(0.02)
    return time.monotonic() - begun


def done(process):
    out, err = process.communicate(timeout=120)
    assert not err, err
    return json.loads(out)


def refused(reply, place):
    assert (reply["ok"], reply["code"]) == (False, "busy"), reply
    assert reply["result"]["place"] == place, reply


def jump(new, at):
    """B waits with cvm. C begins as A releases. B goes first."""
    service = lab.Service(new, at)
    a, b, c, tools = lab.Command(service), lab.Command(service), lab.session(), lab.Tools(service)
    assert a("acquire", "-VM", "VM1")["ok"]
    assert b("acquire", "-VM", "VM1")["code"] == "busy"
    assert a("release", "-VM", "VM1")["ok"]
    said, _ = tools("begin", c, vm="VM1")
    assert service.holder() != c, "C took the VM, although B waited."
    assert said.startswith("in_line: Another Codex session has waited for VM1 since ") and "number 2 in line" in said, said
    assert b("acquire", "-VM", "VM1")["ok"] and service.holder() == b.owner
    assert b("release", "-VM", "VM1")["ok"]
    said, failed = tools("wait", c, vm="VM1")
    assert said.startswith("VM1 is ready and clean.") and not failed and service.holder() == c, said
    assert tools("end", c, vm="VM1")[0] == "VM1 is off and free."
    return service, tools


def reverse(new, at):
    """The tools wait, and cvm comes as the run ends. The VM is reset for its new owner."""
    service = lab.Service(new, at)
    a, b, c, tools = lab.session(), lab.session(), lab.Command(service), lab.Tools(service)
    assert tools("begin", a, vm="VM1")[0].startswith("VM1 is ready and clean.")
    begun = time.monotonic()
    said, failed = tools("begin", b, vm="VM1")
    assert said.startswith("in_line: VM1 is in use by another Codex session since ") and "number 1 in line" in said and not failed, said
    assert time.monotonic() - begun < 10, "The place is said at once."
    assert tools("begin", b, vm="VM1")[0].startswith("in_line: "), "To begin again is to wait."
    assert tools("vms", b)[0].startswith("VM1: in use by another Codex session. 1 session waits for it, and you are number 1."), "vms says who waits"
    # Another VM can be used meanwhile, also without its name.
    assert tools("begin", b, vm="VM2")[0].startswith("VM2 is ready and clean.")
    assert not tools("see", b)[1], "see means the VM that the session has."
    assert tools("end", b, vm="VM2")[0] == "VM2 is off and free."
    restored = int(service.say("VM1 restored"))
    waiting, ending = tools.begin("wait", b, vm="VM1"), tools.begin("end", a, vm="VM1")
    first = [c("acquire", "-VM", "VM1")["code"] for _ in range(3)]
    assert "ok" not in first, first
    assert tools.text(ending)[0] == "VM1 is off and free."
    assert tools.text(waiting)[0].startswith("VM1 is ready and clean.")
    assert service.holder() == b and int(service.say("VM1 restored")) == restored + 1
    assert service.waiting() == [c.owner]
    assert tools("end", b, vm="VM1")[0] == "VM1 is off and free."
    assert c("acquire", "-VM", "VM1")["ok"]
    return service, tools


def race(new, at):
    """Sixteen sessions want one VM at once. Each gets it once, alone and in its turn."""
    service = lab.Service(new, at, ["VM1"])
    a = lab.Command(service)
    assert a("acquire")["ok"]
    sessions = [lab.Command(service) for _ in range(16)]
    running = {one.owner: one.start("acquire", "-Wait", "110") for one in sessions}
    soon(lambda: len(service.waiting()) == 16)
    order = service.waiting()
    assert a("release")["ok"]
    got = []
    for owner in order:
        reply = done(running[owner])
        assert reply["ok"] and reply["result"]["mine"] and service.holder() == owner, (owner, reply)
        assert all(process.poll() is None for other, process in running.items() if other not in got and other != owner), "Nobody else got an answer."
        got.append(owner)
        assert next(one for one in sessions if one.owner == owner)("release")["ok"]
    assert service.waiting() == [] and service.holder("VM1") == ""
    # Nobody waits now. All ask at the same moment, and exactly one gets it.
    asked = [one.start("acquire") for one in sessions]
    won = [done(process)["ok"] for process in asked]
    assert sum(won) == 1 and service.holder() == sessions[won.index(True)].owner, won
    assert len(service.waiting()) == 15
    return (service,)


def lost(new, at):
    """An answer that never arrives costs neither the VM nor the place."""
    service = lab.Service(new, at)
    a, b, c = (lab.Command(service) for _ in range(3))
    service.drop("acquire", a.owner)
    soon(lambda: service.holder() == a.owner)
    assert a("acquire", "-VM", "VM1")["code"] == "already_reserved"
    assert a("acquire", "-VM", "VM1", "-Wait", "5")["result"]["mine"], "Waiting for the own VM succeeds."
    service.drop("acquire", b.owner)
    soon(lambda: service.waiting() == [b.owner])
    refused(c("acquire", "-VM", "VM1"), 2)
    refused(b("acquire", "-VM", "VM1"), 1)
    service.drop("release", a.owner)
    soon(lambda: service.holder() == "")
    assert a("release", "-VM", "VM1")["code"] == "not_reserved"
    refused(c("acquire", "-VM", "VM1"), 2)
    assert b("acquire", "-VM", "VM1")["ok"]
    return (service,)


def gone(new, at):
    """A client that ends while it waits blocks the line for half a minute, not for five."""
    service = lab.Service(new, at)
    a, b, c = (lab.Command(service) for _ in range(3))
    assert a("acquire", "-VM", "VM1")["ok"]
    service.drop("wait", b.owner, size=20000, wait=1000)
    soon(lambda: service.waiting() == [b.owner])
    waits = c.start("acquire", "-VM", "VM1", "-Wait", "60")
    soon(lambda: service.waiting() == [b.owner, c.owner])
    time.sleep(2.5)
    assert a("release", "-VM", "VM1")["ok"]
    time.sleep(1.5)
    assert service.holder() == "" and waits.poll() is None, "Its place stays for a moment, so that it can ask again."
    service.ahead(31)
    assert done(waits)["ok"] and service.holder() == c.owner
    return (service,)


def renew(new, at):
    """Asking keeps a place. Looking does not. Five minutes without a question end it."""
    service = lab.Service(new, at)
    a, b, c, d = (lab.Command(service) for _ in range(4))
    assert a("acquire", "-VM", "VM1")["ok"]
    refused(b("acquire", "-VM", "VM1"), 1)
    refused(c("acquire", "-VM", "VM1"), 2)
    service.ahead(200)
    refused(b("acquire", "-VM", "VM1"), 1)
    kept = {file.name: (file.stat().st_mtime_ns, file.read_bytes()) for file in service.room().iterdir() if file.is_file()}
    assert [one["place"] for one in c("waiting")["result"]["waiting"]] == [1, 2]
    assert [(one["place"], one["mine"]) for one in c("status", "-VM", "VM1")["result"]["waiting"]] == [(1, False), (2, True)]
    assert len(c("list")["result"]["machines"][0]["waiting"]) == 2
    assert kept == {file.name: (file.stat().st_mtime_ns, file.read_bytes()) for file in service.room().iterdir() if file.is_file()}, "Looking writes nothing."
    service.ahead(150)
    assert service.waiting() == [b.owner], "Only b asked again."
    refused(d("acquire", "-VM", "VM1"), 2)
    refused(c("acquire", "-VM", "VM1"), 3)
    service.ahead(301)
    assert service.waiting() == [] and a("release", "-VM", "VM1")["ok"] and c("acquire", "-VM", "VM1")["ok"], "Nobody who is gone stands in the way."
    return (service,)


def cancel(new, at):
    """Giving up a place ends the wait and lets the next one go on, for cvm and the tools."""
    service = lab.Service(new, at)
    a, b, c, d, tools = lab.Command(service), lab.Command(service), lab.Command(service), lab.session(), lab.Tools(service)
    assert a("acquire", "-VM", "VM1")["ok"]
    first = b.start("acquire", "-VM", "VM1", "-Wait", "60")
    soon(lambda: service.waiting() == [b.owner])
    assert tools("begin", d, vm="VM1")[0].startswith("in_line: ")
    second = c.start("acquire", "-VM", "VM1", "-Wait", "60")
    soon(lambda: service.waiting() == [b.owner, d, c.owner])
    reply = b("release", "-VM", "VM1")
    assert reply["ok"] and reply["result"]["gaveUpPlace"] and done(first)["code"] == "left_line"
    assert service.holder() == a.owner, "The run of the other session goes on."
    assert tools("end", d, vm="VM1") == ("VM1: You gave up your place in line. Nothing is reserved.", False)
    assert tools("wait", d, vm="VM1")[0].startswith("Nothing is running.")
    assert service.waiting() == [c.owner]
    assert a("release", "-VM", "VM1")["ok"] and done(second)["ok"] and service.holder() == c.owner
    # An agent that ends its tools leaves the line, and nobody waits for it.
    assert tools("begin", d, vm="VM1")[0].startswith("in_line: ")
    tools.close()
    assert service.waiting() == []
    return (service,)


def forgotten(new, at):
    """An agent that no longer asks about its begin loses the place after five minutes."""
    service = lab.Service(new, at)
    a, b, tools = lab.Command(service), lab.session(), lab.Tools(service)
    assert a("acquire", "-VM", "VM1")["ok"]
    assert tools("begin", b, vm="VM1")[0].startswith("in_line: ")
    service.ahead(200)
    assert tools("wait", b, vm="VM1", seconds=2)[0].startswith("in_line: ")
    service.ahead(200)
    assert service.waiting() == [b] and tools("wait", b, vm="VM1", seconds=2)[0].startswith("in_line: "), "The agent asked in time."
    service.ahead(301)
    soon(lambda: service.waiting() == [], 30)
    said, failed = tools("wait", b, vm="VM1")
    assert failed and said.startswith("left_line: Nobody asked for VM1 for 5 minutes"), said
    assert a("release", "-VM", "VM1")["ok"] and service.holder() == ""
    return service, tools


def restart(new, at):
    """The service is killed. The run, the order and the waiting clients survive."""
    service = lab.Service(new, at)
    a, b, c, d = (lab.Command(service) for _ in range(4))
    assert a("acquire", "-VM", "VM1")["ok"]
    waits = b.start("acquire", "-VM", "VM1", "-Wait", "90")
    soon(lambda: service.waiting() == [b.owner])
    refused(c("acquire", "-VM", "VM1"), 2)
    refused(d("acquire", "-VM", "VM1"), 3)
    service.kill()
    time.sleep(0.5)
    service.start()
    assert service.holder() == a.owner and service.waiting() == [b.owner, c.owner, d.owner]
    refused(c("acquire", "-VM", "VM1"), 2)
    assert a("release", "-VM", "VM1")["ok"]
    assert done(waits)["ok"] and service.holder() == b.owner
    assert b("release", "-VM", "VM1")["ok"] and c("acquire", "-VM", "VM1")["ok"]
    # A damaged list loses its damaged line only.
    service.stop()
    file = service.room() / "line.txt"
    assert file.read_text().split("|")[0] == d.owner
    file.write_bytes(b"damaged\n|||\n" + file.read_bytes() + file.read_bytes() + (lab.session() + "|Codex|x\n").encode())
    service.start()
    assert service.waiting() == [d.owner]
    # Without a place for the list the line still works.
    file.unlink()
    file.mkdir()
    refused(d("acquire", "-VM", "VM1"), 1)
    refused(b("acquire", "-VM", "VM1"), 2)
    assert c("release", "-VM", "VM1")["ok"] and d("acquire", "-VM", "VM1")["ok"]
    return (service,)


def stops(new, at):
    """Windows cannot stop the service while a session has a VM. The test and the line go on."""
    service = lab.Service(new, at)
    a, b = lab.Command(service), lab.Command(service)
    assert a("acquire", "-VM", "VM1")["ok"]
    waits = b.start("acquire", "-VM", "VM1", "-Wait", "60")
    soon(lambda: service.waiting() == [b.owner])
    assert service.say("stop") == "refused"
    assert service.holder() == a.owner and a("status", "-VM", "VM1")["ok"]
    assert a("release", "-VM", "VM1")["ok"] and done(waits)["ok"]
    assert service.say("stop") == "refused"
    assert b("release", "-VM", "VM1")["ok"] and service.say("stop") == "stopped"
    return (service,)


def two(new, at):
    """A VM that is slow does not hold up the other one or its line."""
    service = lab.Service(new, at)
    a, b, c, d = (lab.Command(service) for _ in range(4))
    assert a("acquire", "-VM", "VM1")["ok"] and b("acquire", "-VM", "VM2")["ok"] and a("restore", "-VM", "VM1", "-Discard")["ok"]
    service.say("VM1 slow 12000")
    slow = a.start("start", "-VM", "VM1")
    begun = time.monotonic()
    waits = c.start("acquire", "-VM", "VM2", "-Wait", "30")
    soon(lambda: service.waiting("VM2") == [c.owner])
    refused(d("acquire", "-VM", "VM1"), 1)
    assert a("status", "-VM", "VM1")["ok"] and b("release", "-VM", "VM2")["ok"] and done(waits)["ok"]
    assert slow.poll() is None, f"The other VM needed {time.monotonic() - begun:.1f} seconds, as long as the slow one."
    assert service.holder("VM2") == c.owner and done(slow)["ok"]
    # Both come free together, and both lines move.
    waits = [lab.Command(service), lab.Command(service)]
    assert a("stop", "-VM", "VM1", "-Discard")["ok"] and d("release", "-VM", "VM1")["ok"]
    running = [one.start("acquire", "-VM", vm, "-Wait", "30") for one, vm in zip(waits, ("VM1", "VM2"))]
    soon(lambda: service.waiting("VM1") + service.waiting("VM2") == [one.owner for one in waits])
    ending = a.start("release", "-VM", "VM1"), c.start("release", "-VM", "VM2")
    assert all(done(one)["ok"] for one in (*running, *ending))
    assert [service.holder("VM1"), service.holder("VM2")] == [one.owner for one in waits]
    return (service,)


def outside(new, at):
    """The user frees a VM, uses one, or its clean state is missing."""
    service = lab.Service(new, at)
    a, b, c, d = (lab.Command(service) for _ in range(4))
    assert a("acquire", "-VM", "VM1")["ok"]
    waits = b.start("acquire", "-VM", "VM1", "-Wait", "60")
    soon(lambda: service.waiting() == [b.owner])
    # Free the test VM works in its own program.
    file = service.room() / "binding.json"
    record = json.loads(file.read_text("utf-8-sig"))
    record["Lease"] = None
    file.write_text(json.dumps(record))
    assert done(waits)["ok"] and service.holder() == b.owner
    # The user works in the VM. Nobody gets it, and the line stays.
    refused(c("acquire", "-VM", "VM1"), 1)
    refused(d("acquire", "-VM", "VM1"), 2)
    assert b("release", "-VM", "VM1")["ok"]
    service.say("VM1 state Running")
    assert c("acquire", "-VM", "VM1")["code"] == "vm_in_use" and service.waiting() == [c.owner, d.owner]
    service.say("VM1 state Off")
    # What only the user can repair holds up nobody else.
    service.say("VM1 point Other")
    reply = c("acquire", "-VM", "VM1")
    assert not reply["ok"] and reply["code"] != "busy" and service.waiting() == [d.owner], reply
    service.say("VM1 point " + new.point)
    assert d("acquire", "-VM", "VM1")["ok"]
    return (service,)


def crowd(new, at):
    """More sessions wait than the service can hold. It still answers everybody."""
    service = lab.Service(new, at, ["VM1", "VM2"])
    a = lab.Command(service)
    assert a("acquire", "-VM", "VM1")["ok"]
    sessions = [lab.Command(service) for _ in range(24)]
    running = {one.owner: one.start("acquire", "-VM", "VM1", "-Wait", "100") for one in sessions}
    soon(lambda: len(service.waiting()) == 24, 30)
    begun = time.monotonic()
    b = lab.Command(service)
    assert b("acquire", "-VM", "VM2")["ok"] and b("release", "-VM", "VM2")["ok"]
    assert time.monotonic() - begun < 10
    order = service.waiting()
    assert a("release", "-VM", "VM1")["ok"]
    assert done(running[order[0]])["ok"] and service.holder() == order[0]
    # Some of them pause between two questions just now. All give up at once, and it counts for them too.
    left = [one for one in sessions if one.owner != order[0]]
    for process in [one.start("release", "-VM", "VM1") for one in left]:
        assert done(process)["result"]["gaveUpPlace"]
    for one in left:
        reply = done(running[one.owner])
        assert reply["code"] == "left_line", reply
    assert service.waiting() == [] and service.holder() == order[0]
    return (service,)


def words(new, at):
    """Which requests are refused, and what an unnamed VM means."""
    service = lab.Service(new, at)
    a, b = lab.Command(service), lab.Command(service)
    for given in (("acquire", "-Wait", "0"), ("acquire", "-Wait", "601"), ("acquire", "-Wait", "x"), ("status", "-Wait", "5"), ("wait",), ("waiting", "-VM", "VM1")):
        reply = a(*given) if given[0] != "waiting" else json.loads(subprocess.run([new.program, *given], capture_output=True, text=True, env=service.environment()).stdout)
        assert reply["code"] == "invalid_command", (given, reply)
    assert a("acquire", "-Wait", "5")["code"] == "choose_vm"
    assert a("acquire", "-VM", "VM1")["ok"]
    refused(b("acquire", "-VM", "VM1", "-Wait", "2"), 1)
    refused(b("acquire"), 1)
    assert b("release")["result"]["gaveUpPlace"], "Without a name it is the VM for which the session waits."
    assert b("release", "-VM", "VM1")["code"] == "busy", "Nobody releases the VM of another session."
    if lab.NATIVE:
        return (service,)
    # The names of the sessions come from Linux.
    (service.home / "user/.codex").mkdir(parents=True)
    (service.home / "user/.codex/session_index.jsonl").write_text(json.dumps({"id": a.owner, "thread_name": "Library"}) + "\n")
    told = b("waiting", HOME=str(service.home / "user"))["result"]
    assert told["using"] == [{"vm": "VM1", "agent": "Codex", "session": a.owner, "since": told["using"][0]["since"], "mine": False, "name": "Library"}] and told["waiting"] == [], told
    return (service,)


def anyone(new, at):
    """A begin without a name takes a free VM, and waits for the first one that comes free."""
    service = lab.Service(new, at, ["VM1", "VM2", "VM3"])
    a, b, c, d, tools = lab.session(), lab.session(), lab.session(), lab.session(), lab.Tools(service)
    service.say("VM3 state Running")
    both = [tools.begin("begin", one) for one in (a, b)]
    assert all(tools.text(one)[0].split(" ", 1)[1].startswith("is ready and clean.") for one in both)
    assert sorted((service.holder("VM1"), service.holder("VM2"))) == sorted((a, b)), "Each got its own VM."
    said, failed = tools("begin", c)
    assert said.startswith("in_line: VM") and "number 1 in line" in said and not failed, said
    line = next(name for name in ("VM1", "VM2") if service.waiting(name) == [c])
    other = "VM2" if line == "VM1" else "VM1"
    assert tools("begin", d)[0].startswith("in_line: " + other), "The next one waits where nobody waits yet."
    assert tools("end", d)[0] == other + ": You gave up your place in line. Nothing is reserved."
    # The user is still working in the third one.
    assert service.holder("VM3") == ""
    holds = a if service.holder(other) == a else b
    assert tools("end", holds)[0] == other + " is off and free."
    assert tools("wait", c)[0].startswith(other + " is ready and clean."), "The VM that came free first."
    assert service.holder(other) == c and service.waiting(line) == [] and service.waiting(other) == []
    assert tools("begin", c)[0].startswith(other + " is ready. This continues your run"), "It is the same run."
    for one in (c, b if holds == a else a):
        tools("end", one)
    service.say("VM3 state Off")
    # No VM has a clean state with Linux.
    said, failed = tools("begin", a, linux=True)
    assert failed and said.startswith("wsl_not_paired: ") and "Nothing was reserved" in said, said
    # A lease without a name of its agent and a PC without a free VM say the same as ever.
    assert lab.Command(service)("acquire")["code"] == "choose_vm", "A command names its VM."
    return service, tools


def consent(new, at):
    """The user's own work in a VM ends only in the VM to which they agreed, and only once."""
    service = lab.Service(new, at, ["VM1", "VM2"])
    a, b, c, tools = lab.session(), lab.Command(service), lab.Command(service), lab.Tools(service)
    for name in ("VM1", "VM2"):
        service.say(name + " state Running")
    said, failed = tools("begin", a)
    assert failed and said.startswith("vm_in_use: No VM is free. On without a session: VM1, VM2. "), said
    said, failed = tools("begin", a, takeOver=True)
    assert failed and said.startswith("choose_vm: takeOver ends the work in one VM"), said
    assert [service.say(name + " is") for name in ("VM1", "VM2")] == ["Running"] * 2 and service.waiting("VM1") + service.waiting("VM2") == []
    said, failed = tools("begin", a, vm="VM2")
    assert failed and said.startswith("vm_in_use: VM2 is on, but no session reserved it."), said
    assert service.waiting("VM2") == []
    assert tools("begin", a, vm="VM2", takeOver=True)[0].startswith("VM2 is ready and clean.")
    assert service.say("VM1 is") == "Running" and service.say("VM1 restored") == "0", "The other VM stays as it was."
    assert tools("end", a)[0] == "VM2 is off and free."
    # It had another run first. What the user does there afterwards is new work.
    # The second time the service starts again meanwhile, so everybody has to ask anew.
    for again in (False, True):
        service.say("VM1 state Off")
        got = b("acquire", "-VM", "VM1")
        assert got["ok"], got
        waits = c.start("acquire", "-VM", "VM1", "-Discard", "-Wait", "60")
        soon(lambda: service.waiting() == [c.owner])
        assert tools("begin", a, vm="VM1", takeOver=True)[0].startswith("in_line: ")
        if again:
            service.kill()
            machines = service.home / "machines.txt"
            machines.write_text(machines.read_text().replace("|Off", "|Running", 1))
        take(service, "VM1", not again)
        if again:
            service.start()
        got = done(waits)
        assert got["code"] == "vm_in_use" and c("release", "-VM", "VM1")["ok"], (again, got)
        said, failed = tools("wait", a, vm="VM1")
        assert failed and said.startswith("vm_in_use: VM1 is on"), said
        assert service.say("VM1 is") == "Running" and service.say("VM1 restored") == "0"
        assert service.waiting() == [], "Nobody waits behind a session that was refused."
    return service, tools


def take(service, name, runs=True):
    """The user frees the VM in the window and works in it at once."""
    if runs:
        service.say(name + " state Running")
    file = service.room(name) / "binding.json"
    record = json.loads(file.read_text("utf-8-sig"))
    record["Lease"] = None
    file.write_text(json.dumps(record))


def fits(new, at):
    """A begin without a name passes a VM that the user has switched on, and one that would take the memory which the PC keeps."""
    service = lab.Service(new, at, ["VM1", "VM2", "VM3"])
    a, b, c, tools = lab.Command(service), lab.session(), lab.Command(service), lab.Tools(service)
    # The PC has 32 GB free. One that needs all of it would leave nothing for Windows, so that is too large as well.
    service.say("VM3 memory 32")
    assert a("acquire", "-VM", "VM1")["ok"] and a("acquire", "-VM", "VM2")["ok"]
    said = tools("begin", b)[0]
    assert said.startswith("in_line: ") and service.holder("VM3") == "", said
    line = next(name for name in ("VM1", "VM2") if service.waiting(name) == [b])
    other = "VM2" if line == "VM1" else "VM1"
    # The user comes first there, so it waits for the other one.
    take(service, line)
    soon(lambda: service.waiting(other) == [b])
    assert service.waiting(line) == [] and tools("wait", b, seconds=1)[0].startswith("in_line: ")
    assert c("acquire", "-VM", line)["code"] == "vm_in_use"
    said = tools("vms", b)[0]
    assert f"{line}: on, but no session uses it." in said and "1 session waits for it" in said.split(line + ":")[1].split("\n")[0], said
    assert c("release", "-VM", line)["ok"] and a("release", "-VM", other)["ok"]
    assert tools("wait", b)[0].startswith(other + " is ready and clean.") and service.say(line + " is") == "Running"
    tools("end", b)
    # When nothing else is left it tries the large one. Hyper-V can free more memory than the PC shows.
    take(service, other)
    service.say("VM3 memory 64")
    said, failed = tools("begin", b)
    assert failed and said.startswith("not_enough_memory: The PC has 32 GB of free memory, and this VM needs 64 GB to start.") and said.endswith(" Nothing is reserved."), said
    assert service.holder("VM3") == "" and service.waiting("VM3") == []
    service.say("VM3 memory 8")
    assert tools("begin", b)[0].startswith("VM3 is ready and clean.")
    tools("end", b)
    # A session can have two runs. The one without a name takes no VM from the other.
    service.say("VM1 state Off")
    service.say("VM2 state Off")
    got = [a("acquire", "-VM", name) for name in ("VM1", "VM2", "VM3")]
    assert all(one["ok"] for one in got), got
    line = tools("begin", b)[0].split("in_line: ")[1].split(" is in use")[0]
    other = next(name for name in ("VM1", "VM2", "VM3") if name != line)
    assert tools("begin", b, vm=other)[0].startswith("in_line: " + other)
    service.say(other + " slow 6000")
    assert a("release", "-VM", other)["ok"]
    assert tools("wait", b, vm=other)[0].startswith(other + " is ready and clean.")
    assert service.waiting(line) == [b] and service.say(other + " restored") in ("1", "2")
    assert a("release", "-VM", line)["ok"] and tools("wait", b, vm=line)[0].startswith(line + " is ready and clean.")
    for name in (line, other):
        assert tools("end", b, vm=name)[0] == name + " is off and free."
    return service, tools


def hangs(new, at):
    """Windows in the VM does not answer. The agent hears that in time and gets the answer later."""
    service = lab.Service(new, at, ["VM1"])
    a, tools = lab.session(), lab.Tools(service, CVM_LAB_PATIENCE="2000")
    while not tools("begin", a)[0].startswith("VM1 is ready"):
        pass
    service.say("VM1 hangs 6000")
    begun = time.monotonic()
    said, failed = tools("see", a)
    assert said.startswith("still_running: VM1: see has worked for 2 seconds. Now: Windows in the test VM has not answered yet.") or said.startswith("still_running: see has worked for 2 seconds."), said
    assert not failed and time.monotonic() - begun < 5
    said, failed = tools("click", a, x=5, y=5)
    assert failed and said.startswith("still_running: ") and "see is still running" in said, said
    said, failed = tools("wait", a)
    assert not failed and "1280" in said, said
    assert not tools("see", a)[1] and tools("end", a)[0] == "VM1 is off and free."
    return service, tools


def strangers(new, at):
    """Any agent works: with the name that it gives, and with a session of its own."""
    service = lab.Service(new, at, ["VM1"])
    names = [({"name": "codex-mcp-client"}, "Codex"), ({"name": "claude-code", "title": "Claude Code"}, "Claude Code"), ({"name": "claude-code"}, "Claude Code"),
             ({"name": "my_helper"}, "My Helper"), ({"name": "GitHub Copilot", "version": "1"}, "GitHub Copilot"), ({"name": "  |\n"}, ""), ({}, ""), ({"name": 7}, "")]
    many = [(lab.Tools(service, client=client or {"x": 1}, CVM_LAB_NONE="1"), name) for client, name in names]
    for tools, name in many:
        assert tools("begin", "")[0].startswith("VM1 is ready and clean."), name
        used = lab.Command(service)("waiting")["result"]["using"][0]
        assert used["agent"] == name and len(used["session"]) == 36, used
        other = next(one for one, _ in many if one is not tools)
        said = other("end", "")[0]
        assert said.startswith("This session does not hold VM1"), "Each process is its own session."
        said = other("begin", "")[0]
        assert said.startswith("in_line: VM1 is in use by another " + (name + " session" if name else "session") + " since"), said
        other("end", "")
        assert tools("end", "")[0] == "VM1 is off and free."
    # A session that the user names counts in both ways.
    mine = lab.session()
    tools = lab.Tools(service, client={"name": "helper"}, CVM_OWNER=mine)
    tools("begin", "")
    assert service.holder("VM1") == mine and lab.Command(service, owner=mine, agent="CVM_OWNER")("status")["result"]["mine"]
    tools("end", "")
    return (service, *(one for one, _ in many), tools)


def native(new, at):
    """An agent in Windows starts the tools itself. It waits in the same line and names files as Windows does."""
    service = lab.Service(new, at, ["VM1"])
    linux, tools = lab.Tools(service), lab.Tools(service, client={"name": "helper"}, alone=True, CVM_LAB_NONE="1")
    a = lab.session()
    assert linux("begin", a)[0].startswith("VM1 is ready and clean.")
    assert tools("begin", "")[0].startswith("in_line: VM1 is in use by another Codex session since ")
    linux("end", a)
    assert tools("wait", "")[0].startswith("VM1 is ready and clean.")
    used = lab.Command(service)("waiting")["result"]["using"][0]
    assert used["agent"] == "Helper" and len(used["session"]) == 36, used
    file = service.home / "a file.txt"
    file.write_text("Something.")
    # The stand-in VM keeps no file. So its answer shows that the tools found this one and offered it.
    said, failed = tools("send", "", path=lab.windows(file), name="file.txt")
    assert failed and said.startswith("transfer_mismatch: "), said
    said, failed = tools("send", "", path=lab.windows(file) + "x", name="file.txt")
    assert failed and not said.startswith("transfer_mismatch: "), said
    said, failed = tools("send", "", path="/srv/a file.txt")
    assert failed and said.startswith("invalid_request: Give the full path on this computer."), said
    assert tools("end", "")[0] == "VM1 is off and free."
    # Codex and Claude Code say there too which session is at work.
    for key, name in (("CODEX_THREAD_ID", "Codex"), ("CLAUDE_CODE_SESSION_ID", "Claude Code")):
        cvm = lab.Command(service, agent=key, alone=True)
        assert cvm("acquire")["ok"]
        used = lab.Command(service)("waiting")["result"]["using"][0]
        assert (used["agent"], used["session"]) == (name, cvm.owner) and cvm("release")["ok"], used
    return service, linux, tools


def starting(new, at):
    """Windows starts or restarts. begin waits until it is ready, and asks a refused password seldom."""
    service = lab.Service(new, at, ["VM1"])
    a, tools = lab.session(), lab.Tools(service)
    for code in ("heartbeat_unavailable", "helper_unavailable", "step_uncertain", "guest_probe_failed", "desktop_unavailable", "locked"):
        service.say(f"VM1 refuse {code} 3")
        assert tools("begin", a)[0].startswith("VM1 is ready"), code
        assert service.say("VM1 refusals") == "0"
    service.say("VM1 refuse direct_unavailable 4")
    assert tools("begin", a)[0].startswith("VM1 is ready")
    service.say("VM1 refuse direct_unavailable 9")
    said, failed = tools("begin", a)
    assert failed and said.startswith("direct_unavailable: ") and service.say("VM1 refusals") == "4", "Ten wrong passwords lock the account."
    service.say("VM1 refuse other_fault 9")
    said, failed = tools("begin", a)
    assert failed and service.say("VM1 refusals") == "8", "What waiting cannot change is said at once."
    # The PC saves the VM when it shuts down.
    service.say("VM1 refuse none 0")
    service.say("VM1 state Saved")
    assert tools("begin", a)[0].startswith("VM1 is ready. This continues your run")
    service.say("VM1 state Saved")
    assert tools("end", a)[0] == "VM1 is off and free." and service.holder("VM1") == ""
    return service, tools


CASES = [jump, reverse, race, lost, gone, renew, cancel, forgotten, restart, stops, two, outside, crowd, words, anyone, consent, fits, hangs, strangers, native, starting]


def run(case, new, at):
    begun = time.monotonic()
    parts = case(new, at)
    for part in reversed(parts):
        part.close() if isinstance(part, lab.Tools) else part.stop()
    return time.monotonic() - begun


def main():
    given = argparse.ArgumentParser()
    given.add_argument("source")
    given.add_argument("--case", action="append")
    given = given.parse_args()
    at, failed = lab.scratch(), []
    try:
        new = lab.Build(given.source, at)
        cases = [case for case in CASES if not given.case or case.__name__ in given.case]
        with concurrent.futures.ThreadPoolExecutor(7) as pool:
            running = {pool.submit(run, case, new, at): case for case in cases}
            for one in concurrent.futures.as_completed(running):
                case, problem = running[one], one.exception()
                if problem:
                    failed.append(case.__name__)
                    where = problem.__traceback__
                    while where.tb_next and "line.py" in where.tb_next.tb_frame.f_code.co_filename:
                        where = where.tb_next
                    print(f"FAILED {case.__name__}, line {where.tb_lineno}: {type(problem).__name__} {problem}")
                else:
                    print(f"ok {case.__name__}: {case.__doc__.splitlines()[0]} ({one.result():.0f} s)")
    finally:
        for process in lab.STARTED:
            if process.poll() is None:
                process.kill()
        lab.remove(at)
    return 1 if failed else 0


if __name__ == "__main__":
    raise SystemExit(main())
