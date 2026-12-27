{ lib, pkgs, ... }:

let
  kumaEnv = ./kuma.env;
  beszelEnv = ./beszel.env;
  hasKuma = builtins.pathExists kumaEnv;
  hasBeszel = builtins.pathExists beszelEnv;

  kumaPush = pkgs.writeShellScript "kuma-push" ''
    set -eu
    : "''${KUMA_PUSH_URL:?KUMA_PUSH_URL is not set}"
    exec ${lib.getExe pkgs.curl} \
      --fail --silent --show-error \
      --max-time 15 --retry 2 --retry-delay 2 \
      --output /dev/null "$KUMA_PUSH_URL"
  '';
in
{
  # Optional Uptime Kuma Push monitor client. Enabled only when local kuma.env
  # exists (see kuma.env.example); the full Push URL from Uptime Kuma contains
  # the monitor token. A systemd timer sends one GET heartbeat every 30s,
  # leaving margin inside a 60s Push monitor interval.
  systemd.services.kuma-push = lib.mkIf hasKuma {
    description = "Send Uptime Kuma push heartbeat";
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];

    serviceConfig = {
      Type = "oneshot";
      ExecStart = kumaPush;
      EnvironmentFile = kumaEnv;
      DynamicUser = true;
      NoNewPrivileges = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      PrivateDevices = true;
    };
  };

  systemd.timers.kuma-push = lib.mkIf hasKuma {
    description = "Periodic Uptime Kuma push heartbeat";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      Unit = "kuma-push.service";
      OnBootSec = "30s";
      OnUnitActiveSec = "30s";
      AccuracySec = "5s";
    };
  };

  # Optional Beszel agent; connects outbound via WebSocket to the hub. Enabled
  # only when local beszel.env exists (see beszel.env.example). No inbound
  # firewall port is opened and the SSH listener is disabled.
  services.beszel.agent = lib.mkIf hasBeszel {
    enable = true;
    environment = {
      DISABLE_SSH = "true";
      SKIP_GPU = true;
    };
    environmentFile = beszelEnv;
  };
}
