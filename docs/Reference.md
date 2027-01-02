# Technical reference

For agents and developers. To set up a PC, use [the guide](Guide.md). An **agent** is an AI assistant that is based on a large language model (LLM) and uses tools. A **session** is one chat or task of an agent.

## How it works

| Part | Where | Job |
| --- | --- | --- |
| `testvm` tools | Started by the agent, in Linux as `cvm tools`, in Windows as `cvm.exe tools` | The tools below. They speak the Model Context Protocol (MCP) on standard input and output. |
| `cvm` | Linux, `~/.local/share/windows-to-vm-agent-adapter/cvm` | Passes each request to the Windows client. Also a command for scripts. |
| `cvm.exe` | Windows, `C:\Program Files\Windows to VM Agent Adapter` | The client and the service `WindowsToVmAgentAdapter`. |
| `WindowsToVmAgentAdapter.exe` | The same folder | The window behind the Start menu entry. |
| `WindowsToVmAgentAdapter.msi` | The download, and a copy in the folder `Setup` beside the programs | Windows Installer installs, updates, repairs and removes everything with it. |
| Helper | Each VM, only during a run | Reads windows, clicks, types and takes pictures. It ends with the run. |

The service reaches a VM through [PowerShell Direct](https://learn.microsoft.com/en-us/windows-server/virtualization/hyper-v/powershell-direct). It opens no network port. It controls the VMs that the user connected, and no others. Each VM has its own settings, lock and connection, so commands in different VMs run at the same time. Two commands in one VM never do.

## Several VMs

1. Use `vms`, or `cvm list`. It shows every VM of the PC, which ones are connected and free, and the free memory.
2. For one VM call `begin` without a name. It takes a free VM that fits the free memory and leaves 1 GB for Windows on the PC. If every one is in use, it takes a [place](#when-a-vm-is-in-use) in the shortest line. It never takes a VM that is on without a session, because the user may be working there. Only when nothing else is left does it try one that does not fit. Reserve only as many VMs as the work needs. The command `acquire` takes no VM by itself: with several to choose from it returns `choose_vm` and reserves nothing.
3. For several VMs choose free ones and call `begin` once with all names in `vms`. They start at the same time.
4. Name one VM in `vm` on every later call. `test`, `send`, `wait` and `end` also take `vms` and then work in all of them at once. A session with one VM needs no names.

A run belongs to one session, and a session can have one run in each VM.

### Who the session is

The program asks nobody which agent is at work. It takes what the agent says.

| Agent | Its name | Its session |
| --- | --- | --- |
| Any agent that uses the tools | `clientInfo` in the first message: the `title`, or else the `name` without an ending such as `-mcp-client` | One session for as long as its process of the tools runs |
| The same, with `CVM_OWNER` set in its entry for the tools | The same | The UUID in `CVM_OWNER`, also after a restart of the agent |
| Codex | Codex | The thread, which Codex sends with each call. `cvm` reads `CODEX_THREAD_ID`, in Windows and in Linux |
| Claude Code | Claude Code | `CLAUDE_CODE_SESSION_ID`, and after `--continue`, `/resume` or `/clear` the session that Claude Code records for its own process |
| A script or a terminal | `CVM_AGENT`, up to 40 letters, digits and plain signs. Without it the session has no name | `CVM_OWNER`, a UUID. Without it `cvm` refuses |

Resuming a session keeps its run. `/clear` in Claude Code makes a new session, so end the run first. Codex and Claude Code stand here by name because each has its own way to say which session is at work. Nothing else depends on the agent.

### When a VM is in use

The Windows service keeps one line for each VM. Every way in uses it: `begin` and `cvm acquire`, in Windows and in each Linux on the PC. The first in line gets the VM when it is free, and nobody can pass.

| Event | What happens |
| --- | --- |
| `begin` or `acquire` for a VM in use | The session gets a place. The reply names the place and who has the VM. |
| `wait`, `begin` again, or `acquire -Wait 600` | The session keeps its place and gets the VM as soon as it is its turn. |
| Another VM becomes free first, after a `begin` without a name | The session gets that one, unless somebody waits there, and leaves its line. |
| `acquire` again | Renews the place and answers at once. |
| `end`, or `release` | Gives the place up. |
| Nobody asks for five minutes | The place ends. |
| A waiting program is gone | Its place ends after 30 seconds, unless the session asks again. |
| The service or the PC starts again | The line stays as it was. Each session then has five minutes to ask again. |
| The VM is on without a session | The line stays, and nobody gets the VM until it is off. |

A session can wait for several VMs. Without a name, its next call means the VM that it waits for. Reading the line with `vms`, `cvm list`, `cvm status` or `cvm waiting` changes nothing in it.

## The tools

| Tool | What it does |
| --- | --- |
| `vms` | Lists the VMs of the PC: connected or not, free or in use, who waits, memory. Changes nothing. |
| `begin` | Reserves the VM, resets it to the clean state, starts it and waits for the desktop. Without a name it takes a free VM that fits. If another session has the VM, it takes a place in line and says so with `in_line`. If the session already has a run, it continues that run. `fresh` starts over. `linux` uses the clean state with Linux. `takeOver` switches off and resets a VM that is on without a session. Use it only after the user agreed. |
| `see` | Takes a picture of a window and lists its controls with number, name, value, state and position. |
| `click` | Clicks a control by name, by number or by a point in the last picture. |
| `type` | Types text, into a named field if you give one. Returns the field's value. |
| `key` | Presses keys, such as `Ctrl+S` or `Tab Tab Space`. |
| `window` | Lists windows, or moves, resizes, minimizes, maximizes, restores or closes one. |
| `send` | Copies a file or folder to the run folder in the VM. Up to 1 GB. |
| `fetch` | Copies a file or folder from the VM to the computer of the agent. A folder arrives as a ZIP file. |
| `run` | Starts an app, installer or script. Returns its text, exit code and window. |
| `wait` | Waits up to 45 seconds for a window, a text, a job, a VM that is in use, or unfinished work. |
| `test` | Runs a complete plan file. |
| `end` | Copies the named results, switches the VM off at once and releases it. What was not copied is gone, because the next run starts from the clean state. If a result cannot be copied, the VM stays reserved and nothing is lost. In line it gives up the place. |

Rules that hold for every tool:

- A reply comes within 45 seconds. Longer work replies `still_running`. Call `wait` to continue it. Never start it again. A tool that only looks or clicks says the same when Windows in the VM has stopped answering.
- Nothing is reset, replaced or deleted without a request for it. A file that exists stays as it is.
- `takeOver` ends the work in one VM. On a PC with several it needs the name of that VM, and it counts only for what is in it at that moment.
- A refusal names its cause and the next step. Input that was refused was not sent.
- `see` and `click` work on the window that you name and bring it to the front. If another window takes the focus, the tool says so.
- Windows permission questions (UAC) appear on a protected screen that no tool can see or click. No tool can answer **Yes**. `key` with `Escape` answers **No**. Use `run` with `administrator` for an installer or app that needs those rights.

## A complete test

`test` runs a JSON file with the steps of one test.

```json
{"steps": [
  {"send": "MyApp"},
  {"run": "MyApp/MyApp.exe", "window": "My app"},
  {"place": [1280, 800], "window": "My app"},
  {"click": "New", "window": "My app"},
  {"type": "Ana", "into": "Name", "window": "My app"},
  {"key": "Ctrl+S", "window": "My app"},
  {"expect": "Saved", "window": "My app"},
  {"see": "saved", "window": "My app"},
  {"fetch": "MyApp/log.txt"},
  {"close": "My app"}
]}
```

| Entry | Meaning |
| --- | --- |
| `send`, `name` | File or folder to copy. A short path starts at the plan's folder. |
| `run`, `arguments`, `folder`, `administrator` | Starts a program. With `window` it waits for that window. Without it, it waits for the program to end and needs exit code 0. |
| `click`, `kind`, `action`, `x`, `y`, `amount` | As the tool `click`. |
| `type`, `into`, `replace` | As the tool `type`. |
| `key`, `times` | As the tool `key`. |
| `expect`, `gone` | Waits for a text to appear, or to go away. |
| `see` | Saves a picture and its list of controls under this name. |
| `fetch` | Copies a result next to the pictures. |
| `window`, `place`, `close` | Brings a window to the front, sets its size, or closes it. |
| `seconds` | How long a step may wait. Default 15, and 60 for `run`. |
| `note` | Your own words for the report. |

The results are in a new folder next to the plan, `NAME-results-1`, then `-2` and so on: every picture and `results-1.json`. When a step fails, the test stops there, saves a picture and the error, and leaves the app open. Repair the cause and call `test` with `from` set to that step. A file that is copied a second time gets a number, such as `log-2.txt`.

## The `cvm` command

`cvm` stands for "control VM". It is for scripts, and for repair when the tools are missing. In a Codex or Claude Code session the owner is known. Everywhere else set it once:

```bash
export CVM_OWNER="$(cat /proc/sys/kernel/random/uuid)" CVM_AGENT="My script"
cvm=~/.local/share/windows-to-vm-agent-adapter/cvm
"$cvm" status
```

In Windows the same commands belong to `cvm.exe` in the program folder.

| Command | Effect |
| --- | --- |
| `list` | Shows every VM of the PC and the free memory. Changes nothing. |
| `status` | Shows the VM, who has it, what is running and in `windowsStarted` since when Windows in it is on. Changes nothing. |
| `acquire` | Reserves a free, powered-off VM. If it is in use, the reply has the code `busy` and your place in line. Repeat `acquire` within five minutes to keep the place, or try another free VM. |
| `acquire -Wait SECONDS` | Waits in line for up to this time, 1 to 600 seconds, and returns as soon as the VM is yours. When the time is over, the place stays for five minutes. |
| `waiting` | `using` shows which session has each VM, `waiting` who waits for which VM, in their order, both since when. In WSL each also has the name of the session, when Codex or Claude Code gave it one. Changes nothing. |
| `acquire -Discard` | Also takes a VM that is on without a session. Only after the user agreed. Then run `shutdown` and `restore -Discard`. |
| `restore -Discard` | Resets the VM to the checkpoint that the user chose. This deletes everything since then. |
| `restore-wsl -Discard` | Resets the VM to the clean state with Linux. |
| `start` | Starts the VM after a restore. Also continues a run when `resumable` is true. |
| `desktop-check` | Says whether the desktop is ready and which program is in front. |
| `push -FileName NAME` | Copies a file from the present folder to the run folder. |
| `exec -FileName NAME -Sha256 DIGEST` | Runs a PowerShell script as administrator, without a window. |
| `desktop -FileName NAME -Sha256 DIGEST` | Runs a script on the visible desktop with normal rights. |
| `screenshot -FileName NAME.png` | Takes a picture of the whole screen. |
| `pull -FileName NAME` | Copies a file from the run folder to the present folder. |
| `cancel` | Stops the running script and the programs it started. The run and its files stay. |
| `restart` | Shuts Windows down normally and starts it again. |
| `shutdown` | Shuts Windows down normally. |
| `shutdown -Discard` | The same, while an interrupted command is still open. |
| `stop -Discard` | Turns the VM off at once. Unsaved work in it is lost. |
| `reconcile` | Closes an interrupted command after it has settled. Run it too after a `shutdown -Discard` or `stop -Discard` that ended one. |
| `release` | Gives the VM back. It must be off. A session that waits gives up its place. |

With several VMs, add `-VM NAME` to every command except `list`, or set `CVM_VM` once for a whole script. A name can also be the ID that `list` shows.

File names have 1 to 120 letters, digits, dots, underscores or hyphens. The digest is the script's SHA-256 (`sha256sum NAME`). A changed script does not run. A script has five minutes. Its last 4,000 characters are in the reply, and all of its text is in the file that `outputFile` names.

| Exit code | Meaning |
| --- | --- |
| 0 | Done. |
| 1 | Refused or failed. `code` and `message` say why. |
| 3 | The script in the VM ended with another exit code than 0. See `result.exitCode`. |

## Recovery

First run `status`, or call `begin` without `fresh`. Then use the row that matches.

| You see | Do this |
| --- | --- |
| `inProgress` is true, or `service_busy` | A command is still running. Wait, or use `cancel` for a script. |
| `settings_locked` | Another program, such as a virus scanner, holds the settings of the VM. Nothing was changed. Try again. |
| `unknown_vm` | The name is wrong, or the VM is not connected. The user connects it in **Windows to VM Agent Adapter** from the Start menu. |
| `step_uncertain` | Check status, the screen with `see` and saved outputs. Determine whether the step took effect and why the reply was lost. Resume at the first incomplete step when safe. Recover results before considering a forced end of an unresponsive run. |
| `in_line` or `busy` | Another session has the VM, and you have a place in line. Use `wait`, `acquire -Wait`, or another free VM. |
| `left_line` | You gave up your place, or nobody asked for five minutes. Use `begin` to wait again. |
| `choose_vm` | Select a suitable free VM for a new run or identify the run this session owns. Retry with the name. |
| `vm_in_use` | The VM may be on or starting without a session. The user may be working in it. Try another free VM. Only with explicit permission to discard that work, use `begin` with `takeOver`. |
| `power_unknown` | Hyper-V could not confirm the power state. Check the VM in Hyper-V Manager and read `status` before continuing. |
| `reserved` true, `mine` false | Another session has the VM. Try another eligible machine or work on independent checks while in line. If that session is gone, ask the user to open **Windows to VM Agent Adapter** from the Start menu, select the VM and choose **End test…**. An agent cannot do this. |
| `resumable` true | The VM is off and the files are still there. Call `begin`, or run `start`. |
| `pending` is `exec`, `desktop` or `screenshot`, and the VM is running | Run `cancel`. If it answers `cancel_failed`, run `shutdown -Discard`, `reconcile`, `start`. |
| `pending` is another command, and nothing is in progress | Run `reconcile`, then `status`. If Windows in the VM hangs, run `stop -Discard`, `reconcile`, `start`. |
| `requiresNewRun` true | The clean state changed during the run. Run `reconcile` if something is pending, then `release` and start a new run. |
| `desktop_unavailable` | The VM shows no unlocked desktop. The message says since when Windows is on, so a restart that nobody asked for shows. Wait one minute and try again. |
| `helper_removed` | Something in the VM removed the helper, such as a virus scanner. Nothing was done. The message names what Microsoft Defender says about it. `exec`, `push` and `pull` do not need the helper. |
| `baseline_missing` or `invalid_baseline` | The VM has no checkpoint with the chosen name, or the newest one with it was made while Windows was on. Nothing was changed. The message names the VM and what the user does. Only the user can do this. |
| `wsl_not_paired` or `invalid_wsl_checkpoint` | The VM has no clean state with Linux, or it was replaced during the run. Tests without Linux go on. The message says how the user makes or chooses it. |
| `wrong_branch`, `invalid_state`, `vm_changed`, `vm_lookup_failed`, or the service does not answer | Ask the user to open **Windows to VM Agent Adapter** from the Start menu. It corrects this or shows what is wrong. |

A command that was cut off may have finished in the VM. Look before you repeat it.

## The checkpoints of a VM

Every test starts from one checkpoint of its VM. The user chooses it when the VM is connected and later with **Choose checkpoint…**, as the guide says in [Choose another checkpoint](Guide.md#choose-another-checkpoint). Each VM has its own choice, and **AgentWork** is only the suggestion. Some tests need Linux inside the VM. They use a second checkpoint directly below the first one. The user makes it as the guide says in [Add a saved state with WSL](Guide.md#add-a-saved-state-with-wsl).

- `begin` with `linux`, or `cvm restore-wsl -Discard`, starts from the second one. Everything else starts from the first.
- The adapter keeps the two names and not the checkpoints themselves, so a renewed one needs no step in the program. Capital letters count. Of several with the same name the newest counts. When that one was made while Windows was on, the test stops with `invalid_baseline` and no older one is taken in its place.
- Without a choice for Linux the adapter looks for the name of the first checkpoint with `-WSL` behind it. **None** switches this off as long as another one is there.
- During a run the checkpoint with Linux stays the same. When it is deleted or replaced meanwhile, tests with Linux stop with `invalid_wsl_checkpoint` until the next run.
- After the first checkpoint is replaced, the one with Linux below the old one no longer counts. The user makes it again.
- After a VM is connected, the adapter makes, changes and deletes no checkpoint. A new choice puts the VM on that checkpoint only when it stands on the one of earlier tests. On any other it may hold work of the user, so the program asks them to apply the checkpoint themselves.

## What the adapter changes in a VM

- **When it creates one.** The settings stand at `$script:PrepareSettings` in `windows/Prepare.ps1`. Those for the whole computer are written before Windows makes the first profile. After the first sign-in and before the network is connected it writes all of them and reads them back: updates off through the policy `NoAutoUpdate`, no welcome pages, no offers of Windows, Edge, Start and Settings, the plain taskbar and the black desktop. Then it saves the clean state. Microsoft's own policies do this, and nothing in Windows is removed or patched. Settings that Windows refuses are named and stop nothing, except `NoAutoUpdate`. A VM that the user connects gets only the few that the guide names under [Connect or disconnect a VM](Guide.md#connect-or-disconnect-a-vm), and only when it has no checkpoint yet.
- **Updates of apps in a VM that it created.** Windows plans them for its first hour in one list, `UScheduler_Oobe`, and hands them to another, `UScheduler`, which the whole system shares. The first list is emptied before the first profile and again after the first sign-in. From the shared one it takes only `CrossDeviceUpdate`, `DevHomeUpdate`, `EdgeUpdate`, `IA`, `LXP`, `OutlookUpdate`, `TFLUpdate` and `MS_AutoSuperRes`, and only when `usoclient.exe` of Windows runs them. The tasks of Edge's updater are off, and its service starts only when somebody asks. Updates by hand work.
- **Encryption of its disk.** Windows 11 can encrypt its disk by itself after the first sign-in. In a VM that returns to its clean state, that work would begin again in every test. So a new VM gets `PreventDeviceEncryption` before its first start, and the program looks after a restart whether the disk is as it should be. Secure Boot and the virtual TPM stay on. The PC and other VMs are left alone.
- **Its network.** The notes of a VM that is not finished hold the number of its network, so a second attempt takes the same one. The usual one is the Default Switch, found by its fixed number.
- **At the first `start` after a restore.** It pauses the updates of Windows for seven days and those of the Microsoft Store, because the clean state is older than the newest updates. Windows would otherwise install them during the test and restart. A VM with the policy `NoAutoUpdate` needs no pause. Later starts of the same run change nothing, so a test may set its own values.
- **When a VM comes back from its memory.** After a restart of the PC, the VM can hold an address of a network that is gone. The adapter lets Windows ask for a new one.
- **On its desktop.** One helper program does all work there: clicks, pictures, apps and scripts. A scheduled task starts it once for each start of the VM, and it ends with Windows. `exec`, `push` and `pull` do not need it.

## What is installed and who may do what

- **Service.** `WindowsToVmAgentAdapter` runs under its own account, `NT SERVICE\WindowsToVmAgentAdapter`, a member of **Hyper-V Administrators**. Windows has no smaller right for one VM. The service itself limits every request to the connected VMs.
- **Installation.** Windows Installer does it, with the package `WindowsToVmAgentAdapter.msi`. Windows copies the two programs, makes the service, the Start menu entry and the entry under **Installed apps**, and takes all of it away again. The program writes no start entry, never copies itself and never replaces or deletes its own files. It serves the whole PC and has one owner, the Windows user who installed it. An update or a repair gives `cvm.exe` another name before the new one comes, so a session that is open goes on with the tools from before. When an installation, an update or a removal fails, Windows puts back what was there.
- **Three steps of its own.** Windows Installer cannot do them, so it starts the installed programs for them. `cvm.exe rights own SID` and `rights give SID` make the private folder `State`, enter the owner and give the service its right to Hyper-V. `rights take` removes both, with the saved passwords, when the program is uninstalled. They run as SYSTEM after the approval. `WindowsToVmAgentAdapter.exe --leave-linux` removes the tools in Linux and runs as the user.
- **A stop of the service.** While a session has reserved a VM or a command runs, the service refuses to stop. So neither an update nor a repair nor the removal can break a test. Windows Installer shows the reason and offers **Try again**. A restart of the PC is not affected.
- **Callers.** Only the Windows user who installed the adapter can call it, only on this PC, and only with the fixed commands above. No caller can use a VM that the user did not connect, another checkpoint, a command for the PC or a file for the service to read.
- **Secrets.** The password of each VM is encrypted in `State`, a folder that only the service, SYSTEM and administrators can open. Never copy that folder.
- **Approval.** The window of the program runs with the rights of the user and only reads what `list` tells every caller. Each change, such as installing, connecting, creating, repairing, updating, ending a test or uninstalling, needs the Windows permission question. For the package Windows Installer asks it. For a VM the program in its folder starts once more with that approval. An agent cannot answer it.
- **While a VM is created.** The approved window hides itself and tells the main window what it does, through a named pipe with a random name. Only this user on this PC can open it. It carries back one word, `stop`. A stop removes the unfinished VM and its folder.
- **Linux.** The program writes only to `~/.local/share/windows-to-vm-agent-adapter` and registers `testvm` through `codex mcp add` and `claude mcp add`, each only when that agent is there. It reads and changes no project.
- **Internet.** The program asks GitHub for the address of the newest version, only when the user presses **Check for updates**. It sends nothing else and downloads nothing.
- **The VM.** Tests can do anything inside it. Keep personal files, accounts and keys out of it. It can reach your network.

## Build and check

**Build.** In Windows run `windows\build.cmd OUTPUT`, where `OUTPUT` is the full path of an empty folder outside the source. It builds `cvm.exe` and `WindowsToVmAgentAdapter.exe` with the compiler that is part of Windows. Then `Package.exe`, built from `windows/Package.cs`, writes `WindowsToVmAgentAdapter.msi` from both with the functions of Windows Installer. Nothing has to be downloaded.

**Check.** GitHub runs them for every change, as `.github/workflows/checks.yml` says, except the two that need Hyper-V or WSL. None touches a VM or leaves an installation behind. `SCRATCH` is an existing empty folder and `OUTPUT` a build.

| Where | Command | What it checks |
| --- | --- | --- |
| Linux with PowerShell 7 and Python | `tests/check.sh SCRATCH` | The controller, the preparation of a VM and its settings with a model of Hyper-V, the messages between the parts, the Linux part, and these guides |
| Windows PowerShell with `-STA` | `tests\pages.ps1 -Program OUTPUT\WindowsToVmAgentAdapter.exe` | Every window and page, with invented VMs. Nothing appears on the screen |
| Windows PowerShell | `tests\setup.ps1 -Build OUTPUT` | The package. Windows Installer carries out its steps in a temporary folder, without the service, the rights and the entry in Windows |
| Windows PowerShell | `tests\walk.ps1 -Build OUTPUT` | The pages of the package on a desktop that nobody sees. The test presses their buttons. Its copy has lost every step that installs |
| Windows PowerShell | `tests\channel.ps1 -Build OUTPUT` | Fast copies between two processes over a direct Hyper-V channel. Needs a PC with Hyper-V |
| Windows or WSL, with Python | `python3 tests/line.py .` | The real service, tools and waiting line with stand-in VMs |
| WSL | `tests/start.sh SCRATCH` | The start of Linux from Windows, with the code of the program. Needs a PC with WSL |

**In a real VM.** What only Hyper-V shows is tested there before a release. `python3 tests/pace.py .` measures the speed of the program without Hyper-V. Compare two versions on the same quiet computer.

**Release.** The version stands in `windows/Engine.cs`. Every build has another digest, because the compiler writes the time into it, so the tested file is the one that goes out. `release/package.py` copies it into an empty folder and writes `SHA256SUMS.txt`, and `tests/package.py` unpacks it and compares its programs with the source.

```bash
python3 -IB release/package.py OUTPUT/WindowsToVmAgentAdapter.msi EMPTY_FOLDER
python3 -IB tests/package.py OUTPUT/WindowsToVmAgentAdapter.msi EMPTY_FOLDER
```

[Start page](../README.md)
