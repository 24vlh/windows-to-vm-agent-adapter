"""How fast one version answers, and what it costs while nothing happens.

    python3 -IB tests/pace.py SOURCE

Stand-in VMs answer at once, but the service loads the real Hyper-V commands of this PC,
because that is where a request spends its time. Compare two versions on the same PC,
one after the other, while the PC does little else.
"""
import json
from pathlib import Path
import statistics
import subprocess
import sys
import threading
import time

sys.path.insert(0, str(Path(__file__).parent))
import lab  # noqa: E402


def told(times):
    times = sorted(times)
    return {"n": len(times), "median_ms": round(statistics.median(times) * 1000), "p95_ms": round(times[min(len(times) - 1, int(len(times) * 0.95))] * 1000)}


def main(source):
    at, result = lab.scratch(), {}
    try:
        build = lab.Build(source, at)
        service = lab.Service(build, at, ["VM1", "VM2", "VM3"], module=True)
        fair = (Path(source) / "windows/Line.cs").exists()

        def ask(owner, *args):
            begun = time.monotonic()
            done = subprocess.run([build.program, *args], stdin=subprocess.DEVNULL, capture_output=True, text=True,
                                  env={**service.environment(CVM_OWNER=owner, CVM_AGENT="Codex"), "WSLENV": "CVM_LAB/w:CVM_LAB_PIPE/w:CVM_LAB_DELAY/w:CVM_LAB_MODULE/w:CVM_OWNER/w:CVM_AGENT/w"})
            return time.monotonic() - begun, done.stdout

        def many(count, *args):
            return told([ask(lab.session(), *args)[0] for _ in range(count)])

        def cost():
            return [int(one) for one in service.say("cost").split()]

        result["version"] = build.version + (" with the new line" if fair else "")
        begun = cost()
        time.sleep(6)
        result["idle_fresh"] = {"cpu_ms_per_s": round((cost()[0] - begun[0]) / 6, 1), "memory_mb": cost()[1], "threads": cost()[2]}
        for _ in range(3):
            ask(lab.session(), "status", "-VM", "VM1")
        result["program_start"] = many(10, "version")
        result["status"] = many(20, "status", "-VM", "VM1")
        result["list"] = many(8, "list")
        if fair:
            result["waiting"] = many(10, "waiting")
        a = lab.session()
        taken, freed = [], []
        for _ in range(10):
            taken.append(ask(a, "acquire", "-VM", "VM1")[0])
            freed.append(ask(a, "release", "-VM", "VM1")[0])
        result["acquire"], result["release"] = told(taken), told(freed)

        # Two sessions hand a VM to each other. Who waits asks again after this time.
        def hand(vm, pause, count, name):
            times, holder = [], lab.session()
            assert json.loads(ask(holder, "acquire", "-VM", vm)[1])["ok"]
            for turn in range(count):
                other, got = lab.session(), threading.Event()

                def wait():
                    while not got.is_set():
                        if fair:
                            said = ask(other, "acquire", "-VM", vm, "-Wait", "60")[1]
                        else:
                            said = ask(other, "acquire", "-VM", vm)[1]
                        if json.loads(said)["ok"]:
                            return
                        time.sleep(pause)
                thread = threading.Thread(target=wait)
                thread.start()
                time.sleep(1.5 + (turn * 0.37) % 1)
                process = threading.Thread(target=ask, args=(holder, "release", "-VM", vm))
                process.start()
                while service.holder(vm) == holder:
                    time.sleep(0.005)
                begun = time.monotonic()
                while service.holder(vm) != other:
                    time.sleep(0.005)
                times.append(time.monotonic() - begun)
                got.set()
                process.join()
                thread.join()
                holder = other
            ask(holder, "release", "-VM", vm)
            result[name] = told(times)
        both = [threading.Thread(target=hand, args=given) for given in ((("VM1", 0, 10, "release_to_grant"),) if fair else (("VM1", 1, 8, "release_to_grant_asking_every_second"), ("VM2", 5, 5, "release_to_grant_asking_every_5_s")))]
        for one in both:
            one.start()
        for one in both:
            one.join()

        # Six sessions look at VM3 while four others want VM1 and hold it for half a second.
        end, looks, turns = time.monotonic() + 12, [], []
        service.say("trips")
        begun = cost()

        def look():
            while time.monotonic() < end:
                looks.append(ask(lab.session(), "status", "-VM", "VM3")[0])

        def use():
            owner = lab.session()
            while time.monotonic() < end:
                asked = time.monotonic()
                while True:
                    said = json.loads(ask(owner, "acquire", "-VM", "VM1", *(("-Wait", "30") if fair else ()))[1])
                    if said["ok"]:
                        break
                    time.sleep(0 if fair else 1)
                turns.append(time.monotonic() - asked)
                time.sleep(0.5)
                ask(owner, "release", "-VM", "VM1")
        crowd = [threading.Thread(target=look) for _ in range(6)] + [threading.Thread(target=use) for _ in range(4)]
        started = time.monotonic()
        for one in crowd:
            one.start()
        for one in crowd:
            one.join()
        lasted = time.monotonic() - started
        result["busy_status"], result["busy_wait_for_vm"] = told(looks), told(turns)
        result["busy"] = {"seconds": round(lasted, 1), "vm_uses": len(turns), "requests": int(service.say("trips")), "cpu_ms_per_request": None}
        result["busy"]["cpu_ms_per_request"] = round((cost()[0] - begun[0]) / result["busy"]["requests"])
        begun = cost()
        time.sleep(6)
        now = cost()
        result["idle_after"] = {"cpu_ms_per_s": round((now[0] - begun[0]) / 6, 1), "memory_mb": now[1], "threads": now[2]}
        service.stop()
    finally:
        for process in lab.STARTED:
            if process.poll() is None:
                process.kill()
        lab.remove(at)
    for name, value in result.items():
        print(name, value if isinstance(value, str) else " ".join(f"{key}={one}" for key, one in value.items()))


if __name__ == "__main__":
    main(sys.argv[1])
