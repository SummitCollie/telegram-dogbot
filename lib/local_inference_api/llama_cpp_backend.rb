# frozen_string_literal: true

class LocalInferenceApi
  # llama.cpp's llama-server dialect: one model, always resident (so no waking, no unloading, and
  # per-request num_ctx doesn't exist -- `options.num_ctx` in config stays a dogbot-side prompt
  # budget for LLM::ReplyJob#fit_to_context, the server checks its own).
  #
  # Uses the OpenAI-compatible endpoint: it splits thinking into `delta.reasoning_content` (Ollama's
  # `message.thinking`), reports cached prompt tokens (prefix caching works like on Ollama), and
  # accepts llama.cpp's extra `lora` body field, which lets this server serve several personas of
  # one base model: with the adapter loaded at startup scale 0.0 (llama.cpp#28674 makes every other
  # zero-state unreliable), requests listing `lora: [{id:, scale:}]` get the adapter applied and
  # requests without it the vanilla model.
  #
  # https://github.com/ggml-org/llama.cpp/blob/master/tools/server/README.md
  class LlamaCppBackend < Backend
    # Base64 images arrive via TelegramTools, always as JPEG (its photos and compress_image output are)
    IMAGE_DATA_URI = 'data:image/jpeg;base64,'
    # llama.cpp's "no thinking" level; the server applies it through the chat template
    # (server README: none/minimal/low/medium/high/xhigh/max)
    NO_THINKING = 'none'
    # config.request_params / model_params keys this backend translates instead of passing through
    THINK_KEY = :think
    NUM_PREDICT_KEY = :num_predict
    OLLAMA_ONLY_KEYS = %i[options keep_alive].freeze

    # GET /v1/models lists the served model (id = --alias if the server sets one); GET /props
    # says whether the vision projector loaded. Synthesizes Ollama's info shape.
    def probe_model
      props = get_json('props')
      return unless props.is_a?(Hash)

      match_served_model(vision: props.dig('modalities', 'vision') == true)
    rescue Faraday::Error, JSON::ParserError
      nil
    end

    # llama-server keeps its model in memory, so it's always "loaded": LLMProgress renders the
    # wake-up step as done ("already awake") and reads context length from /props
    def loaded_model(model)
      return unless model.to_s.include?(config.model_match)

      props = get_json('props')
      return unless props.is_a?(Hash)

      context = props['slot_n_ctx'] || props['n_ctx']
      { 'name' => model, 'context_length' => context }.compact
    rescue Faraday::Error, JSON::ParserError
      nil
    end

    private

    # First model whose id matches model_match, tagged with the capabilities vision? reads.
    # llama.cpp's key is 'id'; callers read Ollama's 'name' (LocalInferenceApi.update_model)
    def match_served_model(vision:)
      models = get_json('v1/models')&.dig('data')
      model = Array(models).find { |m| m.is_a?(Hash) && m['id'].to_s.include?(config.model_match) }
      model&.merge('name' => model['id'], 'capabilities' => vision ? ['vision'] : [])
    end

    def chat_path
      'v1/chat/completions'
    end

    # Body params come in llama.cpp's dialect (see credentials.sample.yml). Ollama-shaped config
    # also works: options' sampling params (temperature, top_p, ...) move to the top level, where
    # llama.cpp knows the same names, except num_ctx (the server's is fixed at startup); think
    # becomes reasoning_effort and num_predict becomes max_tokens. Images become OpenAI content
    # parts. `truncate: false`'s equivalent is the server's own 400 on overlong prompts, which
    # callers already fall back from.
    def chat_request_body(model, messages, model_params, request_params)
      params = { **config.request_params.to_h.deep_symbolize_keys, **request_params.deep_symbolize_keys,
                 **model_params.deep_symbolize_keys }

      options = params.delete(:options) || {}
      options = options.except(:num_ctx)
      params = { **options, **params }

      think = params.delete(THINK_KEY)
      params[:reasoning_effort] = reasoning_effort(think) unless think.nil?
      max_tokens = params.delete(NUM_PREDICT_KEY)
      params[:max_tokens] = max_tokens if max_tokens
      params.delete_if { |key, _| OLLAMA_ONLY_KEYS.include?(key) }

      params[:model] = model
      params[:messages] = openai_messages(messages)
      params[:stream] = true
      params[:stream_options] = { include_usage: true }
      lora = config.lora
      params[:lora] = lora.is_a?(Array) ? lora : [lora] if lora.present?
      params
    end

    # false -> no thinking; a level string ('low') passes through; true means the template's own
    # default, i.e. send nothing
    def reasoning_effort(think)
      return NO_THINKING if think == false
      return think.to_s if think.is_a?(String)

      nil
    end

    def openai_messages(messages)
      messages.map do |message|
        images = message[:images]
        next message if images.blank?

        text = message[:content].to_s
        parts = [{ type: 'text', text: }].concat(
          images.map { |base64| { type: 'image_url', image_url: { url: "#{IMAGE_DATA_URI}#{base64}" } } }
        )
        message.except(:images).merge(content: parts)
      end
    end

    # Server-sent events: JSON payloads on `data:` lines, ended by `data: [DONE]`
    def parse_line(line)
      return unless line.start_with?('data:')

      payload = line.delete_prefix('data:').strip
      return if payload == '[DONE]'

      super(payload)
    end

    # llama.cpp nests OpenAI-style errors: {"error": {"code": 500, "message": "..."}}
    def error_message(chunk)
      "Server error: #{chunk['error'].is_a?(Hash) ? chunk['error']['message'] : chunk['error']}".truncate(200)
    end

    def extract_content(chunk)
      delta = chunk.dig('choices', 0, 'delta') || {}
      [delta['content'].to_s, delta['reasoning_content'].to_s]
    end

    # The final chunk (asked for via stream_options.include_usage) carries timings: prompt_n is
    # the tokens NOT reused from cache, cache_n the reused ones -- the same split Ollama reports,
    # which keeps prompt-progress ETAs honest across prefix-cached replies
    def final_chunk_stats(chunk)
      timings = chunk['timings']
      return unless timings.is_a?(Hash)

      { processed: timings['prompt_n'].to_i, nanoseconds: (timings['prompt_ms'].to_f * 1e6) }
    end

    def get_json(path)
      JSON.parse(LocalInferenceApi.connection(timeout: LocalInferenceApi::PROBE_TIMEOUT).get(path).body)
    rescue Faraday::Error, JSON::ParserError
      nil
    end
  end
end
