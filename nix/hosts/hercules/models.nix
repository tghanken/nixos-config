# Local models on hercules (Ryzen AI MAX+ 395, Radeon 8060S: Strix Halo, gfx1151), served by Gufo
# behind llama-swap at http://127.0.0.1:8080. Values follow Gufo's docs (docs/install.md and
# docs/models/*.md in the pinned release).
{config, ...}: let
  models = config.services.localModels;
  coding = models.codingModel;
  codingOptions = models.models.${coding}.options;
  muse = "muse-glimmer-1.5-30b";
  museOptions = models.models.${muse}.options;
  # What Gufo's OpenAI-compatible endpoint supports, for every model pi uses.
  compat = {
    supportsReasoningEffort = true;
    thinkingFormat = "openai";
    maxTokensField = "max_tokens";
    supportsUsageInStreaming = true;
    supportsStore = false;
    supportsStrictMode = false;
  };
in {
  imports = [../../services/local-models.nix];

  # Gufo uses shared system RAM via GTT. BIOS UMA MUST be at its 512 MiB minimum.
  # With 64 GiB reserved these limits exceed physical RAM. Run `gufo diagnose`
  # to check MemTotal (128086 MiB) and compare its recommendations to our cap.
  # 80 GiB GPU ceiling + 8 GiB lab + 512 MiB web + 16 GiB ARC leaves 21078 MiB for the host.
  boot.kernelParams = [
    "amdgpu.gttsize=81920"
    "ttm.pages_limit=20971520" # 80 GiB in 4 KiB pages
  ];

  services.localModels = {
    codingModel = "qwen4-35b-a3b";

    models = {
      # docs/models/qwen4-35b-a3b.md. Thinking is on by default; requests choose reasoning_effort.
      # Sampling is left to the model card presets Gufo applies (thinking: temperature 1.0,
      # top-p 0.95, top-k 20; non-thinking: 0.7, 0.8, 20 and presence penalty 1.5), except the
      # repeat penalty, which the presets leave unset and we set explicitly below.
      qwen4-35b-a3b = {
        model = "qwen4-35b-a3b-q4";
        group = "chat";
        preload = false;
        ttl = 900; # Release shared RAM after 15 idle minutes.
        # Disk tier for the prompt cache: conversations survive restarts, RAM eviction and swaps to
        # other chat models. gufo writes each conversation's latest checkpoint during idle time;
        # the cap bounds the space, and requests can opt out with `cache_persist: false`.
        # Gufo uses shared system RAM via GTT. BIOS UMA MUST be at its 512 MiB minimum.
        # With 64 GiB reserved these limits exceed physical RAM. Run `gufo diagnose`
        # to check MemTotal (125635 MiB) and compare its recommendations to our cap.
        # a second, against minutes to process it again. Grow it here; the pool has room.
        # Gufo uses shared system RAM via GTT. BIOS UMA MUST be at its 512 MiB minimum.
        # With 64 GiB reserved these limits exceed physical RAM. Run `gufo diagnose`
        # to check MemTotal (125635 MiB) and compare its recommendations to our cap.
        # The coding factory caps its own requests at `sessions` and queues the rest. Let llama-swap
        # pass everything (its default turns the 11th concurrent request away) and Gufo queue it.
        concurrencyLimit = 64;
        options = {
          # Explicit CLI settings override the provider's sampling defaults per parameter, so this
          # applies alongside the model card presets rather than replacing them.
          repeatPenalty = 1.05;
          # DFlash2 is the fastest mode for this model (measured here: 134 vs 97 tok/s for MTP).
          speculative = "dflash2";
          dflashModel = "${models.directory}/qwen4-35b-a3b-q4/Qwen4-35B-A3B-DFlash2-Q4_K_M.gguf";
          # The image projector beside the model is found by itself.

          # Throughput for the coding factory: requests computed at once. Each session reserves its
          # full context whether used or not, about 23 GiB per million tokens (sessions x context),
          # so 6 x 256K holds ~35 GiB. Measured here at 8 x 128K: 1 to 8 parallel requests raised
          # total throughput ~1.7x, most of it by 4. Set the factory's concurrency cap to match.
          sessions = 6;
          context = 262144;
          # Requests beyond the sessions wait here instead of failing with 429.
          maxPending = 64;
          # Long agent conversations with screenshots outgrow the 8 MiB default.
          maxRequestBytes = 64 * 1024 * 1024;

          # Requests that set no max_tokens stop at 32K generated tokens, reasoning included; on
          # 2026-12-04 a garbage response ran for 10.5 hours.
          maxTokens = 32768;
          # Exit if generation stops making progress, as on a GPU hang; llama-swap restarts it.
          stallTimeoutMs = 300000;
        };
      };

      # docs/models/clef-2.md: POST /v1/systemone. Cloudflare's decision model answers typed
      # questions about text and images. It peaks near 25 GiB, which does not fit beside Qwen4
      # under the GPU cap, so it takes turns with the chat models.
      clef-2 = {
        model = "clef-2-q4";
        modality = "decision";
        group = "chat";
        ttl = 900;
        listed = false;
      };

      # docs/models/loom.md. Text input only; reasoning is always on. Gufo does not pin the
      # package: each model sync installs its newest revision, which pins the weights.
      ${muse} = {
        model = "loom-fun/Muse-Glimmer-1.5-30B-UD-Q4_K_XL-loom";
        group = "chat";
        ttl = 900;
        concurrencyLimit = 64;
        options = {
          # The package's own limit is 4 sessions. Every session's full context is reserved at
          # load: the package card measures 21.8 GiB at 4 x 64K and 54.4 GiB at 4 x 512K, the
          # package's limit. That is about what Qwen4 holds with its sessions, and only one of them
          # is loaded at a time.
          sessions = 4;
          context = 524288;
          maxPending = 64;
          maxTokens = 32768;
          # Loom reports no progress during a prompt, so this must outlast the longest one. At
          # about 600 tok/s, 512K tokens take 15 minutes, and four such prompts at once an hour.
          stallTimeoutMs = 3900000;
        };
      };

      # docs/models/embeddinggemma-2.md: POST /v1/embeddings. Clients add the task prefixes
      # ("task: search result | query: ...", "title: ... | text: ...").
      embeddinggemma-2 = {
        model = "embeddinggemma-2";
        modality = "embedding";
        group = "resident";
        preload = true;
        listed = false; # keep it out of chat model pickers
      };

      # docs/models/qwen3-reranker-0.6b.md: POST /v1/rerank. Cohere's /v2/rerank needs llama-swap's
      # per-model path: http://127.0.0.1:8080/upstream/qwen3-reranker-0.6b/v2/rerank.
      "qwen3-reranker-0.6b" = {
        model = "qwen3-reranker-0.6b";
        modality = "rerank";
        group = "resident";
        preload = true;
        listed = false;
      };
    };
  };

  # pi talks to llama-swap as an OpenAI-compatible endpoint (pi's llama.cpp provider needs
  # llama.cpp's router API, which Gufo doesn't implement).
  home-manager.users.tghanken.programs.pi = {
    models.providers.gufo = {
      baseUrl = "${models.endpoint}/v1";
      api = "openai-completions";
      apiKey = "gufo"; # makes the provider available; neither llama-swap nor Gufo checks it
      models = [
        {
          id = coding;
          name = "Qwen4 35B-A3B (gufo)";
          reasoning = true;
          # Gufo's reasoning_effort values for Qwen4: none, low, high (its default), xhigh.
          thinkingLevelMap = {
            off = "none";
            minimal = null;
            low = "low";
            medium = null;
            high = "high";
            xhigh = "xhigh";
          };
          input = ["text" "image"];
          contextWindow = codingOptions.context;
          inherit (codingOptions) maxTokens;
          inherit compat;
        }
        {
          id = muse;
          name = "Muse Glimmer 1.5 30B (gufo)";
          reasoning = true;
          # The package's reasoning_effort values; its reasoning cannot be turned off.
          thinkingLevelMap = {
            off = null;
            minimal = null;
            low = "low";
            medium = "medium";
            high = "high";
            xhigh = "xhigh";
          };
          input = ["text"];
          contextWindow = museOptions.context;
          inherit (museOptions) maxTokens;
          inherit compat;
        }
      ];
    };
    settings = {
      defaultProvider = "gufo";
      defaultModel = coding;
    };
  };
}
