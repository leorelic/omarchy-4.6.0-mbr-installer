# Omarchy 4.6.0 MBR Installer
This script will allow you to fully install Omarchy 4.6.0 ISO onto an MBR drive partition.

The actual Omarchy installer doesn't allow Free disk space installation on a partition if your drive is not GPT, This script tries to take MBR into consideration, does the necessary region/formatting/bootloader & user creation work then hands off the data onto Omarchy's own installer script to finish the installation.

## How to use and what you need
Currently you need TWO USB drives for this.

Download the installer.sh script

Download the latest Arch Linux ISO (you need to boot into its live environment) and Omarchy 4.6.0 Linux ISO (currently this script only supports 4.6.0)

Flash Arch Linux into one of your USB drives, then put Omarchy's ISO and the installer.sh in the root of your second USB drive

Boot into Arch live terminal, Connect to internet and then connect and mount the second USB (i suggest mounting it into /mnt/usb2)

After its mounted, run the installer.sh script (example : /mnt/usb2/installer.sh) and you will be greeted with the Installer Panel

From there it will automatically locate the ISO next to the script (has to be named omarchy-4.6.0-x86.iso) and will check if all of its tools are available. Proceed with the install and once it is finished you will be back at the terminal, from there you can reboot and go to your freshly installed Omarchy 4.6.0 system

# Bugs and issues
1. Currently only Limine install has been tested, GRUB testing remains.
2. Upgrading to Omarchy 4.6.1 is possible after install, however in my case it broke the Limine's bootloader graphical splash (you can still press ESC key if your screen goes to black during boot and enter your OS's password to boot into Omarchy just fine) it doesn't break the OS itself, only that.
3. Because Omarchy uses Wayland, it might not be super compatible with every machine depending on their age, So try to force those apps into x11 when needed.

# Credits
OpenAI/ChatGPT/Codex for doing all the heavy lifting for this script.

Omarchy Linux Team. This wouldn't be possible without their work.
