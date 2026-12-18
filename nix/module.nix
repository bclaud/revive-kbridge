self:
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.revive-kbridge;
  inherit (pkgs.stdenv.hostPlatform) system;
in
{
  options.services.revive-kbridge = {
    enable = lib.mkEnableOption "Revive KBridge multi-printer Anycubic Kobra Moonraker bridge";

    package = lib.mkOption {
      type = lib.types.package;
      default = self.packages.${system}.default;
      defaultText = lib.literalExpression "inputs.revive-kbridge.packages.\${pkgs.stdenv.hostPlatform.system}.default";
      description = "The revive-kbridge package to run.";
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 7120;
      description = "TCP port for the Phoenix web UI.";
    };

    host = lib.mkOption {
      type = lib.types.str;
      default = "localhost";
      description = "Public hostname used by Phoenix endpoint configuration (`PHX_HOST`).";
    };

    dataDir = lib.mkOption {
      type = lib.types.path;
      default = "/var/lib/revive-kbridge";
      description = "Persistent directory storing the SQLite database, uploaded G-code files, and signing secret.";
    };

    moonrakerPortRange = lib.mkOption {
      type = lib.types.attrsOf lib.types.port;
      default = {
        from = 7125;
        to = 7130;
      };
      description = "TCP port range opened in the firewall for per-printer Moonraker HTTP/WebSocket listeners.";
    };

    openFirewall = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Whether to open `port` and `moonrakerPortRange` in `networking.firewall`.";
    };

    user = lib.mkOption {
      type = lib.types.str;
      default = "revive-kbridge";
      description = "System user under which the revive-kbridge service runs.";
    };

    group = lib.mkOption {
      type = lib.types.str;
      default = "revive-kbridge";
      description = "System group under which the revive-kbridge service runs.";
    };

    extraEnv = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      description = "Additional environment variables passed to the revive-kbridge service.";
    };
  };

  config = lib.mkIf cfg.enable {
    users.users = lib.mkIf (cfg.user == "revive-kbridge") {
      revive-kbridge = {
        isSystemUser = true;
        inherit (cfg) group;
        home = cfg.dataDir;
        description = "Revive KBridge service user";
      };
    };

    users.groups = lib.mkIf (cfg.group == "revive-kbridge") {
      revive-kbridge = { };
    };

    systemd.services.revive-kbridge = {
      description = "Revive KBridge (Multi-printer Anycubic Kobra Moonraker Bridge)";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      wantedBy = [ "multi-user.target" ];

      path = [
        pkgs.ffmpeg
        pkgs.coreutils
      ];

      environment = {
        PORT = toString cfg.port;
        PHX_HOST = cfg.host;
        REVIVE_KBRIDGE_DATA_DIR = cfg.dataDir;
        DATABASE_PATH = "${cfg.dataDir}/revive_kbridge.db";
        RELEASE_DISTRIBUTION = "none";
        RELEASE_COOKIE = "revive-kbridge-local";
        RELEASE_TMP = "/run/revive-kbridge";
        HOME = cfg.dataDir;
      }
      // cfg.extraEnv;

      script = ''
        set -euo pipefail
        SECRET_FILE="${cfg.dataDir}/.secret_key_base"
        if [ ! -s "$SECRET_FILE" ]; then
          umask 077
          ${pkgs.openssl}/bin/openssl rand -base64 48 | tr -d '\n' > "$SECRET_FILE"
        fi
        export SECRET_KEY_BASE="$(cat "$SECRET_FILE")"
        ${cfg.package}/bin/revive_kbridge eval "ReviveKbridge.Release.migrate()"
        exec ${cfg.package}/bin/revive_kbridge start
      '';

      serviceConfig = {
        User = cfg.user;
        Group = cfg.group;
        StateDirectory = lib.mkIf (cfg.dataDir == "/var/lib/revive-kbridge") "revive-kbridge";
        StateDirectoryMode = "0750";
        RuntimeDirectory = "revive-kbridge";
        WorkingDirectory = cfg.dataDir;
        Restart = "on-failure";
        RestartSec = "5s";
        NoNewPrivileges = true;
        PrivateTmp = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        ReadWritePaths = [ cfg.dataDir ];
      };
    };

    networking.firewall = lib.mkIf cfg.openFirewall {
      allowedTCPPorts = [ cfg.port ];
      allowedTCPPortRanges = [ cfg.moonrakerPortRange ];
    };
  };
}
