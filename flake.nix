{
  description = "Noctalia Fastmail JMAP SSE notification plugin and aerc IPC launcher";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
  };

  outputs =
    { self, nixpkgs }:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};
      inherit (pkgs) lib;

      plugin = pkgs.runCommand "noctalia-fastmail-jmap-plugin" { } ''
        mkdir -p "$out"
        cp -r ${./plugin}/. "$out/"
      '';

      mkAercOpenMail = lib.makeOverridable (
        {
          ghosttyExe ? null,
          aercExe ? null,
        }:
        pkgs.writeShellApplication {
          name = "aerc-open-mail";
          text = ''
            ${lib.optionalString (ghosttyExe != null) ''
              if [[ -z "''${AERC_OPEN_MAIL_GHOSTTY:-}" ]]; then
                export AERC_OPEN_MAIL_GHOSTTY=${lib.escapeShellArg ghosttyExe}
              fi
            ''}
            ${lib.optionalString (aercExe != null) ''
              if [[ -z "''${AERC_OPEN_MAIL_AERC:-}" ]]; then
                export AERC_OPEN_MAIL_AERC=${lib.escapeShellArg aercExe}
              fi
            ''}
            exec ${lib.escapeShellArg (lib.getExe pkgs.python3)} ${./aerc-open-mail/aerc-open-mail.py} "$@"
          '';
        }
      );

      aercOpenMail = mkAercOpenMail { };
    in
    {
      packages.${system} = {
        default = plugin;
        inherit plugin;
        aerc-open-mail = aercOpenMail;
      };

      checks.${system} = {
        default =
          pkgs.runCommand "noctalia-fastmail-jmap-tests"
            {
              nativeBuildInputs = [
                pkgs.gnugrep
                pkgs.gnused
                pkgs.luau
                pkgs.python3
              ];
            }
            ''
              python3 - ${plugin} <<'PY'
              import pathlib, sys, tomllib

              root = pathlib.Path(sys.argv[1])
              manifest = tomllib.loads((root / "plugin.toml").read_text(encoding="utf-8"))
              assert manifest["id"] == "jungblee/fastmail-jmap", manifest["id"]
              assert manifest.get("dependencies") == ["aerc-open-mail"], manifest.get("dependencies")
              panels = {entry["id"]: entry for entry in manifest.get("panel", [])}
              assert "inbox-panel" in panels and panels["inbox-panel"]["entry"] == "panel.luau", panels
              PY

              ${lib.escapeShellArg (lib.getExe aercOpenMail)} --help >/dev/null
              python3 ${./tests/test-aerc-open-mail.py} \
                ${lib.escapeShellArg (lib.getExe aercOpenMail)} \
                ${lib.escapeShellArg pkgs.runtimeShell}

              tmpdir=$(mktemp -d)
              cp -r ${plugin}/. "$tmpdir/"
              cp ${./tests/mail-jmap-json.luau} "$tmpdir/test_json.luau"
              cp ${./tests/mail-jmap-test.luau} "$tmpdir/test.luau"
              {
                echo 'return function(noctalia, ui, panel)'
                echo 'local onOpen, onClose, onRowHover, onSyncClicked, onOpenAercClicked, onBackClicked'
                sed 's|require("./lib/protocol.luau")|require("./lib/protocol")|' "$tmpdir/panel.luau"
                echo 'return { open = onOpen } end'
              } > "$tmpdir/test_panel.luau"
              (cd "$tmpdir" && luau ./test.luau) | grep -Fqx "FASTMAIL_JMAP_LUAU_TESTS_PASSED"

              touch "$out"
            '';

        formatting = pkgs.runCommand "noctalia-fastmail-jmap-formatting" { } ''
          ${pkgs.nixfmt}/bin/nixfmt --check ${./flake.nix}
          touch "$out"
        '';
      };

      formatter.${system} = pkgs.nixfmt;
    };
}
