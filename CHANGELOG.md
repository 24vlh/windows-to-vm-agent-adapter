# Changelog

## 1.1.1

**What is new**

- A button that cannot be used now says why, when the mouse rests on it: "No test uses WORK-VM-2, so there is none to end." **Create new VM** does this too.
- The line about memory keeps 1 GB for Windows. With 8 GB free, one VM of 4 GB can start and not two. Creating a VM always counted like this, and an agent that names no VM now does too: with less to spare it first waits for a VM that is in use. An agent that names the free one gets it at once.
- In high contrast the button that Enter presses has dark words on its light colour. They were white and hard to read.
- The guide and the README say "create" wherever a new VM is meant.

**How it was tested**

- On GitHub, for exactly this source: all checks on Windows and Linux. New ones hold the reason of every button that is off, and the line about memory from 9 GB down to 3 GB.
- This exact file in a real VM, with up to three sessions open: update from 1.1.0, two repairs and the removal took about 1.5 seconds each, and every session went on.
- This exact file in a real VM beside 1.1.0, with a mouse, in the normal look and in high contrast: every button that is off says why. Each window was photographed in both looks and compared with 1.1.0.
- Measured on a PC with Windows 11: starting a VM of 4 GB takes 4.24 GB. So 1 GB covers what Hyper-V adds and leaves room for Windows.

## 1.1.0

**What is new**

- The buttons say what they do. **Free…** is now **End test…**: it ends the test of a session that is gone, and the sessions that wait keep their places. **Checkpoint…** is now **Choose checkpoint…**.
- With more than one VM, the line above the list says for how many of them the free memory is enough.
- The suggested name for the clean state of a new VM is **AgentWork**. VMs that are connected keep theirs. When you connect a VM again that has several checkpoints, you choose the one that tests start from.
- "Turn on Hyper-V" has the same words everywhere.

**How it was tested**

- On GitHub, for exactly this source: all checks on Windows and Linux. New ones hold the line about memory and the names of the buttons in every message.
- This exact file in a real VM, with up to three sessions open: update from 1.0.1, two repairs and the removal took less than 2 seconds each, and every session went on.
- This exact file on a PC with Windows 11 and an antivirus from another maker: the update took 6.4 seconds, and both VMs stayed connected. Two agents then worked with a VM in turn, with a waiting line, a power cut in the middle and 60 files compared byte for byte.

## 1.0.1

**What is new**

- An update takes seconds, also while sessions of your agents are open. In 1.0.0 one open session made it two minutes longer, and Windows then wanted a restart. Open sessions keep the tools from before until they end.
- The same holds for a repair.

**How it was tested**

- On GitHub, for exactly this source: all checks on Windows and Linux. A new one updates the program while two sessions use it.
- This exact file in a real VM, with up to three sessions open: update from 1.0.0, two repairs and the removal took less than 2 seconds each, and every session went on. Also once through the pages of the setup.
- This exact file on a PC with Windows 11, an antivirus from another maker and a real agent session open: the update took 6.5 seconds instead of 119, the repair 4.2. The connected VM stayed connected.

**What to know**

- To get the new tools, start a new session of your agent after the update.
- Everything under 1.0.0 still holds, except that you no longer need to close the sessions of your agents first.

## 1.0.0

The first release.

**What it is**

- A Hyper-V app for Windows 11 that gives AI agents virtual machines to test in. An agent installs a program there, uses it with mouse and keyboard, takes pictures and brings the results back, while you go on working in your own Windows.
- Works with every agent that can use MCP tools, in Windows and in WSL. Codex and Claude Code in WSL are connected by themselves. The program shows each agent with the name that it gives itself.
- **Create new VM** makes a VM from Microsoft's Windows 11 file and sets it up in about 20 minutes. Windows in it installs no updates during a test and shows no welcome pages, offers or pop-ups.
- Any number of VMs and sessions. All stand in one waiting line, where nobody can pass. An agent that names no VM gets a free one that fits into the free memory, or the shortest line. It never touches a VM in which you are working unless you agree to exactly that one.
- One window for everything: open a VM for agents or take it away, choose the checkpoint that tests start from, see who uses a VM and who waits, and free one whose session is gone.
- Thirteen tools for the agent, a command for scripts, and whole test plans in one call.
- Installed, updated, repaired and removed by Windows Installer, with an entry in the Start menu. The program looks for a newer version when you ask for it.

**How it was tested**

- On GitHub, for exactly this source: the checks on Windows and Linux, with stand-ins for Hyper-V. They cover the pages of the setup, every command, the waiting line with many sessions at once, refusals and interruptions.
- This exact file on a PC with Windows 11 and an antivirus from another maker: update over an earlier build, which took 8 seconds, and repair. The connected VM stayed connected.
- Then in a real VM with two agents in one line: start without naming a VM, send files, run a script, open an app, type Polish, Greek and Russian text, press keys, take pictures, run a whole plan, restart Windows, and cut the power. After the cut all files were there, byte for byte.
- Measured there: a clean VM is ready in 18 to 25 seconds, nearly all of it the start of Windows itself. Giving it back takes about 2 seconds, typing a line or a picture of a window less than one, and 60 files with 5.8 MB about 3.

**What to know**

- Close the sessions of your agents before an update. One that is open holds the program, and Windows then needs about two minutes longer.
- The file has no paid certificate, so Windows asks before it opens it. Compare the download with `SHA256SUMS.txt`.
- It needs Hyper-V, and so Windows 11 Pro, Enterprise or Education on Intel or AMD. There is no version for ARM64.
- Each VM needs its own Windows licence. Without one, Windows in the VM works and says in **Settings** that it is not activated.
- Questions of Windows for administrator rights (UAC) appear on a protected screen that no tool can see. An agent starts an installer with administrator rights instead.
- A new tab in Edge shows Microsoft's own page. Edge itself opens with an empty one.
- A VM belongs to the PC that made it, because Windows ties its security chip to that PC. Make a new one on another PC.
