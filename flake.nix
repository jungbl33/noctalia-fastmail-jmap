{
  description = "Noctalia JMAP new-mail notification, unread badge, and quick triage plugin";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
  };

  outputs =
    { self, nixpkgs }:
    let
      systems = [
        "x86_64-linux"
        "aarch64-linux"
      ];
      forEachSystem = nixpkgs.lib.genAttrs systems;
    in
    {
      packages = forEachSystem (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
          inherit (pkgs) lib;
          plugin = pkgs.stdenvNoCC.mkDerivation {
            pname = "noctalia-jmap-mail-notifier";
            version = "1.0.0";
            src = ./jmap-mail-notifier;
            dontBuild = true;
            installPhase = ''
              mkdir -p "$out"
              cp -r . "$out/"
            '';
            meta = {
              description = "Noctalia JMAP new-mail notification, unread badge, and quick triage plugin";
              license = lib.licenses.blueOak100;
              platforms = lib.platforms.linux;
            };
          };
        in
        {
          default = plugin;
          inherit plugin;
        }
      );

      checks = forEachSystem (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
          plugin = self.packages.${system}.plugin;
        in
        {
          default =
            pkgs.runCommand "noctalia-jmap-mail-notifier-tests"
              {
                nativeBuildInputs = [
                  pkgs.gnugrep
                  pkgs.luau
                  pkgs.python3
                ];
              }
              ''
                python3 - ${./.} ${plugin} <<'PY'
                import json, pathlib, re, sys, tomllib

                repo_root = pathlib.Path(sys.argv[1])
                plugin_root = pathlib.Path(sys.argv[2])

                ALLOWED_TAGS = {
                    "ai", "animation", "arch", "audio", "bar", "clock", "countdown",
                    "demo", "debian", "desktop", "development", "emoticon", "fedora",
                    "fun", "gaming", "gentoo", "hardware", "hyprland", "indicator",
                    "labwc", "language", "launcher", "mangowc", "media", "music",
                    "network", "niri", "nixos", "opensuse", "panel", "privacy",
                    "productivity", "recording", "service", "shortcut", "sway",
                    "system", "theming", "time", "umbriel", "utility", "video",
                    "void", "wallpaper",
                }
                ID_SEGMENT_RE = re.compile(r"^[a-z0-9][a-z0-9._-]*$")
                KEY_SEGMENT_RE = re.compile(r"^[a-z0-9-][a-z0-9_-]*$")

                manifest = tomllib.loads((plugin_root / "plugin.toml").read_text(encoding="utf-8"))
                plugin_id = manifest["id"]
                author, sep, slug = plugin_id.partition("/")
                assert sep == "/" and ID_SEGMENT_RE.fullmatch(author) and ID_SEGMENT_RE.fullmatch(slug), plugin_id
                assert (repo_root / slug / "plugin.toml").is_file(), f"expected repo subdir {slug}/plugin.toml"
                assert manifest["license"] == "BlueOak-1.0.0", manifest["license"]
                assert manifest.get("dependencies") == ["xdg-open"], manifest.get("dependencies")
                assert len(manifest["description"]) <= 120, len(manifest["description"])
                assert manifest.get("tags") and set(manifest["tags"]) <= ALLOWED_TAGS, manifest.get("tags")

                # Community plugins require a plain LICENSE file inside non-MIT plugin directories and no symlinks.
                plugin_source_dir = repo_root / slug
                plugin_license = plugin_source_dir / "LICENSE"
                assert plugin_license.is_file() and not plugin_license.is_symlink(), "missing plain plugin LICENSE file"
                assert plugin_license.read_text(encoding="utf-8") == (repo_root / "LICENSE").read_text(encoding="utf-8"), (
                    "plugin LICENSE must match repository LICENSE"
                )
                for path in plugin_source_dir.rglob("*"):
                    assert not path.is_symlink(), f"symlinks are not allowed in plugin directory: {path}"

                panels = {entry["id"]: entry for entry in manifest.get("panel", [])}
                assert "inbox-panel" in panels and panels["inbox-panel"]["entry"] == "panel.luau", panels

                # Verify catalog.toml matches plugin.toml for Noctalia git sources.
                catalog = tomllib.loads((repo_root / "catalog.toml").read_text(encoding="utf-8"))
                entries = catalog.get("plugin", [])
                assert len(entries) == 1, entries
                row = entries[0]
                for field in ("id", "name", "version", "plugin_api", "author", "license", "icon", "description", "tags", "dependencies"):
                    assert row.get(field) == manifest.get(field), (field, row.get(field), manifest.get(field))

                # Verify nested dot-free translation keys and setting references.
                translations = json.loads((plugin_root / "translations/en.json").read_text(encoding="utf-8"))
                flat_keys = set()
                def walk(node, prefix=""):
                    assert isinstance(node, dict), (prefix, type(node))
                    for k, v in node.items():
                        assert KEY_SEGMENT_RE.fullmatch(k), f"invalid translation key segment: {k!r}"
                        path = f"{prefix}.{k}" if prefix else k
                        if isinstance(v, dict):
                            walk(v, path)
                        else:
                            assert isinstance(v, str) and v.strip(), path
                            flat_keys.add(path)
                walk(translations)

                setting_keys = {setting["key"] for setting in manifest.get("setting", [])}
                for setting in manifest.get("setting", []):
                    assert setting["label_key"] in flat_keys, setting["label_key"]
                    if "description_key" in setting:
                        assert setting["description_key"] in flat_keys, setting["description_key"]
                    if setting.get("type") == "select":
                        opts = setting.get("options", [])
                        assert opts, setting["key"]
                        opt_values = set()
                        for opt in opts:
                            assert opt["label_key"] in flat_keys, opt["label_key"]
                            opt_values.add(opt["value"])
                        assert setting.get("default") in opt_values, setting
                    if "visible_when" in setting:
                        vw = setting["visible_when"]
                        assert vw["key"] in setting_keys and vw.get("values"), vw

                # Verify plugin README documents required Noctalia store sections and IPC command.
                readme = (plugin_root / "README.md").read_text(encoding="utf-8")
                for needle in (
                    "## Plugin",
                    "## Requirements",
                    "## Usage",
                    "## Settings",
                    f"`{plugin_id}`",
                    "`xdg-open`",
                    f"noctalia msg panel-toggle {plugin_id}:inbox-panel",
                ):
                    assert needle in readme, f"missing {needle!r} in plugin README.md"
                PY

                tmpdir=$(mktemp -d)
                cp -r ${plugin}/. "$tmpdir/"
                cp ${./tests/mail-jmap-json.luau} "$tmpdir/test_json.luau"
                cp ${./tests/mail-jmap-test.luau} "$tmpdir/test.luau"
                cd "$tmpdir"
                luau-analyze lib/*.luau test*.luau
                # Noctalia injects these globals and calls the entry functions by name.
                echo '{"globals":["noctalia","barWidget","panel","ui"],"lint":{"FunctionUnused":false}}' > .luaurc
                luau-analyze service.luau widget.luau panel.luau
                luau ./test.luau | grep -Fqx "JMAP_MAIL_LUAU_TESTS_PASSED"

                touch "$out"
              '';

          formatting = pkgs.runCommand "noctalia-jmap-mail-notifier-formatting" { } ''
            ${pkgs.nixfmt}/bin/nixfmt --check ${./flake.nix}
            touch "$out"
          '';
        }
      );

      formatter = forEachSystem (system: nixpkgs.legacyPackages.${system}.nixfmt);
    };
}
