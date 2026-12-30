# frozen_string_literal: true

class LocalInferenceApi
  # Shared plumbing for the self-hosted server backends LocalInferenceApi delegates to
  # (OllamaChatBackend, LlamaCppBackend): config access, the Faraday connection, and streaming
  # responses with buffering (network chunks don't line up with response lines). Subclasses
  # implement their API dialect: #probe_model, #loaded_model, #run_chat_completion and the
  # #chat_request_body / #extract_content / #final_chunk_stats pieces it's built from.
  #
  # Availability state lives in LocalInferenceApi; backends are stateless, so a backend swap
  # (config `backend:`) takes effect on reset.
  class Backend
    # Error reported in the server's response body. A Faraday::Error, so callers fall back like for HTTP errors.
    class ResponseError < Faraday::Error; end

    MIN_TOKENS_FOR_SPEED = 500 # mostly-cached prompts don't say much about prompt processing speed

    delegate :config, to: :LocalInferenceApi

    # Matching model's info ({ 'name', 'capabilities', ... }) when the server is reachable and has
    # a model matching config.model_match, otherwise nil. LocalInferenceApi turns 'name' into
    # available_model and 'capabilities' into vision?.
    def probe_model
      raise NotImplementedError
    end

    # Info about `model` while it's in memory ({ 'name', 'context_length', ... }), otherwise nil
    def loaded_model(model)
      raise NotImplementedError
    end

    # Yields each piece of streamed output, if given a block, with its kind: :content, or :thinking
    # (which isn't part of the returned output). Returns the joined content, stripped.
    def run_chat_completion(model:, messages:, model_params:, request_params: {})
      result = +''
      each_streamed_line(chat_path, chat_request_body(model, messages, model_params, request_params)) do |line|
        next unless (chunk = parse_line(line))

        content, thinking = extract_content(chunk)
        result << content
        if block_given?
          yield thinking, :thinking if thinking.present?
          yield content, :content if content.present?
        end
        next unless (stats = final_chunk_stats(chunk))

        record_prompt_speed(**stats)
      end

      result.strip
    end

    private

    def chat_path
      raise NotImplementedError
    end

    def chat_request_body(model, messages, model_params, request_params)
      raise NotImplementedError
    end

    # One streamed non-blank line (whitespace already stripped) -> parsed chunk Hash, or nil to
    # ignore it; raises ResponseError on malformed lines and errors reported by the server
    def parse_line(line)
      raise ResponseError, "Unexpected response: #{line.truncate(200)}" unless line.start_with?('{')

      chunk = JSON.parse(line)
      raise ResponseError, "Unexpected response: #{line.truncate(200)}" unless chunk.is_a?(Hash)
      raise ResponseError, error_message(chunk) if chunk['error']

      chunk
    rescue JSON::ParserError
      raise ResponseError, "Unexpected response: #{line.truncate(200)}"
    end

    # Overridden when the error is structured (kept to 200 chars, same as parse failures)
    def error_message(chunk)
      "Server error: #{chunk['error']}".truncate(200)
    end

    # [content, thinking] strings carried by one chunk (either may be empty)
    def extract_content(chunk)
      raise NotImplementedError
    end

    # { processed:, nanoseconds: } for prompt processing when `chunk` is the final one reporting
    # stats, otherwise nil
    def final_chunk_stats(chunk)
      raise NotImplementedError
    end

    # Yields each line of the streamed response (newline-delimited), up to and including the last
    # line of the body, which may not end with a newline
    def each_streamed_line(path, body, &block)
      buffer = +''

      LocalInferenceApi.connection(timeout: LocalInferenceApi::CHAT_TIMEOUT).post(path, body.to_json) do |req|
        req.options.on_data = proc { |data, _bytes_received| parse_complete_lines(buffer << data, &block) }
      end

      parse_complete_lines(buffer << "\n", &block)
    end

    def parse_complete_lines(buffer)
      # blank lines carry nothing and always trail both servers' streams (ollama's last JSON line
      # ends with \n, llama.cpp's SSE frames end \n\n, plus our own final flush)
      while (line = buffer.slice!(/\A.*\n/))
        stripped = line.strip
        yield stripped if stripped.present?
      end
    end

    # Uncached prompt tokens per second, kept on LocalInferenceApi for LLMProgress ETAs
    def record_prompt_speed(processed:, nanoseconds:)
      seconds = nanoseconds / 1e9
      return if processed < MIN_TOKENS_FOR_SPEED || seconds <= 0

      LocalInferenceApi.record_prompt_speed = processed / seconds
    end
  end
end
