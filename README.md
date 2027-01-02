# Windows to VM Agent Adapter

**A Hyper-V app for Windows 11 that gives AI agents their own Windows to test in.** Your agent installs an app in a virtual machine, uses it with mouse and keyboard, takes pictures of it and brings the results back. Your own Windows stays out of it.

An **agent** here is an AI assistant that is based on a large language model (LLM) and works on your computer, such as Codex or Claude Code. Every agent that can use tools through the Model Context Protocol (MCP) works, in Windows and in WSL. A **test VM** is a virtual machine in Hyper-V that you opened for agents.

![The window of the program lists the virtual machines of the PC, which of them agents may use, which session uses each one and who waits for it.](.github/pictures/window.png)

## Why

An agent that tests on your own desktop takes over your mouse, opens windows over your work and can damage your settings. In a test VM nothing of yours can be hit. Every test starts from the same clean Windows, so a result can be trusted and repeated.

- **You choose the VMs.** Agents reach only those that you connected, and never see a password.
- **Any number of agents and VMs.** All sessions stand in one waiting line. Who asks first gets a VM first, and nobody can pass.
- **A VM at the press of a button.** The program makes one from Microsoft's Windows 11 file in about 20 minutes. Windows in it is quiet: no updates during a test, no welcome pages, no offers, no pop-ups.
- **Made for agents.** They click a control by its name, read the text of a window, copy files and folders, run installers and carry out a whole test plan in one call.

## What you need

- Windows 11 Pro, Enterprise or Education on a 64-bit PC with Intel or AMD, because Windows 11 Home has no Hyper-V.
- 16 GB of memory and 60 GB of free disk space. A new VM starts with 4 GB of memory and gets up to 8 GB when a test needs more, unless you choose other values.
- A Windows 11 licence for each VM.
- An agent that can use MCP tools, in Windows or in WSL 2. In WSL it also needs Python 3.8 or later.

## Get it

Version 1.1.0 is out. The [changelog](CHANGELOG.md) says what is new.

1. Download **[WindowsToVmAgentAdapter.msi](https://github.com/24vlh/windows-to-vm-agent-adapter/releases/latest/download/WindowsToVmAgentAdapter.msi)** and double-click it.
2. The file has no paid certificate, so Windows does not know it and asks. Choose **More info**, then **Run anyway**. To see first that the download is right, open PowerShell in your download folder, run `Get-FileHash WindowsToVmAgentAdapter.msi` and compare the answer with `SHA256SUMS.txt` of the [same release](https://github.com/24vlh/windows-to-vm-agent-adapter/releases/latest). Capital and small letters mean the same.
3. Choose **Install**, then **Open**. When Hyper-V is off, the program switches it on.
4. Choose **Create new VM** and fill in the page. It has a link to the Windows 11 file (ISO) at Microsoft.
5. Start a new session of your agent and ask: *Open Notepad in the test VM, type hello and show me a picture.*

Codex and Claude Code in WSL are connected by themselves. Every other agent, and each agent in Windows, needs [one entry](docs/Guide.md#connect-another-agent), once. [First setup](docs/Guide.md#first-setup) has all steps from an empty PC to the first test.

## What each button does

| Button | What it does |
| --- | --- |
| **Create new VM** | Makes a VM in Hyper-V, installs Windows 11 in it and opens it for agents. |
| **Connect…** | Opens a VM that you already have for agents. |
| **Disconnect…** | Takes a VM away from all agents and deletes its saved password. The VM stays in Hyper-V. |
| **Choose checkpoint…** | Chooses the saved state of Windows that every test in this VM starts from. |
| **End test…** | Ends the test of a session that is gone, so that others can use the VM. You can save the files of its test first. |
| **Queue…** | Shows which session uses each VM and who waits for it. |
| **Stop creating…** | Stops a VM that is being made and removes it again. |
| **Details…** | Shows what is installed and which agents were found, looks for a newer version and opens the log. |

## What do you want to do?

The [guide](docs/Guide.md) says each step and where you do it.

| You want to | Go to |
| --- | --- |
| Set up a computer that has no test VM yet | [First setup](docs/Guide.md#first-setup) |
| Use the test VMs with an agent that the program did not connect | [Connect another agent](docs/Guide.md#connect-another-agent) |
| Install a new version of the adapter | [Update](docs/Guide.md#update) |
| Have one more test VM made for you | [Create a new VM](docs/Guide.md#create-a-new-vm) |
| Add a VM that you made, or take one away | [Connect or disconnect a VM](docs/Guide.md#connect-or-disconnect-a-vm) |
| Start the tests of a VM from another checkpoint | [Choose another checkpoint](docs/Guide.md#choose-another-checkpoint) |
| See which session uses a VM and who waits for it | [See who uses which VM](docs/Guide.md#see-who-uses-which-vm) |
| Ask an agent for a test | [Ask for a test](docs/Guide.md#ask-for-a-test) |
| Test in several VMs at the same time | [Use several VMs at once](docs/Guide.md#use-several-vms-at-once) |
| See what an agent does in the test VM | [Watch a test](docs/Guide.md#watch-a-test) |
| Use a VM again after a session is gone | [End a test](docs/Guide.md#end-a-test) |
| Continue a test after the PC restarted | [After a restart of the PC](docs/Guide.md#after-a-restart-of-the-pc) |
| Have tests that need Linux in the VM | [Add a saved state with WSL](docs/Guide.md#add-a-saved-state-with-wsl) |
| Install Windows updates in a test VM | [Update Windows in the VM](docs/Guide.md#update-windows-in-the-vm) |
| Repair the program or see what is installed | [Repair or look inside](docs/Guide.md#repair-or-look-inside) |
| Know what a page of the program means | [Messages from the program](docs/Guide.md#messages-from-the-program) |
| Get past a warning from Windows about the downloaded file | [Messages from Windows](docs/Guide.md#messages-from-windows) |
| Find a program, an account or a saved file | [Where everything is](docs/Guide.md#where-everything-is) |
| Uninstall the program | [Uninstall](docs/Guide.md#uninstall) |

## How it works

1. **You ask your agent for a test.** It reserves a free VM, so no other session can use it meanwhile.
2. **The VM goes back to its clean state** and starts.
3. **The agent works in it** with the `testvm` tools. It copies files in, starts programs, looks at windows, clicks, types and saves pictures.
4. **The agent brings the results back** into the folder of your project. The VM is switched off and is free again.

On the PC a small Windows service does this. It has its own account, controls only the VMs that you connected and opens no network port: it reaches each VM through Hyper-V itself. It keeps the password of each VM encrypted. [What is installed and who may do what](docs/Reference.md#what-is-installed-and-who-may-do-what) has the details.

The program sends nothing to anybody. It asks GitHub for the newest version only when you press **Check for updates**.

## For agents and developers

Use the `testvm` tools. In a script, or when the tools are missing, use the command `cvm` ("control VM"). When something stops, read [Recovery](docs/Reference.md#recovery) first. The [technical reference](docs/Reference.md) has the tools, commands, messages and permissions.

**Build it.** In Windows, run `windows\build.cmd OUTPUT`, where `OUTPUT` is the full path of an empty folder. It uses the compiler that is part of Windows and downloads nothing. [Build and check](docs/Reference.md#build-and-check) has the tests. GitHub runs them for every change, except the few that need Hyper-V or WSL.

## Where to ask

Something does not work: [open an issue](https://github.com/24vlh/windows-to-vm-agent-adapter/issues). Look through every picture first, because it can show private data. Report a weakness that somebody could abuse privately, as [SECURITY.md](SECURITY.md) says. [CHANGELOG.md](CHANGELOG.md) has what each version brings and how it was tested.

## Licence

[MIT](LICENSE)
