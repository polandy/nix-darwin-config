# opencode against a local Ollama, no cloud providers. See docs/user/ammi.md.
{ config, lib, ... }:

let
  cfg = config.my.localCoding;
  # Same rules as the coolermaster sandbox: no prompts for normal work, the deny list on top.
  permissions = import ../../system-manager/llm/permissions.nix { inherit lib; };
in
{
  options.my.localCoding = {
    enable = lib.mkEnableOption "opencode for the local Ollama";
    baseUrl = lib.mkOption {
      type = lib.types.str;
      default = "http://127.0.0.1:11434/v1";
      description = "Ollama's OpenAI-compatible endpoint.";
    };
    model = lib.mkOption {
      type = lib.types.str;
      example = "qwen3.8:27b-mlx";
      description = "Ollama model for every opencode request, small tasks included, so the server never swaps models.";
    };
    contextLength = lib.mkOption {
      type = lib.types.ints.positive;
      default = 65536;
      description = "Context window opencode assumes; it compacts before reaching it (MLX models ignore num_ctx).";
    };
  };

  config = lib.mkIf cfg.enable {
    programs.opencode = {
      enable = true;
      settings = {
        model = "ollama/${cfg.model}";
        small_model = "ollama/${cfg.model}";
        enabled_providers = [ "ollama" ];
        share = "disabled";
        update = "disable";
        # Compacts at 75 %: prefill runs at ~90 tok/s, so a full window costs minutes per turn.
        compaction = {
          auto = true;
          buffer = "25%";
        };
        provider.ollama = {
          npm = "@ai-sdk/openai-compatible";
          name = "Ollama (local)";
          options.baseURL = cfg.baseUrl;
          models.${cfg.model} = {
            name = cfg.model;
            tool_call = true;
            limit = {
              context = cfg.contextLength;
              output = 16384;
            };
          };
        };
        # macOS temp and Homebrew paths on top of the sandbox's Linux ones.
        permissions = permissions.base ++ permissions.deny
          ++ map (resource: { action = "external_directory"; inherit resource; effect = "allow"; }) [ "/private/tmp/*" "/private/var/folders/*" "/opt/homebrew/*" ];
      };
    };
  };
}
