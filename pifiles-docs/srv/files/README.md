# /srv/files (the USB flash drive)

Your files, and nothing else. The USB drive's ext4 partition is mounted here by UUID
(see etc/fstab.pifiles-line) and mounts automatically when plugged in
(etc/udev/rules.d/99-pifiles-automount.rules).

When the drive is unplugged this is an empty folder on the microSD card. PiFiles
refuses to save anything then, so nothing lands on the microSD by mistake.
