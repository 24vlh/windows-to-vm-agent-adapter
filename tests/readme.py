"""Check that the guides agree with each other and with the programs."""
import json
from pathlib import Path
import re
import subprocess


root = Path(__file__).resolve().parents[1]
paths = [root / "README.md", root / "docs/Guide.md", root / "docs/Reference.md"]
if sorted((root / "docs").glob("*.md")) != sorted(paths[1:]):
    raise SystemExit("Keep one guide and one reference in docs/.")
pages = {path: path.read_text(encoding="utf-8") for path in paths}
start, guide, reference = pages.values()
others = {name: (root / name).read_text(encoding="utf-8") for name in ("CHANGELOG.md", "SECURITY.md", "LICENSE", ".github/ISSUE_TEMPLATE/problem.yml", ".github/ISSUE_TEMPLATE/config.yml")}


def need(condition, message):
    if not condition:
        raise SystemExit(message)


# Links and headings.
for path, page in pages.items():
    for target in re.findall(r"\[[^\]\n]*\]\(([^)\n]+)\)", page):
        if target.startswith("https://"):
            continue
        name, _, fragment = target.partition("#")
        dest = (path.parent / name).resolve() if name else path
        if not fragment and dest not in pages:
            need(dest.is_file(), f"{path.name} links to {target}, which does not exist.")
            continue
        need(dest in pages, f"{path.name} links to {target}, which is not a guide.")
        if fragment:
            titles = re.findall(r"^#{1,6} (.+)$", pages[dest], re.M)
            anchors = [re.sub(r"[^\w -]", "", t.lower()).replace(" ", "-") for t in titles]
            need(anchors.count(fragment) == 1, f"{path.name} links to a missing heading {target}")
for path in paths[1:]:
    need(f"]({path.relative_to(root)})" in start, f"Link {path.name} from the start page.")
for title in re.findall(r"^## (.+)$", guide, re.M):
    anchor = title.lower().replace(" ", "-")
    need(title == "Choose your case" or f"](docs/Guide.md#{anchor})" in start, f"The start page does not lead to the chapter {title}.")
latest = "https://github.com/24vlh/windows-to-vm-agent-adapter/releases/latest/download/WindowsToVmAgentAdapter.msi"
for page in (start, guide):
    need(f"]({latest})" in page and "/releases/download/v" not in page, "Link the latest setup.")

# In the guide, every numbered step starts with its place, and nothing is typed.
own = guide[guide.index("## Connect another agent"):guide.index("## Update\n")]
need("```" not in guide.replace(own, ""), "Only an entry for another agent needs something typed.")
for line in guide.splitlines():
    if re.match(r"\d+\. ", line):
        need(re.match(r"\d+\. \*\*(PC|Agent|VM)\*\* ", line), f"Say where to do this: {line}")

# Every page and button that the guide names exists in the program.
sources = "".join((root / "windows" / name).read_text(encoding="utf-8-sig").replace("\\u2026", "…")
                  for name in ("Main.cs", "Web.cs", "Approval.cs", "Program.cs", "Free.cs", "Package.cs", "Prepare.ps1"))
messages = guide[guide.index("## Messages from the program"):guide.index("## Messages from Windows")]
named = re.findall(r"^\| \*\*(.+?)\*\* \|", messages, re.M)
need(len(named) > 5, "List the program's messages.")
for text in named + ["Turn on Hyper-V", "Restart now", "Repair", "Open", "Create VM", "Install", "Update", "Repair…", "Uninstall…", "Details…", "Open the log", "Check for updates", "Open its page", "Create new VM", "Leave this VM out", "VMs on this PC", "Connect…", "Disconnect…", "End test…", "Queue…", "Waiting", "Processor cores", "VM name", "Computer name", "Automatic", "Region", "Network", "As on this PC", "United Kingdom", "Internet through this PC", "Stop creating…", "Connect agents…", "Least memory", "Memory at the start", "Most memory",
                     "Choose checkpoint…", "Checkpoint with Linux", "Checkpoint name", "Save", "Needs attention", "Deleted in Hyper-V",
                     "Save files and end test", "End without saving", "The test VM is free"]:
    # A page puts the name of the program, a version or a VM into its text.
    for part in text.replace("Windows to VM Agent Adapter", "…").split("…"):
        need(part.strip() in sources if part != text else f'"{text}' in sources or f"'{text}" in sources, f"The program has no text {text}.")
    need(f"**{text}**" in guide, f"The guide does not explain {text}.")

# The start page explains every button of the main window.
table = start[start.index("## What each button does"):start.index("## What do you want to do?")]
buttons = [one.encode("ascii").decode("unicode_escape") for one in re.findall(r'= Press\("([^"]+)", "[^"]', (root / "windows/Main.cs").read_text(encoding="utf-8-sig"))]
# So do the messages that send the user to one.
for name in re.findall(r'select the VM and (?:choose |use the button ")([A-Z][a-z]+(?: [a-z]+)*)', "".join(one.read_text(encoding="utf-8-sig") for folder in ("src", "windows") for one in sorted((root / folder).glob("*.*s*"))).replace('\\"', '"')):
    need(any(one.rstrip("…") == name for one in buttons), f"A message names the button {name}, which the program does not have.")
need(len(buttons) > 8, "The buttons of the main window were not found.")
for text in buttons:
    need(f"| **{text}** |" in table or f"**{text}**" in guide and text in ("Uninstall…", "Connect agents…"), f"The start page does not explain the button {text}.")

# Every address is one of this project, and those in the program lead somewhere.
web = (root / "windows/Web.cs").read_text(encoding="utf-8-sig")
home = re.search(r'Project = "([^"]+)"', web)[1]
for name, page in {**{path.name: page for path, page in pages.items()}, **others}.items():
    for address in re.findall(r"https://github\.com/[\w./-]+", page):
        need(address.startswith(home), f"{name} links to {address}.")
for name, anchor in re.findall(r'Project \+ "/blob/master/([\w/.]+)#([\w-]+)"', web):
    need(anchor in [one.lower().replace(" ", "-") for one in re.findall(r"^## (.+)$", pages[root / name], re.M)], f"The program opens {name}#{anchor}, which does not exist.")

# The reference names every tool, command and plan entry.
for tool in json.loads((root / "windows/Tools.json").read_text(encoding="utf-8"))["tools"]:
    need(f"| `{tool['name']}` |" in reference, f"Describe the tool {tool['name']}.")
    if tool["name"] == "begin":
        need("Without a name it takes a free VM" in tool["description"] and "Without a name it takes a free VM" in reference, "Say what begin does without a name.")
tools_source = (root / "windows/Tools.cs").read_text(encoding="utf-8-sig")
for marker in ('{ "instructions",', 'if (connected > 1) text.Add('):
    prompt = next((line for line in tools_source.splitlines() if marker in line), "")
    need("free one" in prompt and "ask the user" not in prompt.lower(), f"Give the agent the choice of free VMs in {marker}.")
for name in ("CVM_OWNER", "CVM_AGENT", "CVM_VM", "clientInfo"):
    need(f"`{name}`" in reference, f"Describe {name}.")
actions = re.search(r"string\[\] Actions = \{([^}]+)\}", (root / "windows/Protocol.cs").read_text(encoding="utf-8"))
for action in re.findall(r'"([a-z-]+)"', actions[1]):
    need(re.search(rf"^\| `{action}[ `]", reference, re.M), f"Describe the command {action}.")
plan = (root / "windows/Plan.cs").read_text(encoding="utf-8")
section = reference[reference.index("## A complete test"):reference.index("## The `cvm` command")]
for entries in (re.search(r"Verbs = \{([^}]+)\}", plan)[1], re.search(r'new\[\] \{ ("into"[^}]+)\}', plan)[1]):
    for entry in re.findall(r'"(\w+)"', entries):
        need(f"`{entry}`" in section, f"Describe the plan entry {entry}.")

engine = (root / "windows/Engine.cs").read_text(encoding="utf-8")
version = re.search(r'public const string Version = "(\d+\.\d+\.\d+)";', engine)[1]
need(f"## {version}\n" in others["CHANGELOG.md"] and f"Version {version} " in start, f"Describe version {version}.")

# Examples are only parsed here. None of them runs.
for page in pages.values():
    blocks = re.findall(r"^```(\w+)\n(.*?)^```$", page, re.M | re.S)
    need(page.count("```") == 2 * len(blocks), "Close every example.")
    for language, source in blocks:
        if language == "bash":
            subprocess.run(["bash", "-n"], input=source, text=True, check=True)
        elif language == "json":
            json.loads(source)
        else:
            raise SystemExit(f"Unexpected example: {language}")
print(f"Verified the guides for version {version}: links, places, page texts, tools, commands and examples")
