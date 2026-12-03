<div align="center">
  <img src="data/icons/de.magynhard.DiskView.svg" width="96" height="96" alt="Disk View icon">
</div>

# Disk View

[![GitHub Release](https://img.shields.io/github/v/release/magynhard/disk-view.cr?style=plastic&color=blue&label=GitHub&logo=github)](https://github.com/magynhard/disk-view.cr/releases)
[![Crystal](https://img.shields.io/badge/_-Crystal-Sub?style=plastic&color=gray&logo=crystal&logoColor=white)](https://crystal-lang.org/)
[![GTK](https://img.shields.io/badge/_-GTK4-Sub?style=plastic&color=gray&logo=gtk&logoColor=green)](https://www.gtk.org/)
[![libadwaita](https://img.shields.io/badge/_-libadwaita-Sub?style=plastic&color=gray&logo=gnome&logoColor=white)](https://gnome.pages.gitlab.gnome.org/libadwaita/)
[![Linux](https://img.shields.io/badge/_-Linux-Sub?style=plastic&color=gray&logo=linux&logoColor=white)](#requirements)
[![License: MIT](https://img.shields.io/badge/License-MIT-gold.svg?style=plastic&logo=mit)](LICENSE)

A small GTK4/libadwaita application written in Crystal for Linux.
The interface follows your system language. Disk usage is displayed using
native horizontal GTK progress bars.

> If all you want is a quick, simple overview of your drives and how much space
> you're using, Disk View is for you.

![Disk View showing drive groups and disk usage in dark mode](doc/screenshot.png)

## Features

- Mounted local filesystems and common network mounts, including total, used,
  available and reserved space when reported by the filesystem.
- Unmounted disks and partitions, including their capacity. Usage becomes
  available after mounting a filesystem using its mount button or another app.
- Mount/unmount buttons on each partition and a collective button per drive.
  A mixed drive mounts its remaining eligible filesystems; when all are mounted,
  the collective action unmounts them. Operations run asynchronously in sequence.
- Filesystem types and volume labels from the udev cache, including unmounted
  NTFS/exFAT/FAT volumes. Windows data, Microsoft reserved (MSR), recovery and EFI
  partitions are identified by their partition types. BitLocker containers are
  marked locked or mapped.
- Drive connection labels (SATA, NVMe, USB and SD/MMC) when identified, with
  SSD/HDD media where reported by the kernel. USB devices and SD/MMC media show
  only their connection because their rotational flags can be unreliable.
- Compact drive groups (`sda`, `sdb`, NVMe, etc.) with indented partitions,
  physical drive capacity and aggregated filesystem usage. Partial totals are
  explicitly marked when some partitions cannot be measured.
- Native Adwaita expander rows start collapsed. Click a drive to reveal its
  partitions; your expansion choices are preserved across refreshes in the
  current session.
- Bind mounts and subvolumes of the same filesystem are grouped together.
- Linked GiB/GB toggle buttons next to the content heading switch between binary
  (base 1024) and decimal (base 1000) sizes. All capacities, usage figures and
  tooltips update immediately without rescanning drives or collapsing expanded
  groups. Decimal units (GB) are the default; the last selected unit is saved
  automatically and restored on the next launch.
- Automatic refresh every 15 seconds and a manual refresh button.
- Light and dark appearance follow the system preference, including live changes,
  using libadwaita's default color scheme.
- Asynchronous filesystem queries so slow network mounts do not block the UI.
- Runs as a normal desktop application. Mount/unmount requests use UDisks2 and
  the system's polkit authorization dialog.
- Original scalable application icon, desktop launcher and an Adwaita About
  dialog with author, version and license information.
- English, German, French, Spanish, Simplified Chinese, Russian, Italian,
  Polish, Korean and Japanese translations, selected using your system locale.

## Requirements

Linux and a graphical session. Mount/unmount actions additionally require
UDisks2, a system D-Bus and a desktop polkit authentication agent. Discovery and
usage display work without UDisks2.

## Install

### Install Flatpak from the signed repository

Available for x86_64 and ARM64. Both methods below let you receive updates
through a compatible software manager or `flatpak update`, without downloading
each release manually.

The Flatpak requires Flatpak 1.17 or newer and the GNOME 51 runtime from Flathub.
After installation, open **Disk View** from your applications menu.

#### Using a software manager

1. Right-click the [Disk View `.flatpakref` link](https://flatpak.magynhard.de/disk-view/de.magynhard.DiskView.flatpakref)
   and choose **Save Link As…**.
2. Double-click the saved file in your file manager and select **Install**.
   You need a software manager with Flatpak support, such as GNOME Software
   with its Flatpak plugin.

#### Using the terminal

```sh
flatpak install --user --from https://flatpak.magynhard.de/disk-view/de.magynhard.DiskView.flatpakref
```

### Install standalone packages

Download the Linux x86_64 AppImage or standalone x86_64 / ARM64 Flatpak bundle from
[GitHub Releases](https://github.com/magynhard/disk-view.cr/releases). All packages
include all 44 application languages and have separate SHA-256 files.

The AppImage bundles GTK4, libadwaita and the other application libraries. It
requires glibc 2.39 or newer and supports built-in in-place updates (with SHA-256
verification) from the main menu or via `--self-update --yes`. Make the downloaded
file executable and run it:

```sh
chmod +x Disk_View-VERSION-x86_64.AppImage
./Disk_View-VERSION-x86_64.AppImage
```

Replace `VERSION` with the downloaded version. If FUSE is unavailable, append
`--appimage-extract-and-run` to the run command.

The standalone Flatpak bundle requires Flatpak 1.17 or newer and the GNOME Platform 51
runtime (it does not receive automatic updates from the signed repository):

```sh
flatpak remote-add --user --if-not-exists flathub https://flathub.org/repo/flathub.flatpakrepo
flatpak install --user flathub org.gnome.Platform//51
flatpak install --user Disk_View-VERSION-x86_64.flatpak
flatpak run de.magynhard.DiskView
```

For building and installing from source, see [Contributing](CONTRIBUTING.md).

## Usage

Use the header-bar menu for **Refresh**, **Check for Updates**, **About Disk View**
and **Close**. In AppImage builds, Disk View checks GitHub Releases automatically
at most once every 24 hours and can download, SHA-256-verify and replace itself in
place. In Flatpak builds, **Check for Updates** opens GNOME Software or Discover on
Disk View's page when available. Keyboard shortcuts: `Ctrl+R` to refresh, `F1` for
About, and `Ctrl+W` to close.

Command-line options (run without a graphical session and never mount, unmount
or request elevated privileges):

```sh
disk-view --help
disk-view --version
disk-view --summary
disk-view --details
disk-view --details --format=json
disk-view --details --units=gib
disk-view --check-update
disk-view --check-update --format=json
disk-view --self-update --yes
```

For Flatpak, use `flatpak run de.magynhard.DiskView` in place of `disk-view` and
pass the options after the application ID. `--summary` prints a compact overview
of drives and network/other filesystems; `--details` includes every partition,
volume label, partition role, mount point and usage breakdown. Reports use
English plain text by default (`--format=text`, decimal GB units unless
`--units=gib` is set); `--format=json` emits machine-readable byte counts with
`schema_version`.

The GiB/GB buttons next to the content heading select the size units. The choice
is stored in `$XDG_CONFIG_HOME/disk-view/size-unit`, or
`~/.config/disk-view/size-unit` when `XDG_CONFIG_HOME` is unset. Flatpak uses its
own application configuration directory automatically.

The play/eject buttons mount and unmount filesystems. Reserved partitions, locked
encrypted containers, swap, mapped backing devices and running system mounts
such as `/` and `/boot/efi` are excluded. Current mount points are rechecked via UDisks
before each operation. Busy filesystems fail normally; no forced unmount is used.
Other mount buttons are disabled while a batch is running. The view refreshes
after completion, preserving expanded groups. If one operation fails, remaining
operations are attempted and the individual failures are shown; completed
operations are not rolled back. Closing the window or dismissing a polkit
authorization dialog stops subsequent requests.

## Translations

GNU gettext selects the interface language at startup using `LANGUAGE`,
`LC_ALL`, `LC_MESSAGES` and `LANG`. Unsupported languages fall back to English;
the `C` and `POSIX` locales use English. The requested system locale must be
installed on the machine. GTK/Adwaita also use their own system translations.

## Scope

Discovery uses `/proc/self/mountinfo`, `/proc/swaps`, `/sys/class/block` and
libudev cached device properties. Metadata is read without mounting, unlocking
or directly probing drives. If udev has no cached identification data, the
application still lists devices using sysfs and mounted-filesystem information.
NTFS drivers such as `ntfs3` and `ntfs-3g`/`fuseblk` are displayed as NTFS when
identified; disk usage is read through the existing mount, just like for Linux
filesystems. Drive letters such as `C:` are Windows configuration, not inferred
from NTFS or partition labels. Filesystem-less MSR partitions are excluded from
usage totals; unmounted data and recovery partitions remain explicitly unknown.
Pseudo-filesystems, RAM disks and loop/Snap images are hidden. Partitions are
grouped using sysfs parent relationships, with numeric partition ordering.
Mapped devices (LVM, RAID, encryption) form separate groups; their underlying
partitions are identified as in use, without attributing the mapped filesystem's
usage to a physical device. Filesystem capacities larger than their backing
partition are excluded from drive totals to avoid counting an entire storage
pool as one disk's usage. A drive's percentage uses its physical capacity;
unpartitioned capacity is not counted as available filesystem space. Unknown
partition usage is never counted as free space.
Only filesystems visible in the application's mount namespace can be listed.
Capacity and occupancy are filesystem values, not directory-size estimates.
The application does not scan directory trees, modify partitions, unlock encrypted
containers or power off drives. Mount/unmount operations happen only after clicking
the corresponding action button and use the system's standard authorization.

## Author and license

Created by [Matthäus J. N. Beyrle](https://github.com/magynhard).
Released under the [MIT License](LICENSE). The application icon is original
SVG artwork distributed under the same license.
