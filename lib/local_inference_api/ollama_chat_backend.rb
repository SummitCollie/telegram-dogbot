# frozen_string_literal: true

class LocalInferenceApi
  # Ollama server dialect, used opportunistically: only while it's reachable AND has a model
  # matching `local_llm.model_match` installed (Ollama loads it on demand).
  #
  # Uses Ollama's native API rather than its OpenAI-compatible one, which can't set per-request
  # `options` (num_ctx, top_k, ...) and doesn't report load/prompt processing stats.
  # https://github.com/ollama/ollama/blob/main/docs/api.md
  class OllamaChatBackend < Backend
    # `local_llm.request_params` holds model-specific Ollama params, e.g. { think: false, options: { num_ctx: ... } }
    #
    # `truncate: false`: otherwise, when Ollama's estimate of the prompt (768 tokens per image, however small)
    # exceeds num_ctx, it drops the oldest messages -- a few more for every reply in a busy chat, so the prompt's
    # start keeps changing and none of it can be reused from cache. Callers fit prompts to num_ctx instead (see
    # LLM::ReplyJob); one that's still too long fails with an HTTP 400 (and falls back).
    def chat_request_body(model, messages, model_params, request_params)
      params = config.request_params.to_h.deep_symbolize_keys
      options = { **params.fetch(:options, {}), **model_params }

      { truncate: false, **params, **request_params, model:, messages:, stream: true, options: }
    end

    # Matching installed model's info ({ 'name', 'capabilities', ... }), or nil
    def probe_model
      body = JSON.parse(LocalInferenceApi.connection(timeout: LocalInferenceApi::PROBE_TIMEOUT).get('api/tags').body)
      models = body.is_a?(Hash) ? Array(body['models']) : []

      models.find { |m| m.is_a?(Hash) && m['name'].is_a?(String) && m['name'].include?(config.model_match) }
    rescue Faraday::Error, JSON::ParserError
      nil
    end

    # https://github.com/ollama/ollama/blob/main/docs/api.md#list-running-models
    def loaded_model(model)
      body = JSON.parse(LocalInferenceApi.connection(timeout: LocalInferenceApi::PROBE_TIMEOUT).get('api/ps').body)
      models = body.is_a?(Hash) ? Array(body['models']) : []

      models.find { |m| m.is_a?(Hash) && m['name'] == model }
    rescue Faraday::Error, JSON::ParserError
      nil
    end

    private

    def chat_path
      'api/chat'
    end

    def extract_content(chunk)
      [chunk.dig('message', 'content').to_s, chunk.dig('message', 'thinking').to_s]
    end

    # Final chunk has stats: https://github.com/ollama/ollama/blob/main/docs/api.md#response-10
    def final_chunk_stats(chunk)
      return unless chunk['done']

      { processed: chunk['prompt_eval_count'].to_i - chunk['prompt_eval_cached_count'].to_i,
        nanoseconds: chunk['prompt_eval_duration'].to_i }
    end
  end
end
