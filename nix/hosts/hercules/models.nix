{
  config,
  inputs,
  lib,
  pkgs,
  ...
}: let
  codingModel = "qwen4-35b-a3b";
  memoryModel = "gemma-4-e2b-it";
  llama = config.services.llama-cpp;
  endpoint = "http://${llama.settings.host}:${toString llama.settings.port}";
  unstable = inputs.nixpkgs-unstable.legacyPackages.${pkgs.stdenv.hostPlatform.system};
in {
  imports = [../../services/local-models.nix];

  # Qwen4 (llama.cpp PR #33626) needs llama.cpp 1.1.1 or later. Fail evaluation, rather than the
  # model load, until `nix flake update nixpkgs-unstable` brings it in.
  assertions = [
    {
      assertion = lib.versionAtLeast llama.package.version "1.1.1";
      message = "${codingModel} needs llama.cpp 1.1.1 or later, but nixpkgs-unstable has ${llama.package.version}. Run `nix flake update nixpkgs-unstable`.";
    }
  ];

  services.localModels.models = {
    # https://unsloth.ai/docs/models/qwen4
    ${codingModel} = {
      repository = "unsloth/Qwen4-35B-A3B-GGUF";
      revision = "85a51187d937d87d799be9a10fa30732ee31432c";
      weights = [
        {
          file = "UD-Q4_K_XL/Qwen4-35B-A3B-UD-Q4_K_XL-00001-of-00002.gguf";
          sha256 = "c70ce391c1a6bb464837e52c5c5648292cb48b7ab38fb01b2238ed0676b97cb8";
        }
        {
          # Holds the engram (n-gram embedding), which stays on disk; see load-mode below.
          file = "UD-Q4_K_XL/Qwen4-35B-A3B-UD-Q4_K_XL-00002-of-00002.gguf";
          sha256 = "419b93856e79a6f2338160d98d3b6b75042c57786af92c3010405b7b808dc4b4";
        }
      ];
      projector = {
        file = "mmproj-BF16.gguf";
        sha256 = "db3ccef727493272bd338ca87a3e186caaf5fe442118de1c561f7e07ac15a70e";
      };
      preset = {
        # Capped at 512K of the native 1M. On 2026-12-04, after a 734K-token prompt, every request
        # (fresh prompts included) produced one repeated character until the model was reloaded.
        # Only 10 of 40 layers are full attention (2 KV heads x 256), so the all-q8_0 KV cache is
        # ~5.3 GiB at 512K tokens (~10 GiB at f16, ~8 GiB with K q8_0 + V f16).
        ctx-size = 524288;
        flash-attn = "on"; # works with either cache type below
        # q8_0 on both K and V triggers Qwen4's endless-"/" repetition loop on Vulkan; keep V
        # unquantized, which is reliable without the extra memory of f16 everywhere.
        cache-type-k = "q8_0";
        cache-type-v = "f16";

        # Two conversations at once (e.g. pi and Zed) share the one 512K-token KV pool; either may
        # use all of it. Idle slots are saved to the host RAM prompt cache and cleared when another
        # task needs the room, then restored on their next turn.
        # The router's own CLI flags override presets, so every model sets parallel itself.
        parallel = 2;
        kv-unified = true;
        # A saved conversation is ~10 KiB/token plus up to ~2 GiB of context checkpoints, so a
        # full 512K-token one is ~7.3 GiB; 16 GiB holds two (the 8 GiB default holds one).
        cache-ram = 16384;

        # Cap each response, reasoning included, at 32K tokens: the default is unlimited, and on
        # 2026-12-04 a garbage response ran for 10.5 hours, filling the shared KV cache.
        n-predict = 32768;

        # Read the engram rows from disk on demand instead of keeping ~11 GB resident.
        load-mode = "mmap";
        lazy-mode = "on";
        override-tensor = "per_layer_token_embd=CPU";

        # Built-in multi-token prediction: ~1.3x decode; Unsloth found depth 2 fastest.
        spec-type = "draft-mtp";
        spec-draft-n-max = 2;

        # Unsloth's thinking-mode sampler, which it recommends for coding and agentic work.
        temp = "1.0";
        top-p = "0.95";
        top-k = 20;
        min-p = "0.0";
        # Non-zero to break self-reinforcing repetition loops (e.g. endless "/"); Qwen's model
        # card recommends 0-2. Start low; raise toward 1.0 if loops persist.
        presence-penalty = "0.3";
      };
    };

    ${memoryModel} = {
      repository = "unsloth/gemma-4-E2B-it-GGUF";
      revision = "0314792d7f1f7e229411f620751375812bb9faf2";
      weights = {
        file = "gemma-4-E2B-it-Q4_K_M.gguf";
        sha256 = "740185b21d22ceb83a11c3aa62ad5842ef32c70f6096d756bbee85a1e4ec34b8";
      };
      preset = {
        ctx-size = 131072;
        # Hindsight retains and reflects for several agents at once. Its prompts rarely share a
        # prefix, so a small RAM prompt cache is enough (--cache-ram is per model process).
        parallel = 2;
        kv-unified = true;
        cache-ram = 2048;
        reasoning = "off";
      };
    };
  };

  services.localModels.codingModel = codingModel;

  # The Qwen4 shards are ~37 GB.
  systemd.services.llama-cpp-models.serviceConfig.TimeoutStartSec = lib.mkForce "4h";

  services.llama-cpp = {
    # TEMPORARY: back to plain `unstable.llama-cpp-vulkan` (and drop the nixpkgs-master flake
    # input) once nixos-unstable has llama-cpp 1.1.1.
    package =
      if lib.versionAtLeast unstable.llama-cpp-vulkan.version "1.1.1"
      then unstable.llama-cpp-vulkan
      else inputs.nixpkgs-master.legacyPackages.${pkgs.stdenv.hostPlatform.system}.llama-cpp-vulkan;
    settings = {
      host = "127.0.0.1";
      port = 8080;
      models-max = 2; # the coding model and Hindsight's memory model
      sleep-idle-seconds = 1800;
    };
  };

  services.hindsight.llm = {
    baseUrl = "${endpoint}/v1";
    model = memoryModel;
  };

  systemd.services.docker-hindsight = {
    wants = ["llama-cpp.service"];
    after = ["llama-cpp.service"];
  };

  home-manager.users.tghanken.programs.pi = {
    # Where pi's built-in llama.cpp provider finds the router, stored as `/login llama.cpp`
    # would. Unlike an environment variable, it reaches every pi process: terminals started
    # before a switch, Zed's pi-acp and OpenRig seats (which get a curated environment).
    credentials."llama.cpp" = {
      type = "api_key";
      env.LLAMA_BASE_URL = endpoint;
    };
    settings = {
      defaultProvider = "llama.cpp";
      defaultModel = codingModel;
    };
    # Unsloth's non-thinking sampler. The thinking sampler is the server's default, set above.
    models.providers."llama.cpp".modelOverrides.${codingModel}.samplingParamsByThinkingLevel.off = {
      temperature = 0.7;
      top_p = 0.8;
      top_k = 20;
      min_p = 0.0;
      presence_penalty = 1.5;
    };
  };
}
