#!/bin/bash

set -e -o pipefail
set -x

source config.sh

# check if all required variables are set
function check_vars {
  local missing=0

  # Required arrays / variables
  [[ -z "${INSTALL_DISKS[*]}" ]] && echo "ERROR: INSTALL_DISKS is not set" && missing=1
  [[ -z "$INSTALL_INTERFACE" ]] && echo "ERROR: INSTALL_INTERFACE is not set" && missing=1
  [[ -z "$INSTALL_HOSTNAME" ]] && echo "ERROR: INSTALL_HOSTNAME is not set" && missing=1
  # [[ -z "${INSTALL_ZFS_VDEV_TYPE:+y}" ]] && echo "ERROR: INSTALL_ZFS_VDEV_TYPE is not set" && missing=1
  [[ -z "$INSTALL_SSH_KEY" ]] && echo "ERROR: INSTALL_SSH_KEY is not set" && missing=1
  [[ -z "$INSTALL_DROPBEAR_IP" ]] && echo "ERROR: INSTALL_DROPBEAR_IP is not set" && missing=1
  [[ -z "$INSTALL_PASSPHRASE" ]] && echo "ERROR: INSTALL_PASSHPHRASE is not set" && missing=1

  if [[ $missing -eq 1 ]]; then
    echo "One or more required variables are missing. Exiting."
    exit 1
  fi

  # Optional: sanity checks on disk paths
  for disk in "${INSTALL_DISKS[@]}"; do
    if [[ ! -b "$disk" ]]; then
      echo "ERROR: Disk $disk does not exist or is not a block device"
      missing=1
    fi
  done

  if [[ $missing -eq 1 ]]; then
    exit 1
  fi
}

# install packages required for the install
# prepare ssh & swap
function setup_install_env {
  # install packages
  sed -i 's/main/main contrib/g' /etc/apt/sources.list
  apt update
  apt install -y --no-install-recommends \
    openssh-server nano ca-certificates \
    linux-headers-generic \
    linux-headers-amd64 \
    dkms zfs-dkms zfsutils-linux \
    debootstrap gdisk \
    curl dosfstools

  # make sure ssh is running
  systemctl restart ssh

  # disable swap
  swapoff --all
}

# partition disks
function partition {
  for disk in "${INSTALL_DISKS[@]}"; do
    # wipe all partitions on the disk
    wipefs -fa       "$disk"
    blkdiscard -f    "$disk"
    sgdisk --zap-all "$disk"
    partprobe        "$disk"
    # bios boot
    sgdisk -a1 -n1:24K:+1000K -t1:EF02 "$disk"
    # uefi boot
    sgdisk     -n2:1M:+512M   -t2:EF00 "$disk"
    # bpool
    sgdisk     -n3:0:+1G      -t3:BF01 "$disk"
    # rpool
    sgdisk     -n4:0:0        -t4:BF00 "$disk"

    # wait for partitions to appear
    udevadm settle
    until ls ${disk}-part{1,2,3,4}; do
      sleep 1
    done
  done
}

# format the disks, create datasets
function format {
  # boot pool
  zpool create \
    -o ashift=12 \
    -o autotrim=on \
    -o compatibility=grub2 \
    -o cachefile=/etc/zfs/zpool.cache \
    -O devices=off \
    -O acltype=posixacl -O xattr=sa \
    -O compression=lz4 \
    -O normalization=formD \
    -O relatime=on \
    -O canmount=off -O mountpoint=/boot -R /mnt \
    bpool $INSTALL_ZFS_VDEV_TYPE "${INSTALL_DISKS[@]/%/-part3}"

  # root pool
  echo "$INSTALL_PASSPHRASE" | zpool create \
    -o ashift=12 \
    -o autotrim=on \
    -O encryption=on -O keylocation=prompt -O keyformat=passphrase \
    -O acltype=posixacl -O xattr=sa -O dnodesize=auto \
    -O compression=lz4 \
    -O normalization=formD \
    -O relatime=on \
    -O canmount=off -O mountpoint=/ -R /mnt \
    rpool $INSTALL_ZFS_VDEV_TYPE "${INSTALL_DISKS[@]/%/-part4}"

  zfs create -o canmount=off -o mountpoint=none rpool/ROOT
  zfs create -o canmount=off -o mountpoint=none bpool/BOOT

  zfs create -o canmount=noauto -o mountpoint=/ rpool/ROOT/debian
  zfs mount rpool/ROOT/debian

  zfs create -o mountpoint=/boot bpool/BOOT/debian

  zfs create                     rpool/home
  zfs create -o mountpoint=/root rpool/home/root
  chmod 700 /mnt/root

  zfs create -o canmount=off     rpool/var
  zfs create -o canmount=off     rpool/var/lib
  zfs create                     rpool/var/lib/nfs
  zfs create                     rpool/var/log
  zfs create                     rpool/var/spool
  zfs create                     rpool/var/cache

  zfs create -o canmount=off     rpool/etc

  zfs create -o canmount=off     rpool/usr
  zfs create                     rpool/usr/local
}

# install the base debian system
function install_base {
  mkdir /mnt/run
  mount -t tmpfs tmpfs /mnt/run
  mkdir /mnt/run/lock

  debootstrap trixie /mnt

  mkdir /mnt/etc/zfs
  cp /etc/zfs/zpool.cache /mnt/etc/zfs/
}

# configure basic networking for the new system
function network {
  hostname "$INSTALL_HOSTNAME"
  hostname > /mnt/etc/hostname
  cat >/mnt/etc/hosts <<EOF
127.0.0.1 localhost $INSTALL_HOSTNAME
::1             localhost ip6-localhost ip6-loopback
fe00::0         ip6-localnet
ff00::0         ip6-mcastprefix
ff02::1         ip6-allnodes
ff02::2         ip6-allrouters
EOF

  # dhcp on the desired interface
  cat >"/mnt/etc/network/interfaces.d/$INSTALL_INTERFACE" <<EOF
auto $INSTALL_INTERFACE
iface $INSTALL_INTERFACE inet dhcp
EOF
}

# mount required volumes for the new system
function prep_chroot {
  mount --make-private --rbind /dev  /mnt/dev
  mount --make-private --rbind /proc /mnt/proc
  mount --make-private --rbind /sys  /mnt/sys
}

# run a command in the new system
function chroot_run {
  local cmd="set -ex -o pipefail; $1"
  chroot /mnt bash --login -c "$cmd"
}

# configure apt repositories to be used in the new system
function configure_apt {
  cat >/mnt/etc/apt/sources.list <<EOF
deb http://deb.debian.org/debian trixie main contrib non-free-firmware
deb-src http://deb.debian.org/debian trixie main contrib non-free-firmware

deb http://deb.debian.org/debian-security trixie-security main contrib non-free-firmware
deb-src http://deb.debian.org/debian-security trixie-security main contrib non-free-firmware

deb http://deb.debian.org/debian trixie-updates main contrib non-free-firmware
deb-src http://deb.debian.org/debian trixie-updates main contrib non-free-firmware
EOF
}

# install additional packages for the new system
function post_install_packages {
  configure_apt
  chroot_run "apt update"
  chroot_run "apt install --yes console-setup locales popularity-contest sudo dbus"
  chroot_run "systemctl enable dbus"
  chroot_run "export DEBIAN_FRONTEND=noninteractive; dpkg-reconfigure locales tzdata keyboard-configuration console-setup"
  chroot_run "apt install --yes dpkg-dev linux-headers-generic linux-headers-amd64 dkms zfs-dkms zfsutils-linux linux-image-generic"
  chroot_run "apt install --yes zfs-initramfs"
  chroot_run "echo REMAKE_INITRD=yes > /etc/dkms/zfs.conf"
  chroot_run "apt install systemd-timesyncd"
}

# format the boot partition which will hold grub
function format_boot {
  mkdosfs -F 32 -s 1 -n EFI "${INSTALL_DISKS[0]}-part2"
  local diskuuid="/dev/disk/by-uuid/$(blkid -s UUID -o value ${INSTALL_DISKS[0]}-part2)"
  echo "$diskuuid /boot/efi vfat defaults 0 0" >> /mnt/etc/fstab
  mkdir -p /mnt/boot/efi
  
  udevadm settle
  until ls "$diskuuid"; do
    sleep 1
  done

  mount "$diskuuid" /mnt/boot/efi
  chroot_run "apt install --yes grub-efi-amd64 shim-signed"
}

# this service mounts bool (/boot) after each startup
function configure_zpool_import_service {
  # "-d ${disk}-part3"
  local import_disks="${INSTALL_DISKS[@]/#/-d }"
  import_disks="${import_disks[@]/%/-part3}"

  cat >/mnt/etc/systemd/system/zfs-import-bpool.service <<EOF
[Unit]
DefaultDependencies=no
Before=zfs-import-scan.service
Before=zfs-import-cache.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/sbin/zpool import -N -o cachefile=none $import_disks bpool
# Work-around to preserve zpool cache:
ExecStartPre=-/bin/mv /etc/zfs/zpool.cache /etc/zfs/preboot_zpool.cache
ExecStartPost=-/bin/mv /etc/zfs/preboot_zpool.cache /etc/zfs/zpool.cache

[Install]
WantedBy=zfs-import.target
EOF

  chroot_run "systemctl enable zfs-import-bpool.service"
}

# configure ssh for the root user and initramfs zpool unlock
function configure_ssh {
  mkdir -p /mnt/etc/dropbear/initramfs
  chroot_run '
    apt install --yes  --no-install-recommends dropbear-initramfs openssh-server

    for type in ecdsa ed25519 rsa ; do
      cp /etc/ssh/ssh_host_${type}_key /tmp/openssh.key
      ssh-keygen -p -N "" -m PEM -f /tmp/openssh.key
      dropbearconvert openssh dropbear \
        /tmp/openssh.key \
        /etc/dropbear/initramfs/dropbear_${type}_host_key
    done
    rm /tmp/openssh.key'

  echo "$INSTALL_SSH_KEY" > /mnt/root/.ssh/authorized_keys
  echo "command=\"/bin/zfsunlock\" $INSTALL_SSH_KEY" > /mnt/etc/dropbear/initramfs/authorized_keys
  echo "IP=$INSTALL_DROPBEAR_IP" >> /mnt/etc/initramfs-tools/initramfs.conf
  chroot_run "update-initramfs -u -k all"
}

# install the bootloader
function install_grub {
  chroot_run "grub-probe /boot"
  chroot_run "update-initramfs -c -k all"
  sed -i 's%^GRUB_CMDLINE_LINUX=.*%GRUB_CMDLINE_LINUX="root=ZFS=rpool/ROOT/debian"%' \
    /mnt/etc/default/grub
  chroot_run "update-grub"
  chroot_run "grub-install --target=x86_64-efi --efi-directory=/boot/efi \
    --bootloader-id=debian --recheck --no-floppy"
}

# recreate and fix the paths in the zpool cache
function fix_zpool_cache {
  chroot_run '
    mkdir -p /etc/zfs/zfs-list.cache
    touch /etc/zfs/zfs-list.cache/bpool
    touch /etc/zfs/zfs-list.cache/rpool

    # Start ZED in the background
    zed -F &
    ZED_PID=$!

    zfs set canmount=on     bpool/BOOT/debian
    zfs set canmount=noauto rpool/ROOT/debian

    # Wait until bpool and rpool cache files are populated (max 30s)
    for i in {1..30}; do
      if [[ -s /etc/zfs/zfs-list.cache/bpool && -s /etc/zfs/zfs-list.cache/rpool ]]; then
        break
      fi
      sleep 1
    done

    # Kill ZED once caches are ready
    kill $ZED_PID 2>/dev/null || true

    # Fix mountpoints in cache files
    sed -Ei "s|/mnt/?|/|" /etc/zfs/zfs-list.cache/*
  '
}

function export_zpools {
  # this might fail if the mounts are busy,
  # disable panic on errors
  set +e
  mount | grep -v zfs | tac | awk '/\/mnt/ {print $3}' | \
    xargs -i{} umount -lf {}
  zpool export -a
  set -e
}

# copy the boot partition to all system disks
function replicate_efi_partitions {
  local src="${INSTALL_DISKS[0]}-part2"
  for i in "${!INSTALL_DISKS[@]}"; do
    # skip the initial disk
    if [[ $i -eq 0 ]]; then continue; fi

    local dest="${INSTALL_DISKS[$i]}-part2"
    echo "Copying EFI: $src -> $dest"
    dd if="$src" of="$dest" bs=4M status=progress
  done
}

# disable compression of logs
# zfs will take care of the compression
function configure_logrotate {
  for file in /mnt/etc/logrotate.d/* ; do
    if grep -Eq "(^|[^#y])compress" "$file" ; then
      sed -i -r "s/(^|[^#y])(compress)/\1#\2/" "$file"
    fi
  done
}

# ansible user used for further configuration
function create_ansible_user {
  # create user
  chroot_run "groupadd -g 1000 ansible"
  chroot_run "useradd -u 1000 -g 1000 -G sudo -m -s /bin/bash ansible"

  # configure authorized_keys
  mkdir -p /mnt/home/ansible/.ssh
  echo "$INSTALL_SSH_KEY" > /mnt/home/ansible/.ssh/authorized_keys
  chown -R 1000:1000 /mnt/home/ansible

  # allow users to run ssh without a password
  echo "%sudo ALL=(ALL:ALL) NOPASSWD: ALL" > /etc/sudoers.d/passwordless
  chown 0:0 /etc/sudoers.d/passwordless
  chmod 0444 /etc/sudoers.d/passwordless
}

check_vars
setup_install_env
partition
format
install_base
network
prep_chroot
post_install_packages
format_boot
echo 'root:root' | chroot_run chpasswd
create_ansible_user
configure_zpool_import_service
configure_ssh
install_grub
replicate_efi_partitions
fix_zpool_cache
configure_logrotate
export_zpools
echo 'done, pls reboot'
