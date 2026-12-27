{ pkgs, lib, ... }:

let
  # LilyGo T-Echo Plus is a complete Meshtastic node (nRF52840 + SX1262). Over
  # USB it exposes its serial phone API, so meshtasticd (which drives a raw
  # SPI/USB LoRa chip) is not used. This bridge owns /dev/ttyACM* and exposes
  # the node as the Meshtastic TCP API on port 4403 for LAN clients.
  meshtasticSerial2Tcp = pkgs.stdenvNoCC.mkDerivation {
    pname = "meshtastic-serial2tcp";
    version = "0.3.0";

    # Static aarch64 Linux release binary (sha256 from the release .sha256 file).
    src = pkgs.fetchurl {
      url = "https://github.com/skrashevich/go-meshtastic-serial2tcp/releases/download/v${meshtasticSerial2Tcp.version}/go-meshtastic-serial2tcp_v${meshtasticSerial2Tcp.version}_linux_arm64";
      hash = "sha256-P5QvEpLd30d0L0r4fc4QFnZWLp4o1Pc8VygJvnp+ayA=";
    };

    dontUnpack = true;
    dontStrip = true;

    installPhase = ''
      runHook preInstall
      install -Dm755 $src $out/bin/meshtastic-serial2tcp
      runHook postInstall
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
  # which the bridge owns once started. Disable BLE first; wait for USB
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
