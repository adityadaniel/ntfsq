# NTFSQ

NTFSQ is a menu bar app that lets your Mac write to NTFS disks, such as drives
formatted on Windows.

On its own, macOS can only read NTFS. When you click **Enable Writing**, NTFSQ
unmounts the read-only copy macOS made and mounts the disk again in read-write mode.
The read-write mount uses [anylinuxfs](https://github.com/nohajc/anylinuxfs), a free
driver that runs the Linux `ntfs-3g` driver inside a small virtual machine. NTFSQ is
not a file system itself. It only drives anylinuxfs and `diskutil`.

Requirements: a Mac with Apple Silicon, macOS 15 or later, and
[Homebrew](https://brew.sh).

## 1. Install the driver (one time)

Open Terminal and run these commands:

```sh
brew tap nohajc/anylinuxfs
brew trust --formula nohajc/anylinuxfs/anylinuxfs
brew install nohajc/anylinuxfs/anylinuxfs
anylinuxfs init
```

- Run `anylinuxfs init` **without** `sudo`. It downloads the small Linux system
  that anylinuxfs uses, so it needs an internet connection and takes a minute or two.
- If anything is missing, NTFSQ's menu lists it with the command that fixes it and a
  Copy button. NTFSQ checks again each time you open the menu, so you don't have to
  restart it after installing.
- After a `brew upgrade` of anylinuxfs, NTFSQ may ask you to run `anylinuxfs init`
  again.

## 2. Build NTFSQ

You need Xcode and [xcodegen](https://github.com/yonaskolb/XcodeGen)
(`brew install xcodegen`). From the repository folder, run:

```sh
scripts/build-app.sh
```

It creates two files:

- `dist/NTFSQ.app`: the app. You can move it to `/Applications` if you like.
- `dist/ntfsq-cli`: a command-line tool for testing (see below).

The app is ad-hoc signed. That means it runs on the Mac that built it, but it is not
notarized for distribution.

## 3. Use it

NTFSQ adds a drive icon to the menu bar. It has no Dock icon and no window. Click the
icon to see every connected NTFS volume, its size, and its state: **Read-only**,
**Read & Write**, **Not mounted** or **In use**.

**In use** ("Finishing writes — don't unplug") means the driver still has the disk
but NTFSQ cannot show it as writable. Usually the driver is still writing after an
eject. It can also mean the driver's mount belongs to an earlier connection of the
disk, or to a mount NTFSQ did not make. Don't unplug the disk and don't start anything
on it until the state changes. NTFSQ checks every few seconds. If the state stays,
run `anylinuxfs status` in Terminal.

- **Enable Writing** mounts the volume read-write. macOS asks for your administrator
  password.
- **Make Read-Only** unmounts the writable copy and lets macOS mount the disk
  read-only again.
- **Show in Finder** opens the volume.
- **Eject** unmounts every volume on that disk and ejects it. When you see
  "… was ejected. You can disconnect it now.", it is safe to unplug.
- **Enable writing automatically when a disk is connected** is off by default. When
  it is on, NTFSQ tries once to make each newly connected disk writable. You are asked
  for your password each time.

If you eject or unmount a writable disk from Finder instead, NTFSQ shows the change
within a few seconds. While a disk is writable or in use, it checks the driver every
few seconds.

### Why the password prompt?

Only the administrator account can open a disk directly. NTFSQ uses the standard
macOS administrator dialog to run one command as administrator: the anylinuxfs mount
command. Everything else runs as your own user. That includes the driver's virtual
machine, its logs, unmounting the read-only copy, restoring it, and ejecting.

There is one exception. If unmounting the writable copy as your user fails for a
reason other than "in use", NTFSQ retries once as administrator. That can bring up
one prompt during Make Read-Only or Eject. If you cancel the prompt, nothing changes.

## Keeping your data safe

- **Hibernated or unclean disks are refused.** A disk can be left in an unsafe state
  in two ways: Windows hibernated it (Fast Startup), or it was unplugged without being
  ejected. In both cases NTFSQ undoes the mount and puts the disk back to read-only.
  It then shows an error that explains what to do, such as shutting Windows down fully
  or running `chkdsk /f` on Windows.
  NTFSQ never forces a mount, never repairs the disk, never clears its journal and
  never removes the Windows hibernation file. The driver is started with ntfs-3g's
  `norecover` option for this reason.
- **Always eject before unplugging.** Wait for the "You can disconnect it now"
  message. Pulling out a writable disk without ejecting can lose data and leaves the
  disk unclean, so NTFSQ will then refuse to make it writable.
- **Disks stay writable after you quit NTFSQ.** The writable mount belongs to the
  anylinuxfs virtual machine, not to the app. So quitting NTFSQ does not unmount it.
  The menu reminds you of this while a disk is writable. Before you unplug the disk,
  open NTFSQ again and eject it there. NTFSQ waits until the driver has finished
  writing.
- **Files in use are never forced closed.** If an app has files open on the disk,
  Make Read-Only and Eject stop and tell you to quit that app first.
- **Eject before you sleep the Mac.** Writes to a writable disk go through a network
  mount to the driver's virtual machine. If the Mac sleeps in the middle of a copy,
  apps can get errors and you can end up with partial files. Eject writable disks
  before putting the Mac to sleep for long.
- **The driver runs as administrator from files your account owns.** When you enable
  writing, macOS runs the Homebrew-installed `anylinuxfs` as administrator. That
  program, and the settings it reads (`~/.anylinuxfs`, `/opt/homebrew/etc/anylinuxfs.toml`),
  can be changed by any program running under your account, not only by an
  administrator. So anything that can tamper with your Homebrew files can get
  administrator access the next time you enable writing. This is the same trust you
  already give Homebrew whenever you use `sudo` with something it installed.

## Known limitations

- **Slower than a native driver.** Writes go through a Linux virtual machine and a
  network file system (NFS) mount, and enabling writing takes several seconds while
  the virtual machine starts.
- **Apple Silicon only.** NTFSQ looks for anylinuxfs at `/opt/homebrew/bin`.
- **macOS leaves `._` files on the disk.** When you copy files to a writable disk,
  macOS stores its own metadata in small companion files such as `._photo.jpg`. They
  are hidden on a Mac but visible on Windows, and are safe to delete there.
- **Some volume names are refused.** NTFSQ won't enable writing on a volume whose
  name contains `$`, `` ` ``, `"`, `\` or a control character. Rename the volume
  first, on Windows or with Disk Utility.
- **A disk pulled while writable stays "In use" after you plug it back in**, until the
  driver's old mount is gone. To clear it, run `anylinuxfs stop` with the disk's
  device in Terminal (for example `anylinuxfs stop /dev/disk4s1`), or restart the Mac.
- **NTFSQ remembers which writable mounts it made** in
  `~/Library/Application Support/NTFSQ/mounts.json`. A writable mount made by hand
  with `anylinuxfs`, or by an older NTFSQ, shows as "In use", not "Read & Write".
- **One password prompt every time you enable writing.** NTFSQ installs no helper or
  background service that could remember the permission.
- **Automatic enable is limited to newly connected disks that macOS mounts
  read-only.** It does not act on:
  - disks that were already connected when NTFSQ started;
  - disks that were already connected when you switched the setting on;
  - a new disk that macOS leaves unmounted (shown as "Not mounted").

  For those, click **Enable Writing** yourself. NTFSQ tries automatically at most
  once per connection. If that attempt fails or you cancel it, it does not retry
  until the disk is reconnected.

## Command-line tool

`dist/ntfsq-cli` uses the same code as the app. It is meant for testing from
Terminal:

```sh
dist/ntfsq-cli status             # is the driver ready? what is missing?
dist/ntfsq-cli list [--json]      # NTFS volumes, access and mount point
dist/ntfsq-cli mounts             # the raw macOS mount table
dist/ntfsq-cli watch              # print volume changes until Control-C
dist/ntfsq-cli enable disk4s1     # make a volume writable (asks for your password)
dist/ntfsq-cli readonly disk4s1   # back to read-only
dist/ntfsq-cli eject disk4s1      # unmount and eject the whole disk
```

Exit status is 0 on success, 1 if the operation failed, and 2 for a usage error.
`status` exits 1 when a driver component is missing.

## Uninstall

1. Eject any writable NTFS disk, then choose **Quit NTFSQ** in the menu.
2. Delete `NTFSQ.app`.
3. Optional: remove the saved setting with `defaults delete dev.ntfsq.app`, and the
   mount records with `rm -rf ~/Library/Application\ Support/NTFSQ`.
4. Optional: remove the driver with `brew uninstall nohajc/anylinuxfs/anylinuxfs`
   and `brew untap nohajc/anylinuxfs`. Then delete its Linux system with
   `rm -rf ~/.anylinuxfs`.
