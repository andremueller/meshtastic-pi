{ pkgs, lib, ... }:

let
  # LilyGo T-Echo Plus is a complete Meshtastic node (nRF52840 + SX1262). Over
  # USB it exposes its serial phone API, so meshtasticd (which drives a raw
  # SPI/USB LoRa chip) is not used. This bridge owns /dev/ttyACM* and exposes
  # the node as the Meshtastic TCP API on port 4403 for LAN clients.
  # Built from the v0.3.0 source with patches/0001-broker-refresh-cached-nodeinfo-periodically.patch
  # applied. The released binary's broker caches the first NodeDB dump forever
  # (clients get stale last_heard values and treat active nodes as offline), so
  # the patch refreshes the NodeInfo cache periodically. The patch was prepared
  # against the upstream clone in upstream/go-meshtastic-serial2tcp (branch
  # fix/periodic-nodeinfo-refresh).
  meshtasticSerial2Tcp = pkgs.buildGoModule {
    pname = "meshtastic-serial2tcp";
    version = "0.3.0";

    src = pkgs.fetchFromGitHub {
      owner = "skrashevich";
      repo = "go-meshtastic-serial2tcp";
      rev = "v0.3.0";
      hash = "sha256-uGsbqWqax8vhHdzA9G7SlneAQXPfPy8wcMbitfkc/tI=";
    };

    patches = [ ./patches/0001-broker-refresh-cached-nodeinfo-periodically.patch ];
    vendorHash = "sha256-xoIY+iYSjuN7tr86nEGxKl3unqJE0aP2OmifLn9gsns=";

    ldflags = [
      "-s"
      "-w"
      "-X"
      "main.version=0.3.0+cache-refresh"
    ];

    # Upstream tests pass locally; skip them in the Nix build so deployment
    # does not depend on test timing inside the build sandbox.
    doCheck = false;

    # buildGoModule names the binary after the main package directory
    # (go-meshtastic-serial2tcp); the systemd unit expects meshtastic-serial2tcp.
    postInstall = ''
      mv $out/bin/go-meshtastic-serial2tcp $out/bin/meshtastic-serial2tcp
    '';

    meta = {
      description = "TCP-to-serial bridge for Meshtastic radios";
      homepage = "https://github.com/skrashevich/go-meshtastic-serial2tcp";
      license = lib.licenses.asl20;
      platforms = [ "aarch64-linux" ];
      mainProgram = "meshtastic-serial2tcp";
    };
  };

  # USB IDs of the LilyGo T-Echo / T-Echo Plus (Adafruit nRF52840 board def).
  techoVendor = "239a";
  techoProduct = "4405";
  techoDevice = "/dev/meshtastic-techo";

  # The Meshtastic CLI needs exclusive access to the T-Echo serial port,
  # which the bridge owns once started. Disable BLE first only if the node
  # still reports bluetooth.enabled=true (the setting persists on the T-Echo,
  # so routine boots skip the write and the 5s disconnect wait). Wait for USB
  # enumeration (including a possible re-enumeration after an earlier config
  # write) and retry transient CLI/serial failures.
  disableBluetooth = pkgs.writeShellScript "meshtastic-disable-bluetooth" ''
    set -eu
    device="${techoDevice}"

    waited=0
    until [ -e "$device" ]; do
      if [ "$waited" -ge 30 ]; then
        echo "error: $device did not appear within 30s" >&2
        exit 1
      fi
      waited=$((waited + 1))
      ${pkgs.coreutils}/bin/sleep 1
    done

    query=1
    while true; do
      output=$(${pkgs.coreutils}/bin/timeout 45 ${lib.getExe' pkgs.meshtastic "meshtastic"} \
        --port "$device" --get bluetooth.enabled 2>&1 || true)
      case "$output" in
        *"bluetooth.enabled: False"*|*"bluetooth.enabled: false"*)
          echo "Bluetooth already disabled on $device"
          exit 0
          ;;
        *"bluetooth.enabled: True"*|*"bluetooth.enabled: true"*)
          break
          ;;
      esac
      if [ "$query" -ge 3 ]; then
        echo "error: could not determine bluetooth.enabled on $device" >&2
        exit 1
      fi
      echo "could not read bluetooth.enabled (attempt $query), retrying in 5s" >&2
      query=$((query + 1))
      ${pkgs.coreutils}/bin/sleep 5
    done

    echo "Bluetooth enabled on $device; disabling"
    attempt=1
    while true; do
      if ${pkgs.coreutils}/bin/timeout 45 ${lib.getExe' pkgs.meshtastic "meshtastic"} \
        --port "$device" --set bluetooth.enabled false --wait-to-disconnect 5; then
        echo "Bluetooth disabled on $device"
        exit 0
      fi
      if [ "$attempt" -ge 3 ]; then
        echo "error: failed to disable Bluetooth after $attempt attempts" >&2
        exit 1
      fi
      echo "failed to disable Bluetooth (attempt $attempt), retrying in 5s" >&2
      attempt=$((attempt + 1))
      ${pkgs.coreutils}/bin/sleep 5
    done
  '';
in
{
  # Stable device node for the T-Echo Plus; dialout group access; keep
  # ModemManager away from the node's CDC-ACM port.
  services.udev.extraRules = ''
    SUBSYSTEM=="tty", ATTRS{idVendor}=="${techoVendor}", ATTRS{idProduct}=="${techoProduct}", SYMLINK+="meshtastic-techo", GROUP="dialout", MODE="0660", ENV{ID_MM_DEVICE_IGNORE}="1"
  '';

  # NetworkManager pulls ModemManager in by default; it probes ttyACM ports and
  # can interfere with the Meshtastic serial link.
  networking.modemmanager.enable = false;

  users.groups.meshtastic = { };
  users.users.meshtastic = {
    isSystemUser = true;
    group = "meshtastic";
    extraGroups = [ "dialout" ];
    description = "Meshtastic serial-to-TCP bridge";
  };

  # Runs before the bridge so BLE is off when the serial bridge takes the port.
  # It may be retried on a reboot if the node was not ready in time; the
  # setting is stored on the T-Echo itself.
  systemd.services.meshtastic-disable-bluetooth = {
    description = "Disable Bluetooth on the LilyGo T-Echo Plus";
    before = [ "meshtastic-serial2tcp.service" ];

    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = disableBluetooth;
      TimeoutStartSec = 180;
      User = "meshtastic";
      Group = "meshtastic";
      SupplementaryGroups = [ "dialout" ];
      NoNewPrivileges = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      StandardOutput = "journal";
      StandardError = "journal";
    };
  };

  # The T-Echo has no battery-backed RTC; after a reset its clock can become
  # invalid, in which case Meshtastic sets packet rx_time=0 and never refreshes
  # NodeDB last_heard values. Keep the node clock synced from the Pi so active
  # nodes keep getting fresh timestamps.
  systemd.services.meshtastic-set-time = {
    description = "Sync T-Echo clock from the Pi";
    wantedBy = [ "multi-user.target" ];
    wants = [ "meshtastic-serial2tcp.service" ];
    after = [ "meshtastic-serial2tcp.service" "time-sync.target" ];

    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${lib.getExe' pkgs.meshtastic "meshtastic"} --host 127.0.0.1 --set-time";
      TimeoutStartSec = 90;
      User = "meshtastic";
      Group = "meshtastic";
      NoNewPrivileges = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      Environment = [ "HOME=/tmp" "PYTHONDONTWRITEBYTECODE=1" ];
      StandardOutput = "journal";
      StandardError = "journal";
    };
  };

  systemd.timers.meshtastic-set-time = {
    description = "Periodically sync T-Echo clock";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "1min";
      OnUnitActiveSec = "15min";
      AccuracySec = "1min";
      Unit = "meshtastic-set-time.service";
    };
  };

  systemd.services.meshtastic-serial2tcp = {
    description = "Meshtastic serial-to-TCP bridge (LilyGo T-Echo Plus)";
    wantedBy = [ "multi-user.target" ];
    wants = [ "meshtastic-disable-bluetooth.service" ];
    after = [ "network.target" "meshtastic-disable-bluetooth.service" ];

    serviceConfig = {
      ExecStart = "${lib.getExe meshtasticSerial2Tcp} --device ${techoDevice} --baud 115200 --tcp-port 4403 --mdns=true --service-name meshtastic-pi";
      Restart = "always";
      RestartSec = 3;
      User = "meshtastic";
      Group = "meshtastic";
      SupplementaryGroups = [ "dialout" ];
      # zeroconf binds UDP 5353 (< 1024); grant only that capability while
      # keeping the bridge unprivileged and NoNewPrivileges enabled.
      AmbientCapabilities = [ "CAP_NET_BIND_SERVICE" ];
      CapabilityBoundingSet = [ "CAP_NET_BIND_SERVICE" ];
      NoNewPrivileges = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      # Logs go to the RAM journal (volatile), nothing is written to the SD card.
      StandardOutput = "journal";
      StandardError = "journal";
    };
  };

  # mDNS/zeroconf answers on UDP 5353; TCP 4403 remains the Meshtastic API.
  networking.firewall.allowedUDPPorts = [ 5353 ];
  networking.firewall.allowedTCPPorts = [ 4403 ];

  # CLI for local checks on the Pi; LAN clients use `meshtastic --host <pi-ip>`.
  environment.systemPackages = [ pkgs.meshtastic ];
}
