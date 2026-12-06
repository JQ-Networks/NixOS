{ lib, config, pkgs, ... }:
with lib;
let
  cfg = config.services.jq-networks.vscode-server;

  fhs = pkgs.buildFHSEnv {
    name = "vscode-server-fhs";
    targetPkgs = p:
      (with p; [ stdenv.cc.cc curl icu libunwind libuuid lttng-ust openssl zlib krb5 ])
      ++ cfg.extraRuntimePackages;
    # `env` execs argv[1] with the remaining args.
    runScript = "env";
    # The server daemonises and must outlive the ssh bootstrap that started it.
    dieWithParent = false;
  };
in {
  options.services.jq-networks.vscode-server = {
    enable = mkEnableOption
      "running VS Code remote servers inside an FHS environment instead of patching them";

    installPaths = mkOption {
      type = types.listOf types.str;
      default = [ "/root/.vscode-server" ];
      example = [ "/root/.vscode-server" "/home/alice/.vscode-server" ];
      description = ''
        Server install directories to watch. Must be absolute: the watcher is a
        system service, so $HOME is not available.
      '';
    };

    extraRuntimePackages = mkOption {
      type = types.listOf types.package;
      default = [ ];
      example = literalExpression "[ pkgs.dotnet-runtime ]";
      description = "Extra packages to make available inside the FHS environment.";
    };
  };

  config = mkIf cfg.enable {
    environment.systemPackages = [ fhs ];

    systemd.services.vscode-server-fhs = {
      description = "Run VS Code remote servers inside an FHS environment";
      wantedBy = [ "multi-user.target" ];
      after = [ "local-fs.target" ];
      path = with pkgs; [ coreutils findutils inotify-tools gnugrep ];
      serviceConfig = {
        # inotifywait stops watching a deleted directory without exiting.
        Restart = "always";
        RestartSec = 5;
      };
      script = ''
        roots="${concatStringsSep " " cfg.installPaths}"

        # Swap the server's own node for a shim that relaunches it inside the
        # FHS environment; every binary it spawns then inherits /lib64. The
        # shim holds no store paths, so it survives deploys and GC.
        # Every step tolerates the file vanishing under it: the CLI deletes
        # failed staging dirs, and an error here must not kill the watcher.
        shim_one () {
          d=$1
          [ -f "$d/node" ] || return 0
          if grep -q vscode-server-fhs "$d/node" 2>/dev/null; then
            return 0
          fi
          mv -f "$d/node" "$d/node.orig" 2>/dev/null || return 0
          cat > "$d/node" <<'EOF' || return 0
        #!/bin/sh
        exec /run/current-system/sw/bin/vscode-server-fhs "$(dirname "$0")/node.orig" "$@"
        EOF
          chmod +x "$d/node" || return 0
          echo "wrapped $d/node" >&2
        }

        # Wrap the remote CLI itself (<root>/code-<commit>; other forks use
        # another prefix). The CLI downloads the server and runs an integrity
        # check on the fresh node within milliseconds, before the node shim
        # can win the race (VS Code 1.148+). Run inside the FHS env, the CLI
        # and everything it installs or starts get /lib64 from the start. A
        # CLI that runs before it is wrapped fails that one connection; the
        # retry goes through the shim.
        is_cli () {
          case ''${1##*/} in
            *-[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]*) ;;
            *) return 1 ;;
          esac
          case $1 in *.orig) return 1 ;; esac
          [ "$(dirname "$1")" = "$2" ] || return 1
          [ -f "$1" ] && [ "$(head -c 4 "$1" 2>/dev/null | od -An -c | tr -d ' ')" = '177ELF' ]
        }

        shim_cli () {
          f=$1
          mv -f "$f" "$f.orig" 2>/dev/null || return 0
          cat > "$f" <<'EOF' || return 0
        #!/bin/sh
        # vscode-server-fhs: run the remote CLI and everything it starts in the FHS env.
        exec /run/current-system/sw/bin/vscode-server-fhs "$0.orig" "$@"
        EOF
          chmod +x "$f" || return 0
          echo "wrapped $f" >&2
        }

        fix_pass () {
          for root in $roots; do
            [ -d "$root" ] || continue
            find "$root" -mindepth 1 -maxdepth 6 -type f -name node -printf '%h\0' 2>/dev/null |
              while IFS= read -r -d "" d; do shim_one "$d"; done
            find "$root" -mindepth 1 -maxdepth 1 -type f -print0 2>/dev/null |
              while IFS= read -r -d "" f; do { is_cli "$f" "$root" && shim_cli "$f"; } || true; done
          done
          return 0
        }

        # Re-runs on every deploy: system units are restarted by activation.
        fix_pass

        mkdir -p $roots
        inotifywait -q -m -r -e close_write,moved_to --format '%w%f' $roots |
          while read -r p; do
            case $p in
              */node) shim_one "$(dirname "$p")" ;;
              *)
                for root in $roots; do
                  { is_cli "$p" "$root" && shim_cli "$p"; } || true
                done
                ;;
            esac
            true
          done
      '';
    };
  };
}
