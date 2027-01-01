# Security

Report a weakness privately with [Report a vulnerability](https://github.com/24vlh/windows-to-vm-agent-adapter/security/advisories/new), not in a public issue. Say which version you use, what somebody could do and the steps that show it. Leave out real passwords, keys and personal data.

The newest version gets the correction. The program looks for one only when you press **Check for updates** in **Details…**, so watch the [releases](https://github.com/24vlh/windows-to-vm-agent-adapter/releases).

These parts deserve the closest look: the Windows service and its named pipe, the commands that it accepts, the folder `State` with the encrypted passwords, the three steps of the installation that run as SYSTEM, and the way from an approved window back to the main window.

**What the program cannot protect.**

- An agent is administrator inside a test VM, and so is every program that it starts there. Keep personal files, accounts and keys out of it, and use a password that you use nowhere else.
- A test VM can reach your network and the internet, as far as the network that you chose for it allows.
- Hyper-V has no right for a single VM. The service belongs to the Hyper-V administrators and limits itself to the VMs that you connected.
- Every program that runs as you can use the test VMs as an agent does.
