"""Runs the real service, client, tools and launcher of any version against stand-in VMs.

It needs Windows with .NET Framework, and runs there or in WSL. Everything has its own pipe, its own
folder in the temporary files of Windows and its own record in Linux, so the installed
adapter, its VMs and its waiting line are never asked.
"""
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import uuid

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "release"))
from pc import NATIVE, SYSTEM, temporary, windows  # noqa: E402

NET = str(SYSTEM / "Microsoft.NET/Framework64/v4.0.30319/csc.exe")
SMA = r"C:\Windows\Microsoft.NET\assembly\GAC_MSIL\System.Management.Automation\v4.0_3.0.0.0__31bf3856ad364e35\System.Management.Automation.dll"
NOTHING = subprocess.DEVNULL
# Every program of a test that failed half-way is ended by its starter.
STARTED = []


def session():
    return str(uuid.uuid4())


class Build:
    """One version of the adapter, compiled from its source with the stand-ins."""

    def __init__(self, source, scratch):
        self.source, self.folder = Path(source).resolve(), Path(tempfile.mkdtemp(prefix="cvm-lab-"))
        names = re.findall(r"%~dp0(\w+\.cs)", next(line for line in (self.source / "windows/build.cmd").read_text("utf-8").splitlines() if line.startswith('set "code=')))
        for name in names:
            (self.folder / name).write_text(self.changed(name, (self.source / "windows" / name).read_text("utf-8")), "utf-8")
        shutil.copy(Path(__file__).with_name("Lab.cs"), self.folder / "Lab.cs")
        scripts = [self.source / "src" / (name + ".ps1") for name in "State HyperV Guest Lifecycle Exchange Desktop Helper Free Controller".split()]
        scripts.append(self.source / "windows/Tools.json")
        for script in scripts:
            shutil.copy(script, self.folder / script.name)
        # No guest exists here, so its helper is only a name.
        guest = ["Helper.exe"]
        (self.folder / "Helper.exe").write_text("lab")
        self.point = re.search(r"CvmPoint = '([A-Za-z]+)'", (self.source / "src/HyperV.ps1").read_text("utf-8")).group(1)
        self.version = re.search(r'Version = "([^"]+)"', (self.source / "windows/Engine.cs").read_text("utf-8")).group(1)
        done = subprocess.run([NET, "/nologo", "/target:exe", "/platform:x64", "/nowarn:162,414", "/out:lab.exe", "/reference:" + SMA,
                               *("/reference:" + name + ".dll" for name in "System.Security System.Management System.Web.Extensions System.ServiceProcess System.IO.Compression System.IO.Compression.FileSystem System.Core Microsoft.CSharp System.Drawing System.Windows.Forms".split()),
                               *("/resource:" + name for name in [*(script.name for script in scripts), *guest]), *names, "Lab.cs"],
                              cwd=self.folder, capture_output=True, text=True, errors="replace")
        self.program = Path(scratch) / (self.version + "-" + uuid.uuid4().hex[:8] + ".exe")
        if done.returncode == 0:
            shutil.copyfile(self.folder / "lab.exe", self.program)
            self.program.chmod(0o755)
        shutil.rmtree(self.folder)
        assert done.returncode == 0, done.stdout

    @staticmethod
    def changed(name, text):
        """The few places that would reach the installed adapter. A place that is not found stops the test."""
        places = {"Engine.cs": [(r"Path\.Combine\(Environment\.GetFolderPath\(Environment\.SpecialFolder\.ProgramFiles\), \"Windows to VM Agent Adapter\"\)", "Lab.Home"),
                                (r"const string Channel = \"[^\"]+\"", "static readonly string Channel = Lab.Channel"),
                                (r"return source\.ToString\(\);", "return source.ToString() + Lab.Script;")],
                  "Client.cs": [(r"(static void VerifyServer\(NamedPipeClientStream pipe\)\s*\{)", r"\1 if (Lab.Home.Length != 0) return;"),
                                (r"ServiceBase\.Run\(new Broker\(\)\)", "Lab.Serve(new Broker())"),
                                (r"(static int Main\(string\[\] args\)\s*\{)", r'\1 if (args.Length == 6 && args[0] == "drop") return Lab.Drop(args);')],
                  "Line.cs": [(r"return \(long\)\(time / 10000\);", "return (long)(time / 10000) + Lab.Ahead;")],
                  # Nobody waits ten seconds after a stand-in password.
                  "Tools.cs": [(r"password \? 10000 : 400", "password ? 200 : 50"), (r"const int Patience = 45000;", "static readonly int Patience = Lab.Patience;")],
                  "Broker.cs": [(r"(void Dispatch\(NamedPipeServerStream pipe\)\s*\{)", r"\1 Lab.Trip();")]}
        for pattern, new in places.get(name, []):
            text, count = re.subn(pattern, new, text)
            assert count == 1, (name, pattern, count)
        return text


class Service:
    """The service of one version with its own VMs. Clients of any version can ask it."""

    def __init__(self, build, scratch, names=("VM1", "VM2"), delay=0, module=False):
        self.build, self.delay, self.module = build, delay, "1" if module else "0"
        self.home = Path(scratch) / uuid.uuid4().hex
        self.pipe = "WindowsToVmAgentAdapter.lab." + uuid.uuid4().hex
        self.linux = self.home / "linux"
        self.names = list(names)
        (self.home / "State").mkdir(parents=True)
        self.linux.mkdir()
        sid = subprocess.run([str(SYSTEM / "System32/whoami.exe"), "/user", "/fo", "csv", "/nh"], capture_output=True, text=True, check=True).stdout.split('"')[3]
        (self.home / "State/operator.sid").write_text(sid)
        lines = []
        for name in names:
            vm, point = uuid.uuid4(), uuid.uuid4()
            room = self.home / "State" / vm.hex
            (room / "Exchange").mkdir(parents=True)
            lines.append(f"{vm}|{name}|{build.point}|{point}|Off")
            (room / "binding.json").write_text(json.dumps({"Schema": 1, "VMId": str(vm), "Name": name, "Path": "Lab", "BaselineId": str(point), "ExchangeRoot": windows(room / "Exchange"), "User": "u", "Sid": "s", "Computer": "c", "Protection": "service", "BaselineName": build.point, "WslName": "", "ProtectedPassword": "p", "Lease": None}))
        # Python turns each end of a line into that of Windows when it runs there.
        (self.home / "machines.txt").write_text("\n".join(lines))
        self.start()

    def room(self, name="VM1"):
        for folder in (self.home / "State").iterdir():
            if folder.is_dir() and json.loads((folder / "binding.json").read_text())["Name"] == name:
                return folder

    def holder(self, name="VM1"):
        for _ in range(50):
            try:
                lease = json.loads((self.room(name) / "binding.json").read_text())["Lease"]
                return lease["Owner"] if lease else ""
            except (OSError, ValueError):
                time.sleep(0.01)
        raise AssertionError("The settings cannot be read.")

    def environment(self, **more):
        clean = {key: value for key, value in os.environ.items() if not key.startswith(("CVM_", "CODEX_", "CLAUDE")) and key != "WSLENV"}
        return {**clean, "CVM_LAB": windows(self.home), "CVM_LAB_PIPE": self.pipe, "CVM_LAB_DELAY": str(self.delay), "CVM_LAB_MODULE": self.module, "XDG_STATE_HOME": str(self.linux),
                "WSLENV": "CVM_LAB/w:CVM_LAB_PIPE/w:CVM_LAB_DELAY/w:CVM_LAB_MODULE/w:CVM_LAB_PATIENCE/w", **more}

    def start(self):
        self.process = subprocess.Popen([self.build.program, "service"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, encoding="utf-8", env=self.environment())
        STARTED.append(self.process)
        ready, self.number = self.process.stdout.readline().split()
        assert ready == "ready"

    def say(self, line):
        self.process.stdin.write(line + "\n")
        self.process.stdin.flush()
        return self.process.stdout.readline().strip()

    def waiting(self, name="VM1"):
        """The sessions in line, asked as a stranger asks."""
        return [one["session"] for one in Command(self)("waiting")["result"]["waiting"] if one["vm"] == name]

    def drop(self, action, owner, name="VM1", size=0, wait=0):
        """A client that is gone before its answer."""
        return subprocess.Popen([self.build.program, "drop", action, owner, name, str(size), str(wait)], stdin=NOTHING, env=self.environment())

    def stop(self):
        """An orderly end says nothing and leaves nothing behind."""
        _, problem = self.process.communicate(timeout=60)
        assert self.process.returncode == 0 and not problem, problem

    def ahead(self, seconds):
        """Moves the clock of every waiting line, in the service and in the tools."""
        self.late = getattr(self, "late", 0) + seconds
        new = self.home / "ahead.new"
        new.write_text(str(self.late))
        for _ in range(100):
            try:
                new.replace(self.home / "ahead.txt")
                return
            except OSError:
                time.sleep(0.01)
        raise AssertionError("The clock of the test could not be moved.")

    def kill(self):
        """As if Windows ended the process. Killing only its Linux side would leave it."""
        subprocess.run([str(SYSTEM / "System32/taskkill.exe"), "/f", "/pid", self.number], capture_output=True, check=True)
        self.process.wait(30)


class Command:
    """cvm of one version, called for one session: in Linux through its launcher, in Windows the program itself.

    alone: an agent in Windows calls the program itself, without the launcher in Linux.
    """

    def __init__(self, service, build=None, owner=None, agent="CODEX_THREAD_ID", alone=False):
        self.service, self.build, self.owner, self.agent, self.alone = service, build or service.build, owner or session(), agent, alone or NATIVE

    def start(self, *args, **more):
        environment = self.service.environment(CVM_CLIENT=str(self.build.program), **{self.agent: self.owner}, **more)
        if self.alone:
            environment["WSLENV"] += f":{self.agent}/w"
        return subprocess.Popen([*([str(self.build.program)] if self.alone else ["bash", str(self.build.source / "cvm")]), *args], stdin=NOTHING, stdout=subprocess.PIPE, stderr=subprocess.PIPE, encoding="utf-8", env=environment)

    def __call__(self, *args, **more):
        process = self.start(*args, **more)
        out, err = process.communicate(timeout=120)
        assert not err, err
        return json.loads(out)


class Tools:
    """One process of the native tools. Each call carries its own session, as in Codex.

    alone: an agent in Windows starts the program itself, without the launcher in Linux.
    """

    def __init__(self, service, build=None, client=None, alone=False, **more):
        build = build or service.build
        environment = service.environment(CVM_CLIENT=str(build.program), **(more or {"CODEX_THREAD_ID": session()}))
        self.process = subprocess.Popen([str(build.program), "tools"] if alone or NATIVE else ["bash", str(build.source / "cvm"), "tools"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=NOTHING, encoding="utf-8", env=environment)
        STARTED.append(self.process)
        self.answers, self.changed, self.next = {}, threading.Condition(), 0
        threading.Thread(target=self.read, daemon=True).start()
        self.ask("initialize", {"protocolVersion": "2025-06-18", "clientInfo": client or {"name": "codex-mcp-client"}})

    def read(self):
        for line in self.process.stdout:
            message = json.loads(line)
            with self.changed:
                self.answers[message["id"]] = message
                self.changed.notify_all()

    def send(self, method, given):
        with self.changed:
            self.next += 1
            number = self.next
            self.process.stdin.write(json.dumps({"jsonrpc": "2.0", "id": number, "method": method, "params": given}) + "\n")
            self.process.stdin.flush()
        return number

    def answer(self, number, seconds=120):
        with self.changed:
            assert self.changed.wait_for(lambda: number in self.answers, seconds), "The tools did not answer."
            return self.answers.pop(number)

    def ask(self, method, given):
        return self.answer(self.send(method, given))

    def begin(self, tool, owner, **given):
        return self.send("tools/call", {"name": tool, "arguments": given, **({"_meta": {"threadId": owner}} if owner else {})})

    def text(self, number):
        result = self.answer(number)["result"]
        return result["content"][0]["text"], result.get("isError", False)

    def __call__(self, tool, owner, **given):
        return self.text(self.begin(tool, owner, **given))

    def close(self):
        self.process.stdin.close()
        return self.process.wait(90)


def scratch():
    """A new folder among the temporary files of Windows."""
    folder = temporary() / ("cvm-lab-" + uuid.uuid4().hex[:8])
    folder.mkdir()
    return folder


def remove(folder):
    """Windows can hold a program for a moment after its end."""
    for _ in range(40):
        shutil.rmtree(folder, ignore_errors=True)
        if not folder.exists():
            return
        time.sleep(0.25)
    raise AssertionError(f"The lab left its folder {folder.name} among the temporary files of Windows.")
