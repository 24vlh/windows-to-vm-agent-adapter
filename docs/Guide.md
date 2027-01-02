# Set up and use the test VMs

**Agent** means an AI assistant that is based on a large language model (LLM) and works on your computer, such as Codex or Claude Code. A **test VM** is a virtual machine in Hyper-V in which agents test. Each step starts with the place where you do it.

| Mark | Place |
| --- | --- |
| **PC** | Your own Windows, on the physical computer. |
| **Agent** | The chat with your agent. |
| **VM** | A test VM. You see it in its own window in Hyper-V Manager. |

## Choose your case

| Your case | Go to |
| --- | --- |
| This PC has never had a test VM. | [First setup](#first-setup) |
| The adapter works and you want the new version. | [Update](#update) |
| You want one more test VM, created for you. | [Create a new VM](#create-a-new-vm) |
| You have a VM of your own for tests, or want to take one away. | [Connect or disconnect a VM](#connect-or-disconnect-a-vm) |
| Your agent does not see the test VMs. | [Connect another agent](#connect-another-agent) |

You install **Windows to VM Agent Adapter** once and then open it from the Start menu. Its window **VMs on this PC** lists every VM in Hyper-V, says which ones agents may use and what they do now, and has a button for everything below. Point at a button to read what it does. Windows asks for your permission only when you change something. Agents can go on testing in the other VMs meanwhile.

## First setup

You need Windows 11 Pro, Enterprise or Education, 16 GB of memory and 60 GB of free disk space on one drive.

1. **PC** Install your agent, such as Codex or Claude Code, in Windows or in a Linux of WSL. Start it once and sign in.
2. **PC** Open [Microsoft's Windows 11 page](https://www.microsoft.com/en-us/software-download/windows11) and go to the section **Download Windows 11 Disk Image (ISO) for x64 devices**. Select **Windows 11 (multi-edition ISO for x64 devices)**, then your language, and download the file.
3. **PC** Download [WindowsToVmAgentAdapter.msi](https://github.com/24vlh/windows-to-vm-agent-adapter/releases/latest/download/WindowsToVmAgentAdapter.msi) and double-click it. Windows shows **Windows protected your PC**, because it does not know the file. Choose **More info**, then **Run anyway**.
4. **PC** Choose **Install**, then **Yes** when Windows asks. Wait until the window says that the program **is installed** and choose **Open**. From now on you open it from the Start menu.
5. **PC** On the page **Hyper-V is off**, choose **Turn on Hyper-V**, then **Yes**. Save your work and choose **Restart now**. After you sign in, open **Windows to VM Agent Adapter** from the Start menu. A PC that already has Hyper-V skips this step.
6. **PC** Choose **Create new VM**, then **Yes**. Fill in the page as [Create a new VM](#create-a-new-vm) says, and choose **Create VM**.
7. **PC** Wait about 20 minutes, until the window says that the VM **is ready**. The program creates the VM, installs Windows in it and saves its clean state. It shows what it does and for how long.
8. **PC** Look at the lines at the bottom of the window. Codex and Claude Code in WSL are connected by themselves. For every other agent, and for each agent in Windows, follow [Connect another agent](#connect-another-agent).
9. **Agent** Start a new session. Ask: *Open Notepad in the test VM, type hello and show me a picture.*

## Connect another agent

Every agent that can use tools through the Model Context Protocol (MCP) can use the test VMs. The program connects Codex and Claude Code in WSL by itself, because each of them has its own command for this. Every other agent needs one entry, once. The tools have the name **testvm**, and the agent appears in the window with the name that it gives itself.

**An agent in Windows** starts the tools with this program and the word `tools`:

`"C:\Program Files\Windows to VM Agent Adapter\cvm.exe" tools`

Two agents have a command for it. Type it in the Command Prompt:

| Agent in Windows | Command |
| --- | --- |
| Claude Code | `claude mcp add --scope user testvm -- "C:\Program Files\Windows to VM Agent Adapter\cvm.exe" tools` |
| Codex | `codex mcp add testvm -- "C:\Program Files\Windows to VM Agent Adapter\cvm.exe" tools` |

**An agent in WSL** starts them with `~/.local/share/windows-to-vm-agent-adapter/cvm tools`. The window of the program puts this file there when you open it. Most agents take such an entry in their settings for MCP. Put your name in Linux in place of `<you>`:

```json
{
  "mcpServers": {
    "testvm": {
      "command": "/home/<you>/.local/share/windows-to-vm-agent-adapter/cvm",
      "args": ["tools"]
    }
  }
}
```

In Windows the entry has the full path of `cvm.exe`, with two backslashes for each one:

```json
{
  "mcpServers": {
    "testvm": {
      "command": "C:\\Program Files\\Windows to VM Agent Adapter\\cvm.exe",
      "args": ["tools"]
    }
  }
}
```

1. **PC** Make the entry as above and start the agent again.
2. **Agent** Ask: *Which test VMs are there?* The agent names your VMs and says which ones are free.

An agent without MCP can use the [command](Reference.md#the-cvm-command) `cvm` in its scripts.

## Update

1. **PC** Open **Windows to VM Agent Adapter** from the Start menu, choose **Details…** and then **Check for updates**. The page says whether a newer version is out. **Open its page** shows it in your browser. Nothing is downloaded by itself.
2. **PC** Let your agents finish their tests. The update replaces the program that all VMs use, so it waits while an agent uses one. Close the window of the program. The sessions of your agents can stay open.
3. **PC** Download [WindowsToVmAgentAdapter.msi](https://github.com/24vlh/windows-to-vm-agent-adapter/releases/latest/download/WindowsToVmAgentAdapter.msi) and double-click it. Windows shows **Windows protected your PC**. Choose **More info**, then **Run anyway**.
4. **PC** Choose **Update**, then **Yes** when Windows asks. Wait until the window says that the new version **is installed**, and choose **Open**. The program then also updates the tools in your Linux. The VMs, their passwords and their clean states stay as they are.
5. **Agent** Start a new session. Sessions that were already open keep the tools from before.

## Create a new VM

The program creates the VM, installs Windows 11 in it and connects it. This takes about 20 minutes, and longer while other VMs work. The other VMs can stay on and in use. You need a Windows 11 file (ISO), which the page lets you download directly from Microsoft, 60 GB of free disk space and 1 GB more free memory than the VM gets at the start, so usually 5 GB.

1. **PC** Open **Windows to VM Agent Adapter** from the Start menu and choose **Create new VM**. Choose **Yes** when Windows asks.
2. **PC** Check **Windows 11 file**. Without one, choose the link **here** under the field: it opens Microsoft's page for the download. The program suggests a file from your **Downloads**. When it finds several, open the list and choose one. **Choose…** takes a file from any other place. After you choose one, the page says which Windows is in it.
3. **PC** Check **VM name** and **Folder**. The program suggests the next free name, such as **WORK-VM-2**, and the folder **Hyper-V-Machines** in your **Documents**. When that drive has less than 60 GB free, it suggests a folder on the local drive with the most room and says so. The page shows the exact place and how much room it has. Change both as you like.
4. **PC** Check **Computer name** and **Account**. Windows in the VM has this name in the network, and the account is its administrator. The computer name follows the VM name until you type another one, and **Automatic** brings that back. The account starts as **Agent**. Change both as you like. **Checkpoint name** is the name of the saved state that every test starts from. It starts as **AgentWork**.
5. **PC** Think of a password that you use nowhere else and type it twice. Write it down. You need it to sign in to the test VM yourself.
6. **PC** Set **Processor cores**, the memory, **Region** and **Network**, or leave them as they are. The cores start at 4 and go up to what your PC has. The memory has the steps 2, 4, 6, 8 and 10 GB. Windows 11 needs at least 4 GB at the start.
7. **PC** Choose **Create VM**. The window **VMs on this PC** shows the new VM in its list, what is done now and for how long. Go on working. Wait until the window says that the VM **is ready**. Agents can use it at once.

**Memory.** **Memory at the start** is 4 GB. Windows gives the VM more when a test needs it, up to **Most memory**, which is 8 GB, and takes back what is idle, down to **Least memory**, which is 2 GB. A VM in which Linux or Hyper-V runs keeps what it has at the start. For such tests choose 8 GB there.

**Processor cores.** They are shared, not taken away: your PC and several VMs can use the same ones. More cores make a build or an installation in the VM faster. When several VMs work at once, give each fewer than the PC has.

**Names.** Three names can differ: the one of the VM in Hyper-V, such as **Build Lab 02**, the one of Windows in it, such as **LAB-WIN-02**, and the account, such as **Test_8**. A computer name has up to 15 letters, digits or dashes and is not the name of the account. The saved state has a name of its own, which you type in **Checkpoint name**. It starts as **AgentWork**.

**Windows file.** The program looks for files over 3 GB with a name such as **Win11…** or **Windows 11…**, or with **en-GB** in it. It looks in the folder that the setting `HYPERV_ISO_DIR` of Windows names, if you have set it, then in your **Downloads** and there in the folder **iso**. The first place with a file counts. Nothing is opened before you choose. A file that you have open in Windows stays open.

**Region.** **As on this PC** gives the VM the formats, the keyboard and the time zone of your PC. **United Kingdom** gives it those of the United Kingdom. A keyboard that you made or installed yourself does not exist in a new Windows. The VM then gets the usual one of the same language, and the page names it. Your dates and your time zone stay. The language of Windows comes with the file.

**What Windows in the new VM is like.** The program sets these before it saves the clean state, so every test starts with them. A VM that you created yourself stays as it is.

| In the new VM | How it is |
| --- | --- |
| Updates | Windows, the Microsoft Store, Edge and the apps that come with Windows never update by themselves. Only the protection against viruses renews itself. [Update Windows in the VM](#update-windows-in-the-vm) says how to do it when you want to. |
| Sign-in | Windows signs in by itself and shows no welcome, no lock screen and no question about the network. |
| Taskbar | On the left, with the Start button and the search icon only. No program is pinned, and widgets, the task view and, in an older Windows 11, Chat and Copilot are off. |
| Start menu | No tiles and no recommendations. All apps are in its list. |
| Edge | Opens with an empty page, without a welcome, a sign-in or a wallpaper. A new tab shows Microsoft's own page. |
| Settings | Opens with **System**, without the first page with its offers. |
| Messages | No tips, offers, reminders or questions of Windows. Messages of the apps that you test appear as usual. |
| Desktop | Solid black, with the Recycle Bin only. |

**Stop.** Select the new VM in the list and choose **Stop creating…**. The program asks first, and then removes the unfinished VM with all its files. The other VMs stay as they are. When you close the window instead, the work goes on in a window of its own. If the program ends while Windows in the VM is being set up, leave the VM on and open the program again. Select the VM, choose **Connect…** and enter the account and password that you chose for it. The program waits for Windows and finishes the VM. If the PC lost power or restarted before that, or Windows in the VM says that its installation failed, delete the VM in Hyper-V Manager, delete its folder and create it again.

**Network.** The VM gets its network only after Windows in it is set up, so no update delays the setup. **Internet through this PC** is the usual choice: other devices in your network cannot reach the VM. The list also has the other networks of Hyper-V on your PC. The page says what each one means. One that is connected to your own network makes the VM reachable for your other devices. When the usual network is missing, the page asks for a choice and takes no other one by itself.

**When something fails,** the page says why. Before the VM exists, **Try again** brings back what you typed, except the password. After that the VM stays, and the program goes on with it.

## Connect or disconnect a VM

Use this to add a VM that you created yourself, to take one away, or after you renamed or deleted one. Each test resets its VM to a clean state. Connect no VM with your own files.

The other VMs can stay on and in use. Only the VM that you add must be off. It starts once for the check, so the PC needs free memory for it.

1. **PC** Prepare a new VM first: install Windows updates, close all apps and shut it down. It needs an administrator account with a password.
2. **PC** Open **Windows to VM Agent Adapter** from the Start menu. Select the VM in the list and choose **Connect…**. Choose **Yes** when Windows asks.
3. **PC** Type the name of a local administrator of that VM in **Account** and its Windows password in **Password**. Enter just the name, without a computer or domain prefix. Both fields start empty each time, including after a failed attempt.
4. **PC** Choose in **Checkpoint** the saved state that every test starts from. A VM without checkpoints has the field **Checkpoint name** instead. Type a name there or leave **AgentWork**. Then choose **Continue**.
5. **PC** Wait until the window says that the VM **is ready**. Agents can use it at once.

| In the list | What it means |
| --- | --- |
| **Free** | The next test can take it. |
| **In use** | An agent session has reserved it. If that session is gone, choose **End test…**. |
| **On** | You have it on, or it was left on. Shut it down when you have finished in it. |
| **Needs attention** | It was renamed, moved or changed. Choose **Connect…**. The next page says what it needs. |
| **Deleted in Hyper-V** | Choose **Disconnect…** to take it off the list. |

A VM without checkpoints gets two things. Windows in it is made ready for tests: it signs in by itself from now on, the screen stays on, the VM does not sleep, and the welcome pages and app offers after a sign-in stay away. Then its state is saved under the name that you typed, the clean start of every test. In a VM that has checkpoints you choose one. Only those that were made while Windows was shut down are in the list. The adapter never renames, replaces or deletes one of yours.

**To take a VM away,** select it and choose **Disconnect…**. From then on no agent can see into it, start it or reset it. This removes only the connection and the saved password. The VM stays in Hyper-V as it is, and you can connect it again. A VM in use must be free first.

## Choose another checkpoint

A checkpoint is a saved state of a VM. Every test goes back to one before it starts, so all tests begin with the same clean Windows. **Choose checkpoint…** chooses which one. Each VM has its own choice. You can change it while the VM is free and off. It needs no password.

1. **PC** Open **Windows to VM Agent Adapter** from the Start menu. Select the VM and choose **Choose checkpoint…**. Choose **Yes** when Windows asks.
2. **PC** Choose in **Checkpoint** where tests start. Choose in **Checkpoint with Linux** the one for tests that need Linux, or **None**.
3. **PC** Choose **Save**. The next test starts from your choice.

The adapter keeps the name that you chose. If you later give another checkpoint the same name in Hyper-V Manager, the newest one with this name counts.

## See who uses which VM

1. **PC** Open **Windows to VM Agent Adapter** from the Start menu. The column **Now** says which VM is in use and since when. **Waiting** says how many sessions wait for it. Select a VM to read which session has it and who goes next.
2. **PC** Choose **Queue…** for the whole list: every VM, the session that uses it, everyone who waits for it in their order, and since when. The list renews itself.

The name of a session comes from Codex and Claude Code. Any other session shows the name of its agent and the first eight characters of its ID. The first in the list gets the VM next. A session that has not asked for five minutes leaves the list, because then it is gone.

Every session stands in the same line, whichever agent it belongs to, in Windows and in every Linux. Nobody can take a VM while another session waits for it.

## Ask for a test

1. **Agent** Open a session in your project and say what to test, in your own words. For example: *Install the new build in the test VM, open every window and show me a picture of each.*
2. **Agent** The agent takes a free VM, which goes back to its clean state and starts. It does the test, brings the results into the folder of your project, switches the VM off and gives it back.

When every VM is in use, the agent gets a place in line and goes on as soon as one is free.

## Use several VMs at once

One session can use several VMs, and several sessions can each use their own. Each VM belongs to one session at a time.

1. **Agent** Say how many VMs the test needs, or name them. For example: *Test the new build in all three VMs at the same time. Split the checks between them.*
2. **PC** Every VM needs its own memory while it is on. Three VMs that start with 4 GB need 12 GB, and more when their tests need it. Keep 1 GB free beside them, because Windows on your PC works on. The line above the list counts that for you. An agent sees how much memory your PC has free.

## Watch a test

1. **PC** Open **Hyper-V Manager** and click the name of your PC on the left. Double-click the VM in the list.
2. **PC** In the menu **View**, switch **Enhanced Session** off. You now see what the agent sees.
3. **PC** Do not click or type in that window during a test. You can close it at any time.

## End a test

An agent gives its VM back at the end of a test. When its session is gone before that, the VM stays reserved and nobody else gets it. **End test…** ends the test of that session. The sessions that wait keep their places, and the next one can then use the VM. While a session is at work, leave its VM alone.

1. **PC** Open **Windows to VM Agent Adapter** from the Start menu. Select the VM and choose **End test…**. Choose **Yes** when Windows asks.
2. **PC** The window shows who has the VM and since when. Choose **Save files and end test**. The test's files go to your **Downloads** folder as one ZIP file. Choose **End without saving** when nobody needs them. A test without files has only the button **End test**.
3. **PC** Wait for **The test VM is free**.

## After a restart of the PC

A test that was running keeps its files.

1. **Agent** Open the same session again. In Claude Code use `/resume`, in Codex `codex resume`.
2. **Agent** Say: *Continue the test in the VM.* The agent starts the VM again and finds its files.

## Add a saved state with WSL

Some tests need Linux inside the VM. You make a second saved state for them, once. All other tests still start from the usual one. No test changes or deletes your saved state. Each VM has its own, so do this in every VM that needs it. The steps use the VM **WORK-VM** and its checkpoint **AgentWork** as the example.

1. **PC** Check that no test is running. Open **Hyper-V Manager** and click the name of your PC on the left. Click **WORK-VM** in the list. Right-click the checkpoint **AgentWork** and choose **Apply**. Choose **Apply** again when it asks.
2. **PC** Right-click the VM and choose **Start**. Double-click it to open its window.
3. **VM** Install WSL and your Linux. Open Linux once. A prompt means that it works.
4. **VM** Close all apps. Choose **Start**, **Power**, **Shut down**.
5. **PC** Wait until Hyper-V Manager shows **Off**. Right-click the VM and choose **Checkpoint**. Right-click the new checkpoint, choose **Rename** and type **AgentWork-WSL**, which is the name of the usual checkpoint with **-WSL** behind it.
6. **Agent** Ask for it when a test needs it: *Use the saved state with WSL.*

The adapter uses it from the next test on. To give it another name, type that name in step 5 and then [choose it](#choose-another-checkpoint) in **Checkpoint with Linux**. To change it later, follow the same steps again. The newest one with the name counts.

## Update Windows in the VM

A VM that the adapter created never updates by itself. In every other VM the adapter pauses the updates for a week when a test begins, so that Windows does not restart in the middle of it. The next test starts from the clean state and begins again with the same old Windows. So renew the clean state from time to time.

The steps use the VM **WORK-VM** and its checkpoint **AgentWork** as the example. Do the same in each test VM.

1. **PC** Check that no test is running. Open **Hyper-V Manager** and click the name of your PC on the left. Click **WORK-VM** in the list. Right-click the checkpoint **AgentWork** and choose **Apply**. Choose **Apply** again when it asks.
2. **PC** Right-click the VM and choose **Start**. Double-click it to open its window.
3. **VM** Open **Settings**, then **Windows Update**, and choose **Check for updates**. Install everything. Restart until nothing is left. In a VM that the adapter created, also open Edge, choose **Settings and more**, **Help and feedback**, **About Microsoft Edge**. Wait until Edge asks for a restart and choose **Restart**. Close the page with news that it may open.
4. **VM** Close all apps. Choose **Start**, **Power**, **Shut down**.
5. **PC** In Hyper-V Manager, right-click the VM and choose **Checkpoint**. Right-click the new checkpoint, choose **Rename** and type the same name again, here **AgentWork**. The newest one with this name counts. A saved state with WSL belongs to the old one, so make it again if you need it.

The adapter uses the new clean state from the next test on. You need not open the program.

## Repair or look inside

Use this when something does not work, or to see what is installed.

1. **PC** Open **Windows to VM Agent Adapter** from the Start menu and choose **Details…**. The page shows the version, the Windows service, the program folder, your Linux, every agent that was found there, how many VMs are connected, and the page of the project.
2. **PC** Choose **Repair…**, then **Yes** when Windows asks. It restores what is missing or damaged. Your VMs stay connected. While a VM is being created, a repair has to wait.
3. **PC** **Open the log** shows what the windows of the program said.

When the service does not answer, the program offers **Repair…** as soon as you open it. When the program itself does not open, open the downloaded file of the same version again and choose **Repair** there.

## Uninstall

1. **PC** Open **Windows to VM Agent Adapter** from the Start menu and choose **Uninstall…**. Or open **Settings**, **Apps**, **Installed apps**, and choose the three dots beside **Windows to VM Agent Adapter**, then **Uninstall**.
2. **PC** Choose **Uninstall** once more, then **Yes** when Windows asks. Agent sessions that are open lose the test VM tools at once. While an agent uses a VM, the removal waits.
3. **PC** Wait for **Windows to VM Agent Adapter is uninstalled**, or until the entry leaves the list in **Settings**. The virtual machines stay in Hyper-V. Delete them there if you no longer need them.

The tools in your Linux go too. An entry that you made yourself for another agent stays, so remove it there. Only the way through the program tells you when Linux could not be reached and they are still there.

## Where everything is

| What | Where |
| --- | --- |
| The test VMs | **PC** Hyper-V Manager, in the list **Virtual Machines**. A VM that the adapter created has the name that you chose. |
| Its clean states | **PC** Hyper-V Manager, in the list **Checkpoints**, under the names that you chose: **AgentWork** and **AgentWork-WSL** unless you changed them. |
| The account in a test VM | **VM** The name and the password that you chose. In a VM that the adapter created, the name is **Agent** unless you changed it. |
| The files of a VM that the adapter created | **PC** The folder that you chose, in a folder with the name of the VM. |
| What the program said | **PC** The file `WindowsToVmAgentAdapter.log` in the folder `%TEMP%`. It holds the pages of the last runs, never a password. |
| What Windows did during an installation | **PC** The newest file `MSI….LOG` in the folder `%TEMP%`. |
| The Windows part | **PC** `C:\Program Files\Windows to VM Agent Adapter`. Windows starts it by itself as the service **WindowsToVmAgentAdapter**. The folder **Setup** in it holds the package for a repair, so you need not keep the download. After an update a file such as `cvm.before-1.0.1.exe` stays for the sessions that were open. The next update removes it. |
| The program | **PC** The Start menu, under **Windows to VM Agent Adapter**. |
| The files of a test that you save when you end its test | **PC** One ZIP file in your **Downloads** folder. |
| The tools for agents in WSL | The folder `~/.local/share/windows-to-vm-agent-adapter` in your Linux. Agents know them under the name **testvm**. |
| The tools for agents in Windows | **PC** `cvm.exe` in the program folder. |

The names of the VM, of its account and of its checkpoints are yours to choose. After you rename a checkpoint that tests use, [choose it again](#choose-another-checkpoint).

## Messages from the program

The window **VMs on this PC** says itself what each VM needs. The other pages open when a step starts. Every page that stops a step names one action. The program then continues from the same place.

| Page | What to do |
| --- | --- |
| **Windows 11 Pro is needed** | Your PC has Windows 11 Home. Open **Settings**, **System**, **Activation**, and change to Pro. |
| **Hyper-V is off** | Choose **Turn on Hyper-V**. Windows restarts. Then open the program again from the Start menu. |
| **Hyper-V is not available** | Your edition of Windows has no Hyper-V. Use a PC with Windows 11 Pro, Enterprise or Education. |
| **Virtualization is off** | Turn it on in the PC's startup settings. The page names the setting. |
| **The VM is on** | Save your work in it. Then choose **Shut it down**. |
| **No checkpoint can start a test** | Every checkpoint of the VM was made while Windows in it was on. In Hyper-V Manager, shut Windows in the VM down, right-click the VM and choose **Checkpoint**. Then choose **Try again**. |
| **The VM continues from another saved state** | The page names the checkpoint that tests start from. In Hyper-V Manager, right-click it, choose **Apply**, then choose **Try again**. |
| **Version … is already installed** | You opened the downloaded file again. Choose **Open** to see your VMs, **Repair** when something does not work, or **Uninstall…**. |
| **An agent uses a test VM now** | An update, a repair or the removal needs the service, and the service works for an agent. Let the test finish and choose **Try again**. If its session is gone, [end its test](#end-a-test) first. |
| **The Windows service does not answer** | Choose **Repair…**. Your VMs stay connected. |
| **Windows to VM Agent Adapter is still open** | Close the window of the program and choose **Try again**. If it creates a VM, let that finish first. When only an agent session that is open uses the tools, choose **Go on**. That session keeps the version from before until it ends. |
| **That did not work** | The VM did not accept the account or the password. The page names the VM. Type both again. After ten wrong tries Windows locks the account. Wait ten minutes, then type the right one. |
| **A test VM is in use** | Let the test finish and choose **Try again**. If the VM was renamed during a test, restore its previous name for the active session, or choose **Leave this VM out** to go on with the others. If its session is gone, choose **End its test…**. You can save the files first. |
| **The adapter is damaged** | Choose **Repair…**. Your VMs stay connected. |
| **The VM needs a change** | The page lists each change. Make it in Hyper-V Manager and choose **Try again**. With several VMs you can choose **Leave this VM out** and correct it later. |
| **Another Windows user installed this** | Sign in as the Windows user who installed the adapter, and open the program there. |
| **Windows did not get your approval** | Nothing was changed. Choose **Try again**, then **Yes** when Windows asks. |
| **Which Linux do your agents use?** | This PC has more than one Linux. Select the one where your agents work and choose **Continue**. |
| **No agent was found** | The program found neither Codex nor Claude Code in WSL. Install one of them there and choose **Try again**, or [connect another agent](#connect-another-agent). If you closed the page, choose **Connect agents…** in the window. |
| **… needs attention** | The page says what your Linux answered. Correct it and choose **Try again**. |
| **A newer version is already installed** | Your file is old, and nothing was changed. Open the program from the Start menu. |
| **… is ready**, with a list of settings | The VM works and is connected. A newer Windows did not accept these settings for tests. Choose **Continue**. |
| **This step did not finish** | Read the reason on the page and choose **Try again**. Nothing before this step is lost. |
| **This did not finish** | An installation, update, repair or removal stopped, and Windows put everything back as it was. Choose **Open the log** to see where, then open the file again. |
| **You stopped it** | Nothing was changed. Open the file or the program again when you want to. |

## Messages from Windows

Windows shows these itself, before the downloaded file opens. It has no paid certificate, so Windows does not know who made it.

| Message | What to do |
| --- | --- |
| Edge says that the file **isn't commonly downloaded** | Press **Ctrl+J**. Point at the file, choose the three dots, **Keep**, **Show more**, **Keep anyway**. |
| **Windows protected your PC** | Choose **More info**, then **Run anyway**. |
| **Smart App Control blocked an app that may be unsafe** | This protection allows no exception for one program. Open **Windows Security**, **App & browser control**, **Smart App Control settings**. Choose **Off**, then **Yes**. Double-click the file again. Leave it off as long as you use the adapter. |

[Start page](../README.md)
