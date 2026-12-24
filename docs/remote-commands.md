# What Tether runs on your hosts

Tether installs nothing on a server. Everything it needs to know about a host comes from small
scripts. They are sent over the SSH connection that is already open, and they run with the
tools the host already has. On this Mac, the same scripts run in the local shell. This page lists
every one of them and explains, for each:

- when it runs,
- what it reads,
- what it changes,
- how it ends.

The app shows the same list, with the full text of each script, in
**Settings ▸ Monitoring ▸ What Runs on Hosts…**. That list is built from the scripts the app runs,
so it is always current. A test checks that this page names every entry in it.

## Switching it off

Everything below that runs by itself can be switched off: for every host in **Settings ▸
Monitoring**, or for one host from its sidebar menu (**Monitoring**), the host panel's menu, or its
editor. A host's own choice comes before the system setting. **Monitor the host** off stops every
script that reads the host's system at once; browsing files and your port forwards keep working.
The in-app list names, for each script, the switches that stop it.

## Network devices and limited shells

Routers, switches and firewalls (Cisco IOS/NX-OS/ASA, Arista, Junos, FortiOS, PAN-OS, RouterOS,
Check Point, F5), menus and limited shells (git-shell, ForceCommand) have no shell Tether's scripts
could run in, and their command line could take a script's lines as its own commands. So:

- On first contact Tether asks two harmless questions: `echo "TETHER:%OS%:$PSHOME:"` (which also
  tells sh, cmd and PowerShell apart) and, only when that got no shell's answer, `echo TETHER-SHELL`
  (which csh, fish and every other shell answer). A host that answers neither is remembered as a
  network device or limited shell. A host that cannot be reached is asked again later.
- To such a host Tether sends nothing but the terminal's login: `ssh -tt host` with no command, so
  the device shows its own command line. No script below runs there; monitoring, file browsing,
  uploads, session persistence and key setup are off. Downloads use classic scp (`scp -O`), and port
  forwards use the connection (`ssh -O forward`), checked with `ssh -O check`.
- If a host does not start Tether's session at all but shows something (a menu, a device that
  ignores the command), the tab is used as it is after 20 seconds instead of waiting.
- Each host's choice can be set by hand: Edit Host ▸ Shell, or the host's Monitoring menu.

## Principles

- **Nothing is installed.** Scripts are POSIX `sh` on Linux, macOS and the BSDs, and PowerShell on
  Windows. They use only standard tools: `/proc`, `ps`, `ss`/`netstat`, `lsof`, `awk`,
  `nettop` on macOS, CIM on Windows. A missing tool means less detail, never an error in your
  terminal.
- **Nothing is written on the host.** No script creates files. The only exception is the GNU screen
  settings file described under *Terminals* below, which is private and removed after 10 seconds.
  Files you transfer, and the file a save from *Edit with* replaces, are written because you asked
  for them (see *Files, transfers, keys and forwards*).
- **Nothing is left running.**
  - One-off scripts end by themselves.
  - Streams (the host status, the command watcher, traffic by process) end when Tether stops
    reading them: the connection closes and their next write fails. Each stream writes a
    heartbeat at least every 10 seconds, so this happens within seconds even when nothing changes.
    On Windows the watcher and the traffic stream also end as soon as the SSH session that started
    them is gone.
  - The traffic stream also stops the `nethogs` it started (and the `script` and `tail` helpers
    started with it).
- **One per host, not one per tab.** All terminals of a host share one command watcher and one
  command look. The host status, server sessions and traffic by process are also one per host.
- **Read-only unless you ask.** Only actions you start yourself change anything:
  - stopping a command or process,
  - service and container actions,
  - deleting a Kubernetes pod,
  - installing a key,
  - transferring files,
  - editing a file (*Edit with*): each save writes that one file back.
  Actions that need root use `sudo -n`, which never asks for a password and fails instead.
- **Everything is optional.** Turn features off in Settings ▸ Monitoring:
  - the bar below the terminal,
  - the command watcher (and how often it checks),
  - how often commands and traffic are measured,
  - the command history and its details.
- **Private tabs** (⌥⇧⌘T) still run the watcher and the looks while the tab is open, for the live
  view. Nothing about them is kept on this Mac.

## Host panel and running commands

### Host status stream
- **When:** while the host status bar or the host panel is shown, every few seconds (Settings ▸
  Monitoring ▸ Refresh).
- **Reads:** CPU, memory, load and network counters every time; disks (`df`) every 30 s and the
  GPU (nvidia-smi, rocm-smi or sysfs when present) every 10 s or so, since those tools cost more and
  what they report changes slowly; OS details once. Once per stream it also checks which of docker, podman, kubectl, k3s,
  microk8s and oc exist (`command -v`), so the Containers and Kubernetes tabs show only where they
  can work.
- **Changes:** nothing. Ends when Tether stops reading.

### Running command watcher
- **When:** while terminals to the host are online. One watcher covers all of a host's terminals.
  By default it checks every 0.5 s (Settings ▸ Monitoring ▸ Check every), and it can be turned off.
- **Reads:** the foreground process group of each terminal's shell. When that changes, it also
  reads the command line of the program in front.
  - On Linux it reads `/proc/<pid>/stat` with shell built-ins; only `sleep` runs between checks.
  - Elsewhere it runs one `ps` (and `awk`) per check for all terminals together.
  - On Windows it runs one CIM process query per second.
- **Changes:** nothing.
- **Writes back:** one line per change, plus a heartbeat every 10 s. Ends when Tether stops
  reading.
- **Why:** idle terminals then cost nothing, and commands are noticed the moment they start, even
  short ones.

### Running command look
- **When:** while a command runs in a terminal (or its details are shown). By default every
  3 s (Settings ▸ Monitoring ▸ Measure running commands every). One look covers all terminals of the
  host. Without the watcher (turned off, or not working on that host), terminals whose state is
  unknown are looked at every 5 s instead.
- **Reads, once per look and shared between terminals:**
  - all processes (`/proc/*/stat`, or `ps`) and the process tree below each shell,
  - command lines, users, CPU time, memory, threads, and disk I/O counters (`/proc/<pid>/io`),
  - sockets (`ss -tunap` or `netstat`; `lsof` on macOS and the BSDs),
  - the kernel's TCP byte counters (`ss -tinp`) or `nettop` on macOS,
  - ICMP and raw sockets (`/proc/net/icmp`, `/proc/net/raw`).
  - On Windows: `Win32_Process`, `Get-NetTCPConnection` and `Get-NetUDPEndpoint`.
- **Changes:** nothing. Ends when done.

### Traffic by process
- **When:** while the Network tab of the host panel is shown. By default every 2 s (Settings ▸
  Monitoring ▸ Sample traffic by process every).
- **Reads, the first of these that works:**
  1. `nettop` on macOS.
  2. `nethogs`, only when it is already installed and may run as root or with passwordless sudo
     for nethogs.
  3. The kernel's TCP counters (`ss -tinp`).
  4. Connections only (`netstat`; `Get-NetTCPConnection` on Windows).
- **Changes:** nothing. Ends when Tether stops reading, and stops the `nethogs` it started.
- **Suggestions:** when a tool would give more detail, the card suggests the install command for the
  host's distribution, for example `sudo apt install iproute2 nethogs`. Tether never runs it; you
  decide.

### Stop a running command
- **When:** only when you click Terminate or Kill in the Command tab, after confirming.
- **Changes:**
  - Sends TERM or KILL to the command's process group and to each of its processes, so nothing it
    started keeps running in the background.
  - Never signals the shell, the shell's group, group 1 or its own group. When those groups cannot
    be read, only the listed processes are signalled.
  - On Windows: `taskkill /T`, plus `/F` for Kill. Console programs often ignore Terminate there;
    the panel then says so, and Kill ends them.
- **Reads:** whether any of the processes are still running a second later. If some are, the panel
  tells you.

### Host name of a connection
- **When:** only when you open the details of a connection.
- **Reads:** the host's own name for the remote address (`getent`, `host`, `dscacheutil`; .NET DNS on
  Windows).
- **Changes:** nothing.

### Processes
- **When:** while the Processes tab is shown.
- **Reads:** `ps` (`Get-Process` on Windows).
- **Changes:** nothing.

### Send a signal to a process
- **When:** only when you choose Terminate, Kill, Hang Up or Interrupt in the Processes tab.
- **Changes:** sends that signal to the selected process.

### Listening ports
- **When:** while the Ports or Network tab is shown.
- **Reads:** listening sockets (`ss`, `netstat` or `lsof`).
- **Changes:** nothing.

### Connections and logins
- **When:** while the Network tab is shown, every 10 s.
- **Reads:** `who`, established TCP connections and sshd's ports.
- **Changes:** nothing.

### GPU processes
- **When:** while the GPU tab is shown.
- **Reads:** `nvidia-smi` or `rocm-smi` process lists.
- **Changes:** nothing.

### Services
- **When:** while the Services tab is shown.
- **Reads:** `systemctl`, `launchctl` or rc.d service lists.
- **Changes:** nothing.

### Start, stop or restart a service
- **When:** only when you choose it.
- **Changes:** runs that action, with `sudo -n` when needed.

### Containers
- **When:** while the Containers tab is shown.
- **Reads:** `docker ps` or `podman ps`.
- **Changes:** nothing.

### Container actions
- **When:** only when you choose start, stop, restart or logs.
- **Changes:** that action on that container.

### Server sessions
- **When:** when terminals to the host connect, then every 15 s while a window is visible. A host
  with a tab running a coding agent is looked at at the interval selected in Settings ▸ Monitoring,
  also with no window visible, so a question or a plan approval is noticed in any tab.
- **Reads:**
  - tmux and screen sessions and the program in front in each pane (`ps` is asked about the panes'
    terminals only, not every process on the host),
  - the names of coding-agent sessions (Claude Code, Codex, opencode, Cursor Agent, Gemini CLI
    and Aider), read from those tools' own files where available. No terminal transcript is read.
- **Changes:** nothing.

### Session info
- **When:** only when you click **Persistent (tmux)** or **Persistent (screen)** in the terminal
  footer.
- **Reads:** that session's creation time, attached state, window count and last activity
  (`tmux ls`, `screen -ls`, and the start time of the screen process from `ps`).
- **Changes:** nothing.

### Logs
- **When:** when you load a log in the Logs tab.
- **Reads:** `journalctl`, `/var/log` files, `log show` or the Windows event log, as chosen. With
  *Errors* or *Warnings and Errors*, the server picks those lines (journalctl `-p`, the event log's
  levels, `log show`'s errors and faults, `dmesg --level`, or the usual words in a log file's last
  200,000 lines).
- **Changes:** nothing.

### Kubernetes
- **When:** while the Kubernetes tab is shown, on hosts with kubectl, k3s, microk8s or oc.
- **Reads:** the pods of the current context.
- **Changes:** only on request: deletes a pod you chose.

## Terminals

- **Starting a terminal:**
  - A one-line `sh` program picks the persistence that exists on the host (tmux, GNU screen, or a
    plain login shell). It reports its choice and the shell's process id with a private escape
    sequence that Tether removes from the output.
  - tmux gets its own session for the tab, with its scrollback limit set on that session only
    (and `destroy-unattached off`, so a tmux.conf that ends unattached sessions does not end it).
    Your tmux settings and other sessions are not touched.
  - Coming back to a tab, the session counts as ended only when tmux says so (it answers without
    it, or no tmux server runs). A tmux that cannot be asked (another version after an upgrade, no
    tmux 3 any more) leaves the tab waiting for Reconnect, with why, instead of ending it.
  - GNU screen gets a private settings file (random name, readable only by you), removed after
    10 seconds. Tether attaches alongside any other display of the session (`screen -x -RR`),
    never pushing it out, and the settings file sets `defnonblock 5`, so a display whose
    connection died never holds the session up for the others. When screen lets go of the tab,
    `screen -ls` tells whether its session ended (`exit` in its last window: the tab ends) or only
    detached it (the tab waits for Reconnect).
  - A private tab's own session is ended when the tab closes or Tether quits: over a separate ssh
    on the shared connection (`tmux kill-session`, `screen -S <name> -X quit`), and at quit also
    through the tab itself while it is online.
  - A paused tab — suspended, waiting for you (a sign-in, Reconnect), or closed while its server
    could not be reached (*Close for Now*): once the server can be reached again,
    Tether asks quietly whether its session is still there (`tmux has-session`, then `tmux ls` to
    tell "no such session" from "could not ask"; or `screen -ls` and `grep` for its name) — without
    attaching, and never with a sign-in that asks. Only an answer from tmux or screen itself counts
    as "gone" (no tmux on the PATH, or a socket that cannot be opened, is "not known"), and it is
    asked twice, a few seconds apart, before the tab closes. Nothing is ended on the server unless
    you choose *End on Server…*.
  - The list of sessions on a server is bounded (500 sessions, 64 panes each, lines of at most
    8 KB, 4 MB in all) and what it says is shown made safe: control characters, bidirectional and
    zero-width characters are removed, and long names are cut.
  - Keys typed before the session is there (right after opening a tab) wait and are sent once it
    is: before tmux has taken over the terminal they would reach it as control-mode commands.
  - A tmux session open somewhere else as well (another computer, another terminal): tmux sizes
    its window for the client used last (`window-size latest`, its default). When that is another
    one, Tether draws the pane as tmux has it and clears the rows of the tab outside it, so no
    earlier frame is left under the live one. Typing in the tab or showing it again sizes the
    window for this tab (`select-window` on the pane's own window, which changes nothing else);
    output and the terminal's own reports never do, so two computers showing one session do not
    take the window from each other. What was printed while away is added as before.
- **No tmux or screen:** once per server, ever, a strip under the tab says that shells there end
  with the connection, with *How to Install…*; the footer offers *Keep Shells Running…* too. Only when you open it, a short
  script asks which package manager there is (`command -v` for brew, apt-get, dnf, yum, zypper,
  apk, pacman and others), the account's id and whether `sudo` exists, and the matching install
  command is shown. *Type in Terminal* types it at the prompt without pressing Return: you run it,
  Tether installs nothing.
- **Windows:** the tab runs PowerShell with `-EncodedCommand`. The command contains a random tag as
  a comment, so the watcher and the look can find that PowerShell later.
- **Latency:** without tmux, an empty command (`:`) is timed now and then over the shared connection.

## Files, transfers, keys and forwards

- **File manager:**
  - Lists folders with `find`, `stat` or `ls` (PowerShell on Windows). A folder that is not there
    (any more) is told apart from one that cannot be opened (`[ -e ]`, and whether the folder
    above it can be looked into). For a folder remembered from before, or the one shown being
    deleted, a short loop of `dirname` and `cd` finds the nearest folder that is there (the home
    folder if none is; `Split-Path` and `Test-Path` on Windows) — it only reads.
  - *Browse Files Here* (⌘E) and *Open File Manager Window* (⌥⌘O) resolve the terminal's live
    working directory first: in tmux via `#{pane_current_path}`, and in plain POSIX shells via a
    short read-only check (`ps -o tpgid=`, `readlink /proc/<pid>/cwd`, or `lsof -a -d cwd`) falling
    back to the shell's own PID or the last OSC 7 report — nothing is written.
  - When *Expand folders inline in the file browser* is enabled (Settings ▸ General; off by default),
    a folder opened in the list (one click or →) is listed once, read-only, with the same
    `find`/`stat` or `ls` (PowerShell on Windows) as the folder shown; its contents appear below it,
    indented, and are listed again when the folder shown is refreshed, and once more (quietly,
    keeping what was shown until the answer lands) when it is opened from a listing cached before.
    Browsing into a folder (double-click, Return or ⌘↓) also counts as listing it, so its row shows
    a chevron when you come back to its parent. Dragging onto any folder row (expanded or collapsed)
    or onto items inside an expanded subfolder targets that subfolder directly: on the same server
    the rows are moved there (`mv`; `Move-Item` on Windows), and a folder is never dropped into
    itself or one of its descendants. Nothing is written for listing or expanding.
  - Creates, renames, moves or deletes only what you ask for. **New Folder** and **New File** make
    one empty item in the folder shown (or in the folder chosen by the context menu), only under a
    name that is free (`[ -e ]` / `[ -L ]`, `Test-Path` on Windows), with `mkdir` and `: >`
    (`New-Item` on Windows); a name that is taken is refused and what has it is left as it was.
    **Duplicate** copies each selected item beside it (`cp -R -p`, `Copy-Item -Recurse` on Windows)
    under the next free name such as `report-1.pdf` — like a paste into the folder it came from,
    nothing is replaced.
  - Paste (⌘V) of items copied on the same server copies them there with `cp -R -p` (or moves them
    with `mv`, *Move Here*), never into themselves (PowerShell's `Copy-Item` / `Move-Item` on
    Windows). Dragging rows onto another folder on the same server moves them there with `mv`
    (`Move-Item` on Windows) — nothing is copied; a folder is never moved into itself or a
    descendant, and a drop back into its own folder does nothing. Dropping rows on another
    server's file manager downloads and uploads them as a copy, as any paste from another server.
    Items copied on another server are downloaded to this Mac, uploaded as any upload, and the
    temporary copy on the Mac is removed. Before anything is written, one short look (`[ -e ]` /
    `[ -L ]`, `Test-Path` on Windows) says which of those names are already in the folder.
  - Names that are taken are asked about, for a paste or a drop: **Overwrite**, **Skip** or
    **Rename** (the free name `name-1.ext`, as before). Overwrite first copies (or moves) every
    item to a free name, then puts each complete copy in place with one `mv` (`Move-Item` on
    Windows) at the end. A copy that fails before the swap leaves what was there untouched; a folder
    being overwritten is removed whole just before its swap, because a folder cannot be renamed
    over another one. Rename (or a paste or drop with no taken name) never replaces anything.
  - **Edit with** is the other place a file is replaced: the file you chose to edit is replaced —
    but only by the fully uploaded copy, swapped in with one `mv` (`Move-Item` on Windows) under a
    hidden `.tether-edit-…` name beside it, so a failed or interrupted save leaves the server's
    file as it was. On POSIX the file keeps its permissions, and a symbolic link is followed (what
    it points to is replaced, not the link).
  - Search (the search field, ↩): only reads. `find` from the folder shown downwards with `-iname`
    (a name containing the text, or a pattern such as `*.log`), or `find … -print | xargs grep -l -i -F`
    for files up to 20 MB containing the text; details come from GNU `find -printf`, else `stat`.
    Hidden folders are not entered unless hidden files are shown, `/proc`, `/sys`, `/dev` and `/run`
    are skipped when searching from `/`, and it stops after 1,000 matches (`head`), after two
    minutes, or when you press Stop (the ssh ends, so the commands on the server stop with it).
    Windows: `Get-ChildItem -Recurse` with `-like`, or `Select-String -SimpleMatch`.
- **Transfers:** use `scp`, or a `tar` stream for many files (unpacked by `tar` on the host). The
  stream may be compressed with a program the host already has (`zstd`, `lz4`, `gzip`, `xz` or
  `bzip2`: each is tried by compressing and uncompressing one byte, in one short look before a packed
  transfer that also asks `command -v tar`, the number of processors (`getconf`, `nproc` or `sysctl`)
  and the load (`/proc/loadavg` or `sysctl`); kept for five minutes, asked again after a compressed
  transfer failed. A host without tar gets the files one by one with `scp`. When the compressing end
  is slow (two cores or fewer, or busy), automatic compression uses `lz4` or none, and a method
  chosen in Settings asks first for large transfers. The unpacking script reports where it is
  (`@@stage` lines on its error output), which also lets it notice that Tether went away and stop;
  a destination folder it made is removed again (`rmdir`, only when empty) if nothing arrived). They write only the
  files you transfer. Right before each upload its name is checked to be still free (a short `sh`
  script; the next free `name-1.ext` is used when it was taken). Single regular files uploaded via
  `scp` to POSIX servers are written to a hidden `.tether-upload-…` temporary file beside the
  destination first; once `scp` finishes, a short `sh` script (`stat`/`wc -c`) verifies the exact
  byte count matches the local file before moving it into place (`ln` + `rm`, falling back to `mv`
  only while the destination name is still free — never overwriting). On a size mismatch, failure,
  stall or cancellation, that temporary file is removed (`rm -f -- <that path>`) and the final name
  is never left half written; for directories or Windows hosts, a partial file is removed with
  `rm -rf -- <that path>` (`Remove-Item` on Windows). A packed upload unpacks into a hidden `.tether-transfer-…` folder that its script removes
  when the stream ends, however it ends; the stream's last member is an empty `.tether-end-…` mark,
  and nothing is moved into place unless it arrived. Items take their final names only while they
  are free (`mkdir` for a folder, `ln` for a file, both failing when the name exists), never
  replacing or writing into anything; after a cancel or failure Tether also removes that one
  folder (`rm -rf` of exactly that name, refused for any other). When Tether quits during a transfer,
  these removals are sent through a last ssh that asks nothing (`BatchMode`; not to Windows hosts,
  where a partial file is then left); nothing else is touched.
  Counting a folder to download runs `find` (and `du` where `find` cannot print sizes).
- **Key setup:** appends your public key to `~/.ssh/authorized_keys` (on Windows, also
  `administrators_authorized_keys` for administrators). Only when you ask, and only if the key is not
  there yet. Then one login with that key alone (`exit`, nothing else) checks that it works; a
  key's passphrase is given to ssh through Tether's askpass, never on a command line.
- **Port forwards:** handled by `ssh` itself. No command runs on the host.

## What stays on this Mac

The command history stays on this Mac:

- **Where:** `~/Library/Application Support/Tether/Command History`.
- **Format:** compressed, and encrypted when recordings are.
- **Limits:** kept for 90 days and up to 50 MB by default. Commands still running are never removed.
- **Masking:** secrets in command lines are masked before anything is kept.

## Limits worth knowing

- Commands shorter than the watcher's check interval (0.5 s by default) are not seen.
- A command that ends before it is measured is kept with its command line and duration only.
- Network speed per connection:
  - Linux: TCP only, kernel 4.1 or later, and one's own processes unless the user is root.
  - macOS: TCP and UDP, through nettop.
  - Windows: connections are listed, but without speeds.
- ICMP (ping and similar) is not counted in bytes on any system. Its target is shown from the
  socket list or, where the system shows no socket (Windows), from the command line.
