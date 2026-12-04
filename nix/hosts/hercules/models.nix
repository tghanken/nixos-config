{
  config,
  lib,
  pkgs,
  ...
}: let
  codingModel = "qwen3.8-27b";
  memoryModel = "gemma-4-e2b-it";
  rerankerModel = "bge-reranker-v2-m3";
  useGpuReranker = config.services.hindsight.reranker.enable;
  llama = config.services.llama-cpp;
  endpoint = "http://${llama.host}:${toString llama.port}";
in {
  imports = [../../services/local-models.nix];

  services.localModels.models = {
    ${codingModel} = {
      repository = "unsloth/Qwen3.8-27B-GGUF";
      revision = "4af51b3542f775b0a8e4b310bfb3f17e01c306c9";
      weights = {
        file = "Qwen3.8-27B-UD-Q4_K_XL.gguf";
        sha256 = "2a5f3565f39cf885103da591182c1266da64745737b42b452fd3e675369f1211";
      };
      projector = {
        file = "mmproj-F16.gguf";
        sha256 = "cbb841a9ee0636b2ec172f5bb8df2ea8dfeb01e90fe7c6126581d662a0b4e43e";
      };
      preset = {
        ctx-size = 262144;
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
        reasoning = "off";
      };
    };

    ${rerankerModel} = lib.mkIf useGpuReranker {
      repository = "gpustack/bge-reranker-v2-m3-GGUF";
      revision = "3093af03b1a635e67b084b1d8c03c5f5e020fd05";
      weights = {
        file = "bge-reranker-v2-m3-Q8_0.gguf";
        sha256 = "a43c7c9b11a4c1517e5bf95151960e1621d1b72f7a493364b01e386cf1aaa1d3";
      };
      preset = {
        reranking = true;
        pooling = "rank";
        ctx-size = 2048;
        batch-size = 2048;
        ubatch-size = 2048;
      };
    };
  };

  services.llama-cpp = {
    package = pkgs.llama-cpp-vulkan;
    host = "127.0.0.1";
    port = 8080;
    extraFlags = [
      "--models-max"
      (
        if useGpuReranker
        then "3"
        else "2"
      )
      "--parallel"
      "1"
      "--sleep-idle-seconds"
      "1800"
    ];
  };

  services.hindsight.llm = {
    baseUrl = "${endpoint}/v1";
    model = memoryModel;
  };

  services.hindsight.reranker = {
    url = "${endpoint}/v1/rerank";
    model = rerankerModel;
  };

  systemd.services.docker-hindsight = {
    wants = ["llama-cpp.service"];
    after = ["llama-cpp.service"];
  };

  home-manager.users.tghanken.programs.zed-editor.userSettings = {
    language_models."llama.cpp".api_url = endpoint;
    agent.default_model = {
      provider = "llama.cpp";
      model = codingModel;
    };
  };
}
