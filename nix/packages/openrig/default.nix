{
  lib,
  stdenv,
  autoPatchelfHook,
  buildNpmPackage,
  coreutils,
  jq,
  makeWrapper,
  nodejs_22,
  tmux,
  kernelProvider ? null,
  hindsightMcpUrl ? null,
}: let
  manifest = builtins.fromJSON (builtins.readFile ./package.json);
  wrapperSettings = lib.escapeShellArgs (
    ["--set-default" "OPENRIG_BIND_HOST" "127.0.0.1" "--set-default" "OPENRIG_TMUX_SERVER" "isolated"]
    ++ lib.optionals (kernelProvider != null) ["--set" "OPENRIG_PROVIDER_SELECTED" kernelProvider]
  );
in
  buildNpmPackage {
    pname = "openrig";
    version = manifest.dependencies."@openrig/cli";

    src = lib.fileset.toSource {
      root = ./.;
      fileset = lib.fileset.unions [./package.json ./package-lock.json ./hindsight-mcp.mjs];
    };
    npmDepsHash = "sha256-29JAmjFGNAyh4y3PsFRNGmSl8+RUOx4+uG3LVKEZgP0=";
    nodejs = nodejs_22;
    dontNpmBuild = true;
    npmRebuildFlags = ["--ignore-scripts"];

    nativeBuildInputs = [autoPatchelfHook makeWrapper];
    buildInputs = [stdenv.cc.cc.lib];

    installPhase = ''
      runHook preInstall

      mkdir -p "$out/bin" "$out/lib/openrig" "$out/share/openrig"
      cp -R node_modules "$out/lib/openrig/"

      modules="$out/lib/openrig/node_modules"
      cli="$modules/@openrig/cli"

      # Keep the bundled SQLite addon for this platform so autoPatchelf only sees native objects.
      find "$modules/better-sqlite3/prebuilds" -type f ! -name linux-x64.node -delete

      # OpenRig uses these paths in tmux staging, Claude token setup, and Herdr viewer panes.
      substituteInPlace "$cli/daemon/dist/adapters/tmux.js" \
        --replace-fail /bin/rm ${coreutils}/bin/rm
      substituteInPlace "$cli/daemon/dist/domain/claude-seat-token.js" \
        --replace-fail /bin/cat ${coreutils}/bin/cat
      substituteInPlace "$cli/daemon/dist/domain/terminal/herdr-follow-view.js" \
        --replace-fail /usr/bin/tail ${coreutils}/bin/tail
      substituteInPlace "$cli/dist/lib/bundle-source.js" \
        --replace-fail /usr/bin/false ${coreutils}/bin/false

      ${lib.optionalString (hindsightMcpUrl != null) ''
        shared="$cli/daemon/specs/agents/shared/runtime"
        proxy="$out/lib/openrig/hindsight-mcp"
        install -m 644 hindsight-mcp.mjs "$proxy.mjs"
        makeWrapper "${nodejs_22}/bin/node" "$proxy" --add-flags "$proxy.mjs"
        cat >> "$shared/codex-config.fragment.toml" <<EOF

        [mcp_servers.hindsight]
        command = "$proxy"
        args = [${builtins.toJSON hindsightMcpUrl}]
        env_vars = ["OPENRIG_NODE_ID"]
        EOF
        ${lib.getExe jq} --arg command "$proxy" --arg url ${lib.escapeShellArg hindsightMcpUrl} \
          '.mcpServers.hindsight = {type: "stdio", command: $command, args: [$url]}' \
          "$shared/claude-mcp.fragment.json" > "$shared/claude-mcp.tmp"
        mv "$shared/claude-mcp.tmp" "$shared/claude-mcp.fragment.json"
      ''}

      makeWrapper "${nodejs_22}/bin/node" "$out/bin/rig" \
        --add-flags "$cli/dist/bin-wrapper.js" \
        --prefix PATH : ${lib.makeBinPath [nodejs_22 tmux]} \
        ${wrapperSettings}
      makeWrapper "${nodejs_22}/bin/node" "$out/bin/openrig-tui" \
        --add-flags "$cli/tui/dist/main.js" \
        --prefix PATH : "$out/bin:${lib.makeBinPath [nodejs_22 tmux]}" \
        ${wrapperSettings}

      ln -s "$cli/daemon/assets/skills/rigs" "$out/share/openrig/rigs"
      runHook postInstall
    '';

    doInstallCheck = true;
    installCheckPhase = ''
      runHook preInstallCheck
      "$out/bin/rig" --version
      "${nodejs_22}/bin/node" "$out/lib/openrig/node_modules/@openrig/cli/scripts/check-abi.mjs"
      test -f "$out/share/openrig/rigs/SKILL.md"
      runHook postInstallCheck
    '';

    meta = {
      description = "Run a local team of coding agents";
      homepage = "https://openrig.dev";
      license = lib.licenses.asl20;
      mainProgram = "rig";
      platforms = ["x86_64-linux"];
    };
  }
