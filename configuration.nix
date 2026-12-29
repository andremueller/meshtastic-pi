{ config, lib, pkgs, ... }:

let
  # ssh.env is local-only and git-ignored. Install every SSH_AUTHORIZED_KEY
  # (or SSH_AUTHORIZED_KEY_<suffix>) entry as a root authorized key.
  sshEnvEntries = map (
    line:
    let
      m = builtins.match "[[:space:]]*([A-Za-z_][A-Za-z0-9_]*)=(.*)" line;
    in
    if m == null then
      null
    else
      {
        name = builtins.elemAt m 0;
        value = lib.strings.removeSuffix "\r" (builtins.elemAt m 1);
      }
  ) (lib.strings.splitString "\n" (builtins.readFile ./ssh.env));

  authorizedKeys = lib.filter (key: key != "") (
    map (entry: lib.strings.trim entry.value) (
      lib.filter (
        entry:
        entry != null
        && builtins.match "SSH_AUTHORIZED_KEY(_[A-Za-z0-9_]+)?" entry.name != null
      ) sshEnvEntries
    )
  );
in
{
  imports = [
    ./meshtastic.nix
    ./monitoring.nix
  ];

  system.stateVersion = "26.11";

  time.timeZone = "Europe/Berlin";

  # systemd-timesyncd (SNTP) is enabled by default. The Pi 3B+ has no RTC, so
  # boot starts with a stale clock; once networking is up timesyncd steps the
  # clock once, then keeps polling and slewing it. NetworkManager does not pass
  # DHCP option 42 (ntp_servers=192.168.178.1) to timesyncd, so prefer the
  # FRITZ!Box gateway's NTP server explicitly and keep the NixOS pool as
  # fallback if the router is unavailable.
  services.timesyncd.servers = [ "fritz.box" ] ++ config.networking.timeServers;

  networking.hostName = "meshtastic-pi";

  # `/etc` lives in RAM, so systemd would generate a new random machine-id on
  # every boot. Pin it so identity-dependent state stays stable across reboots
  # (notably the Beszel agent fingerprint; changing it makes the hub reject
  # reconnects with "fingerprint mismatch" until the fingerprint is deleted).
  environment.etc."machine-id" = {
    text = "bb57feb12d1a42a7b6442e0d94809aa7\n";
    mode = "0444";
  };

  # DHCP on Ethernet and Wi-Fi via NetworkManager. Declarative Wi-Fi profiles
  # are written to /run/NetworkManager/system-connections at boot (works with
  # the read-only SD card); the PSK comes from wifi.env via $WIFI_PSK.
  networking.networkmanager = {
    enable = true;
    # NixOS defaults to randomizing the Wi-Fi MAC while scanning
    # (wifi.scan-rand-mac-address=true) and uses "preserve", which can leave
    # temporary random MACs visible to the LAN. Pin hardware MACs instead so
    # the router/DHCP sees stable addresses.
    ethernet.macAddress = "permanent";
    wifi.macAddress = "permanent";
    wifi.scanRandMacAddress = false;
    wifi.powersave = false;
    ensureProfiles = {
      environmentFiles = [ ./wifi.env ];
      profiles.kiwifi3 = {
        connection = {
          id = "KIWIFI3";
          type = "wifi";
          autoconnect = true;
        };
        wifi = {
          mode = "infrastructure";
          ssid = "KIWIFI3";
          # Use the USB Wi-Fi stick (TP-Link Archer T3U Plus, RTL8812BU) as the
          # primary interface instead of the built-in BCM43455 (wlan0). The
          # mainline rtw88_8822bu driver supports it; no extra module needed.
          "mac-address" = "58:D8:12:5F:0E:5D";
          # 2.4 GHz only: better wall penetration for the move to the attic.
          band = "bg";
        };
        wifi-security = {
          key-mgmt = "wpa-psk";
          psk = "$WIFI_PSK";
        };
        ipv4.method = "auto";
        ipv6.method = "auto";
      };
    };
  };

  # The nixos-hardware raspberry-pi-3 profile provides the downstream kernel,
  # firmware partition contents, declarative config.txt (VC4 KMS overlay for
  # HDMI), and kernel params `console=ttyS0,115200n8` then `console=tty0`.
  # tty0 is last, so kernel logs and the login prompt go to HDMI.
  hardware.enableRedistributableFirmware = true;
  hardware.raspberry-pi.firmware.uboot.enable = true;

  # Use the mainline NixOS aarch64 kernel (cached by cache.nixos.org) instead
  # of the nixos-hardware downstream RPi kernel, which has to be compiled
  # locally.
  boot.kernelPackages = lib.mkForce pkgs.linuxPackages;

  # The TP-Link Archer T3U Plus (AC1300, RTL8812BU) USB Wi-Fi stick is driven
  # by the mainline rtw88_8822bu module/firmware already in this kernel.

  # The mainline dwc2 driver only matches compatible "brcm,bcm2835-usb", while
  # the Raspberry Pi 3 firmware DTB labels the USB controller
  # "brcm,bcm2708-usb". Without this overlay dwc2 never binds and the Pi has no
  # USB at all (no keyboard, no USB Wi-Fi, no T-Echo): only boothub-less
  # "raspberrypi-power ... sync_state() pending due to 3f980000.usb" in dmesg.
  # The firmware dwc2 overlay rewrites the compatible and enables host mode.
  # Setting the list replaces the nixos-hardware default, so keep vc4-kms-v3d.
  hardware.raspberry-pi.configtxt.deviceTreeOverlays.all = [
    { vc4-kms-v3d = { }; }
    { dwc2.dr_mode = "host"; }
  ];

  # The pinned Raspberry Pi kernel builds no compatible ZFS module.
  boot.supportedFilesystems.zfs = lib.mkForce false;

  # Console login on HDMI and SSH login as root / nixos. Because /etc lives in
  # RAM this is reset every boot; to make it declarative set
  # `users.mutableUsers = false` and
  # `users.users.root.hashedPassword = "$6$..."` instead.
  users.users.root = {
    initialPassword = "nixos";
    openssh.authorizedKeys.keys = authorizedKeys;
  };

  # SSH access for debugging/management. PermitRootLogin=yes is needed because
  # the only account with a password is root; PasswordAuthentication defaults
  # to true and port 22 is opened in the firewall (openFirewall = true).
  # SSH host keys are generated in /etc/ssh (tmpfs) on every boot, so clients
  # see a changed host key after each reboot.
  services.openssh = {
    enable = true;
    settings = {
      PermitRootLogin = "yes";
      PasswordAuthentication = true;
    };
  };

  # ---------------------------------------------------------------------------
  # Read-only SD card
  # ---------------------------------------------------------------------------
  # Nothing is ever written to the SD card at runtime:
  #   - `/` is a RAM-backed tmpfs (all runtime state, /etc, /var, /home, /root).
  #   - The sd-image ext4 partition (NIXOS_SD) is mounted read-only at /mnt/sd.
  #   - Only its Nix store is bind-mounted read-only at /nix/store so the
  #     system closure can boot. The FAT firmware partition is `noauto` and
  #     never mounted.
  # The system is therefore immutable: changes require rebuilding the image on
  # the Mac and reflashing the card.
  fileSystems."/" = lib.mkForce {
    fsType = "tmpfs";
    options = [
      "mode=0755"
      "size=256m"
    ];
  };

  fileSystems."/mnt/sd" = {
    device = "/dev/disk/by-label/NIXOS_SD";
    fsType = "ext4";
    options = [
      "ro"
      "noatime"
    ];
    neededForBoot = true;
  };

  fileSystems."/nix/store" = {
    device = "/mnt/sd/nix/store";
    fsType = "none";
    options = [
      "bind"
      "ro"
    ];
    neededForBoot = true;
  };

  # The sd-image first-boot helpers resize the root partition and load the
  # Nix DB; both write to the card and are not wanted here.
  sdImage.expandOnBoot = false;
  nix.enable = false;
  system.switch.enable = false;

  # No persistent journal on disk; logs stay in RAM (/run).
  services.journald.settings.Journal.Storage = "volatile";

  sdImage.compressImage = true;
  image.baseName = "nixos-meshtastic-pi3";
}
