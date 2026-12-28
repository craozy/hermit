# shellcheck shell=bash
# Perfil base. Los otros perfiles parten de este.
# shellcheck disable=SC2034
DISTRO_ID="arch"
DISTRO_NAME="Arch Linux"
DISTRO_DESC="base mínima, vos armás el resto"
DISTRO_READY=1   # el instalador ya lo sabe instalar de punta a punta
BASE_PKGS=(base linux linux-firmware networkmanager sudo limine efibootmgr)

pre_install() { :; }   # en la RAM, antes de pacstrap

post_install() {       # dentro de arch-chroot /mnt
  systemctl enable NetworkManager
}

kernel_files() { echo "vmlinuz-linux initramfs-linux.img"; }
