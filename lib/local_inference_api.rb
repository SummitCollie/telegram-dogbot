# frozen_string_literal: true

# Self-hosted LLM server, used opportunistically: only while it's reachable AND serves a model
# matching `local_llm.model_match`. Callers should fall back to the cloud provider when
# `available_model` is nil.
#
# The server dialect comes from `local_llm.backend` (see Backend): 'ollama' (default) or
# 'llama_cpp'; switching is a credentials change, so rolling back is a one-liner. Both keep the
# model resident, probes at most once per RECHECK_INTERVAL, and stream completions piece by piece.
class LocalInferenceApi
  PROBE_TIMEOUT = 3 # seconds; also the connect timeout for chat requests
  CHAT_TIMEOUT = 240 # seconds per read: nothing is streamed while the model loads and reads the prompt
  RECHECK_INTERVAL = 1.minute
  MIN_TOKENS_FOR_SPEED = Backend::MIN_TOKENS_FOR_SPEED
  MUTEX = Mutex.new
  # `local_llm.backend`: 'ollama' (default) or 'llama_cpp'
  BACKENDS = { 'ollama' => OllamaChatBackend, 'llama_cpp' => LlamaCppBackend }.freeze

  # Backends raise this for errors reported in the response body (see Backend::ResponseError)
  ResponseError = Backend::ResponseError

  class << self
    def config
      Rails.application.credentials.local_llm
    end

    def enabled?
      config&.uri_base.present?
    end

    # Name of the matching served model if the local server is usable, otherwise nil.
    # Server is re-probed at most once per RECHECK_INTERVAL.
    def available_model
      return unless enabled?

      MUTEX.synchronize do
        update_model(backend.probe_model) if @checked_at.nil? || @checked_at < RECHECK_INTERVAL.ago
        @model
      end
    end

    # Whether the model from `available_model` can see images (Ollama's `vision` capability, which
    # GGUF models from Hugging Face get when their repo has an mmproj file)
    def vision?
      MUTEX.synchronize { @vision } || false
    end

    # Called when a request to the local server fails (a Faraday::Error), so subsequent requests
    # go straight to the fallback until the next probe
    def mark_unavailable!(error)
      MUTEX.synchronize do
        TelegramTools.logger.warn("Local LLM request failed (#{error.class}: #{error.message}#{server_said(error)})")
        update_model(nil)
      end
    end

    # `request_params` override `local_llm.request_params` (e.g. { think: false }); both are in the
    # backend's dialect (llama.cpp body params with `backend: llama_cpp`, Ollama's with ollama).
    # `model_params` are per-call settings (temperature, num_predict, ...). Messages may have
    # `images` (base64 strings).
    # Yields each piece of streamed output, if given a block, with its kind: :content, or :thinking
    # (which isn't part of the returned output).
    def run_chat_completion(model:, messages:, model_params:, request_params: {}, &)
      backend.run_chat_completion(model:, messages:, model_params:, request_params:, &)
    end

    # Info about `model` if it's currently loaded in memory ({ 'name', 'context_length', ... }), otherwise nil
    delegate :loaded_model, to: :backend

    # Uncached prompt tokens processed per second, measured on the last big enough request (for ETAs)
    attr_reader :prompt_tokens_per_second

    # Backends report measurements here (Backend#record_prompt_speed)
    def record_prompt_speed=(tokens_per_second)
      @prompt_tokens_per_second = tokens_per_second
    end

    # For tests
    def reset!
      MUTEX.synchronize do
        @backend = nil
        @model = nil
        @vision = nil
        @checked_at = nil
        @prompt_tokens_per_second = nil
      end
    end

    # Faraday connection to the server, raising on HTTP errors (used by the backends)
    def connection(timeout:)
      Faraday.new(url: config.uri_base, request: { timeout:, open_timeout: PROBE_TIMEOUT }) do |f|
        f.headers['Content-Type'] = 'application/json'
        f.response :raise_error
      end
    end

    private

    def backend
      @backend ||= begin
        name = config&.backend.to_s.presence || 'ollama'
        BACKENDS.fetch(name) { raise ArgumentError, "unknown local_llm.backend: #{name.inspect}" }.new
      end
    end

    def update_model(model_info)
      model = model_info&.dig('name')
      if model != @model
        TelegramTools.logger.info(
          model ? "Local LLM available, switching to: #{model}" : 'Local LLM unavailable, switching to fallback provider'
        )
      end

      @model = model
      @vision = Array(model_info&.dig('capabilities')).include?('vision')
      @checked_at = Time.current
    end

    # HTTP errors' Faraday message doesn't carry the response, but its body is where the server
    # explains itself -- e.g. llama.cpp's 400 for an image it can't decode says so right there
    def server_said(error)
      body = error.response_body
      body.present? ? ", server said: #{body.to_s.truncate(300)}" : ''
    end
  end
end
